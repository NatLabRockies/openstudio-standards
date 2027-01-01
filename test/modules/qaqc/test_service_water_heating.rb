require_relative '../../helpers/minitest_helper'

class TestQAQCServiceWaterHeating < Minitest::Test
  QAQC = OpenstudioStandards::QAQC
  INPUT_CHECKS = [:check_service_water_connectivity, :check_water_heater_inputs, :check_fixture_supply_temperatures].freeze
  RESULT_CHECK = :check_simulated_fixture_temperatures

  def setup
    @model = OpenStudio::Model::Model.new
    @runner = QAQC::QAQCRunner.new(model: @model)
  end

  def check(method)
    result = @runner.run_check(method, 'Service Water Heating')
    refute_equal(:execution_error, result.status, result.execution_error)
    result
  end

  def constant(value)
    schedule = OpenStudio::Model::ScheduleConstant.new(@model)
    schedule.setValue(value)
    schedule
  end

  def ruleset(values)
    schedule = OpenStudio::Model::ScheduleRuleset.new(@model)
    schedule.defaultDaySchedule.clearValues
    values.each { |hour, value| schedule.defaultDaySchedule.addValue(OpenStudio::Time.new(0, hour, 0, 0), value) }
    schedule
  end

  def fixture(target = 45)
    definition = OpenStudio::Model::WaterUseEquipmentDefinition.new(@model)
    definition.setPeakFlowRate(0.001)
    definition.setTargetTemperatureSchedule(constant(target)) unless target.nil?
    OpenStudio::Model::WaterUseEquipment.new(definition)
  end

  def connection(fixture)
    object = OpenStudio::Model::WaterUseConnections.new(@model)
    object.addWaterUseEquipment(fixture)
    object
  end

  def test_checklist_registration_and_empty_model_are_nonmutating
    qa = QAQC::QAQCRunner.checklist_specs(:qa).map { |spec| spec[:method] }
    qc = QAQC::QAQCRunner.checklist_specs(:qc_basic).map { |spec| spec[:method] }
    assert_empty(INPUT_CHECKS - qa)
    assert_includes(qc, RESULT_CHECK)
    assert_includes(QAQC::QAQCRunner::SQL_REQUIRED_CHECKS, RESULT_CHECK.to_s)
    assert_equal(:skipped, @runner.run_check(RESULT_CHECK, 'Service Water Heating').status)
    before = @model.to_s
    INPUT_CHECKS.each do |method|
      assert_equal(3, QAQC.public_send(method, 'Service Water Heating', name_only: true).size)
      check(method)
    end
    assert_equal(before, @model.to_s)
  end

  def test_fixture_paths_and_standalone_heater_exceptions
    missing = fixture
    standalone = fixture
    conn = connection(standalone)
    conn.setHotWaterSupplyTemperatureSchedule(constant(60))
    heater = OpenStudio::Model::WaterHeaterMixed.new(@model)
    standalone_heater = OpenStudio::Model::WaterHeaterMixed.new(@model)
    standalone_heater.setPeakUseFlowRate(0.001)
    heat_pump = OpenStudio::Model::WaterHeaterHeatPumpWrappedCondenser.new(@model)
    flags = check(:check_service_water_connectivity).flags
    assert(flags.any? { |flag| flag.object_name == missing.nameString && flag.message.include?('no water-use connection') })
    assert(flags.any? { |flag| flag.object_name == heater.nameString && flag.message.include?('no plant connection') })
    refute(flags.any? { |flag| [standalone.nameString, standalone_heater.nameString, heat_pump.tank.nameString].include?(flag.object_name) })
    conn.resetHotWaterSupplyTemperatureSchedule
    assert(check(:check_service_water_connectivity).flags.any? { |flag| flag.object_name == standalone.nameString && flag.message.include?('neither a plant loop') })
    heater.resetSetpointTemperatureSchedule
    assert(check(:check_service_water_connectivity).flags.any? { |flag| flag.object_name == heater.nameString && flag.message.include?('no setpoint') })
  end

  def test_heater_capacity_setpoint_and_autosizing
    mixed = OpenStudio::Model::WaterHeaterMixed.new(@model)
    mixed.setHeaterControlType('Modulate')
    mixed.setHeaterMaximumCapacity(100)
    mixed.setHeaterMinimumCapacity(200)
    mixed.setMaximumTemperatureLimit(55)
    mixed.setSetpointTemperatureSchedule(constant(60))
    stratified = OpenStudio::Model::WaterHeaterStratified.new(@model)
    stratified.setHeater1Capacity(0)
    stratified.setHeater2Capacity(0)
    stratified.setHeater1SetpointTemperatureSchedule(constant(70))
    stratified.setHeater2SetpointTemperatureSchedule(constant(50))
    stratified.setMaximumTemperatureLimit(65)
    flags = check(:check_water_heater_inputs).flags
    assert(flags.any? { |flag| flag.object_name == mixed.nameString && flag.message.include?('minimum modulating') })
    assert(flags.any? { |flag| flag.object_name == mixed.nameString && flag.message.include?('above the maximum') })
    assert(flags.any? { |flag| flag.object_name == stratified.nameString && flag.message.include?('Heater 1 setpoint') })
    refute(flags.any? { |flag| flag.object_name == stratified.nameString && flag.message.include?('capacity') })
    mixed.autosizeHeaterMaximumCapacity
    assert(check(:check_water_heater_inputs).flags.any? { |flag| flag.object_name == mixed.nameString && flag.message.include?('autosized or unspecified') })
  end

  def test_indirect_heater_alternate_setpoint_control
    heater = OpenStudio::Model::WaterHeaterMixed.new(@model)
    loop = OpenStudio::Model::PlantLoop.new(@model)
    loop.addDemandBranchForComponent(heater)
    field = heater.iddObject.getFieldIndex('Source Side Flow Control Mode').get
    heater.setString(field, 'IndirectHeatAlternateSetpoint')
    assert(check(:check_service_water_connectivity).flags.any? { |flag| flag.object_name == heater.nameString && flag.message.include?('no alternate setpoint schedule') })
    heater.setMaximumTemperatureLimit(60)
    heater.setIndirectAlternateSetpointTemperatureSchedule(constant(65))
    refute(check(:check_service_water_connectivity).flags.any? { |flag| flag.object_name == heater.nameString && flag.message.include?('alternate-setpoint') })
    assert(check(:check_water_heater_inputs).flags.any? { |flag| flag.object_name == heater.nameString && flag.message.include?('Indirect heater setpoint') })
    heater.setSourceSideFlowControlMode('StorageTank')
    refute(check(:check_water_heater_inputs).flags.any? { |flag| flag.object_name == heater.nameString && flag.message.include?('Indirect heater setpoint') })
  end

  def test_standalone_mixing_uses_coincident_schedules_and_flow
    tap = fixture
    conn = connection(tap)
    conn.setHotWaterSupplyTemperatureSchedule(ruleset(12 => 40, 24 => 60))
    conn.setColdWaterSupplyTemperatureSchedule(constant(10))
    tap.waterUseEquipmentDefinition.setTargetTemperatureSchedule(ruleset(12 => 35, 24 => 55))
    refute(check(:check_fixture_supply_temperatures).flags.any? { |flag| flag.severity == :warning })
    tap.waterUseEquipmentDefinition.setTargetTemperatureSchedule(constant(55))
    tap.setFlowRateFractionSchedule(ruleset(12 => 0, 24 => 1))
    refute(check(:check_fixture_supply_temperatures).flags.any? { |flag| flag.severity == :warning })
    tap.setFlowRateFractionSchedule(constant(1))
    assert(check(:check_fixture_supply_temperatures).flags.any? { |flag| flag.severity == :warning && flag.message.include?('outside the range') })
    tap.setFlowRateFractionSchedule(constant(-1))
    assert(check(:check_fixture_supply_temperatures).flags.any? { |flag| flag.severity == :info && flag.message.include?('negative flow fraction') })
    tap.setFlowRateFractionSchedule(constant(1))
    conn.setDrainWaterHeatExchangerType('Ideal')
    assert(check(:check_fixture_supply_temperatures).flags.any? { |flag| flag.severity == :info && flag.message.include?('not compared') })
  end

  def test_unsupported_temperature_schedule_is_unassessed
    tap = fixture
    conn = connection(tap)
    conn.setHotWaterSupplyTemperatureSchedule(OpenStudio::Model::ScheduleCompact.new(@model))
    conn.setColdWaterSupplyTemperatureSchedule(constant(10))
    flags = check(:check_fixture_supply_temperatures).flags
    assert(flags.any? { |flag| flag.severity == :info && flag.message.include?('not assessed') })
    refute(flags.any? { |flag| flag.severity == :warning })
  end

  def test_plant_setpoints_consider_multiple_heaters_and_other_sources
    tap = fixture(60)
    conn = connection(tap)
    loop = OpenStudio::Model::PlantLoop.new(@model)
    loop.addDemandBranchForComponent(conn)
    first = OpenStudio::Model::WaterHeaterMixed.new(@model)
    first.setSetpointTemperatureSchedule(constant(50))
    loop.addSupplyBranchForComponent(first)
    before = @model.to_s
    assert(check(:check_fixture_supply_temperatures).flags.any? { |flag| flag.severity == :warning && flag.message.include?('above every') })
    assert_equal(before, @model.to_s)
    second = OpenStudio::Model::WaterHeaterMixed.new(@model)
    second.setSetpointTemperatureSchedule(constant(65))
    loop.addSupplyBranchForComponent(second)
    refute(check(:check_fixture_supply_temperatures).flags.any? { |flag| flag.severity == :warning })
    loop.addSupplyBranchForComponent(OpenStudio::Model::BoilerHotWater.new(@model))
    assert(check(:check_fixture_supply_temperatures).flags.any? { |flag| flag.severity == :info && flag.message.include?('cannot be inferred') })
  end

  def test_simulated_temperatures_require_aligned_finite_outputs_and_ignore_zero_flow
    tap = fixture
    optional_type = OpenStudio::OptionalEnvironmentType.new(OpenStudio::EnvironmentType.new('WeatherRunPeriod'))
    sql = Object.new
    # These methods implement the OpenStudio SqlFile API.
    # rubocop:disable Naming/MethodName
    sql.define_singleton_method(:availableEnvPeriods) { ['Annual'] }
    sql.define_singleton_method(:environmentType) { |_period| optional_type }
    # rubocop:enable Naming/MethodName
    QAQC.instance_variable_set(:@model, @model)
    QAQC.instance_variable_set(:@sql, sql)
    values = {
      'Water Use Equipment Mixed Water Temperature' => [20.0, 42.0, 48.0],
      'Water Use Equipment Target Water Temperature' => [50.0, 45.0, 45.0],
      'Water Use Equipment Total Mass Flow Rate' => [0.0, 1.0, 1.0]
    }
    mismatched = false
    reads = []
    reader = lambda do |_period, variable, _key|
      reads << variable
      next nil unless values[variable]

      times = mismatched && variable == 'Water Use Equipment Total Mass Flow Rate' ? ['a', 'b', 'd'] : ['a', 'b', 'c']
      { times: times, values: values[variable], durations: [0.25, 0.25, 0.25] }
    end
    QAQC.stub(:operation_sql_series, reader) do
      result = QAQC.check_simulated_fixture_temperatures('Service Water Heating')
      refute_equal(:execution_error, result.status, result.execution_error)
      assert_equal(['Water Use Equipment Total Mass Flow Rate', 'Water Use Equipment Mixed Water Temperature',
                    'Water Use Equipment Target Water Temperature'], reads)
      flag = result.flags.find { |item| item.object_name == tap.nameString }
      assert_includes(flag.message, '0.5 timestep-hours')
      assert_equal([-3.0, 3.0], flag.actual_value)
      reads.clear
      values['Water Use Equipment Mixed Water Temperature'] = [20.0, 44.0, 46.0]
      assert_empty(QAQC.check_simulated_fixture_temperatures('Service Water Heating').flags)
      reads.clear
      values.delete('Water Use Equipment Target Water Temperature')
      assert(QAQC.check_simulated_fixture_temperatures('Service Water Heating').flags.any? { |item| item.message.include?('unavailable') })
      reads.clear
      values['Water Use Equipment Target Water Temperature'] = [45.0, 45.0, 45.0]
      values['Water Use Equipment Total Mass Flow Rate'] = [0.0, -1.0, 1.0]
      assert(QAQC.check_simulated_fixture_temperatures('Service Water Heating').flags.any? { |item| item.message.include?('invalid') })
      reads.clear
      values['Water Use Equipment Total Mass Flow Rate'] = [0.0, 1.0, 1.0]
      mismatched = true
      assert(QAQC.check_simulated_fixture_temperatures('Service Water Heating').flags.any? { |item| item.message.include?('do not align') })
      reads.clear
      mismatched = false
      values['Water Use Equipment Total Mass Flow Rate'] = [0.0, 0.0, 0.0]
      assert_empty(QAQC.check_simulated_fixture_temperatures('Service Water Heating').flags)
      assert_equal(['Water Use Equipment Total Mass Flow Rate'], reads)
    end
  end
end
