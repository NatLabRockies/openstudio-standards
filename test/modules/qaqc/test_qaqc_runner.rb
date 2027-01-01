require_relative '../../helpers/minitest_helper'
require 'nokogiri'

class TestQAQCRunner < Minitest::Test
  def setup
    @model = OpenStudio::Model::Model.new
    @model.getBuilding.setName('Test Building')

    # a plenum zone with people in it, to produce a real structured :error flag from
    # check_plenum_loads (a check that needs only the model, not a completed simulation)
    @plenum_zone = OpenStudio::Model::ThermalZone.new(@model)
    @plenum_zone.setName('Plenum Zone')
    points = OpenStudio::Point3dVector.new
    points << OpenStudio::Point3d.new(0, 0, 0)
    points << OpenStudio::Point3d.new(0, 10, 0)
    points << OpenStudio::Point3d.new(10, 10, 0)
    points << OpenStudio::Point3d.new(10, 0, 0)
    space = OpenStudio::Model::Space.fromFloorPrint(points, 3, @model).get
    space.setThermalZone(@plenum_zone)
    space.setPartofTotalFloorArea(false)
    people_def = OpenStudio::Model::PeopleDefinition.new(@model)
    people_def.setNumberofPeople(5)
    people = OpenStudio::Model::People.new(people_def)
    people.setSpace(space)
  end

  def test_initialize_requires_model
    assert_raises(ArgumentError) { OpenstudioStandards::QAQC::QAQCRunner.new(model: nil) }
  end

  def test_comparison_policy_validation_and_report_metadata
    klass = OpenstudioStandards::QAQC::QAQCRunner
    assert_raises(ArgumentError) { klass.new(model: @model, comparison_mode: :unknown) }
    assert_raises(ArgumentError) { klass.new(model: @model, strict_tolerance: -0.001) }
    assert_raises(ArgumentError) { klass.new(model: @model, strict_tolerance: Float::NAN) }
    relative = klass.new(model: @model)
    assert_raises(ArgumentError) { relative.run_check(:check_hvac_efficiency, 'HVAC', '90.1-2013', comparison_mode: :strict) }
    runner = klass.new(model: @model, comparison_mode: :strict)
    Dir.mktmpdir('qaqc-comparison-policy-') do |dir|
      paths = runner.create_report(output_path: File.join(dir, 'report'), output_format: :both)
      [paths[:html], paths[:markdown]].each do |path|
        text = File.read(path)
        assert_includes(text, '90.1 comparison mode')
        assert_includes(text, 'strict matching, 0.1% tolerance')
      end
    end
  end

  def test_lighting_standard_comparison_uses_report_wide_mode
    points = OpenStudio::Point3dVector.new
    [[0, 0], [0, 10], [10, 10], [10, 0]].each { |x, y| points << OpenStudio::Point3d.new(x, y, 0) }
    space = OpenStudio::Model::Space.fromFloorPrint(points, 3, @model).get
    type = OpenStudio::Model::SpaceType.new(@model)
    space.setSpaceType(type)
    definition = OpenStudio::Model::LightsDefinition.new(@model)
    definition.setWattsperSpaceFloorArea(10.0)
    OpenStudio::Model::Lights.new(definition).setSpaceType(type)
    actual = OpenStudio.convert(10.0, 'W/m^2', 'W/ft^2').get
    data = { 'lighting_per_area' => actual / 1.0005 }
    standard = Object.new
    standard.define_singleton_method(:standards_data) { { 'space_types' => [] } }
    standard.define_singleton_method(:space_type_get_standards_data) { |_type| data }
    klass = OpenstudioStandards::QAQC::QAQCRunner
    relative = klass.new(model: @model)
    strict = klass.new(model: @model, comparison_mode: :strict)
    Standard.stub(:build, standard) do
      assert_equal(:passed, strict.run_check(:check_interior_lighting, 'Lighting', standard_comparison: true).status)
      data['lighting_per_area'] = actual / 1.0011
      assert_equal(:passed, relative.run_check(:check_interior_lighting, 'Lighting', '90.1-2013', standard_comparison: true).status)
      strict_result = strict.run_check(:check_interior_lighting, 'Lighting', '90.1-2013', standard_comparison: true)
      assert_equal(:error, strict_result.flags.first.severity)
      assert_includes(strict_result.reference_basis, 'strict matching, 0.1% tolerance')
      relaxed_strict = klass.new(model: @model, comparison_mode: :strict, strict_tolerance: 0.002)
      assert_equal(:passed, relaxed_strict.run_check(:check_interior_lighting, 'Lighting', '90.1-2013', standard_comparison: true).status)
      data['lighting_per_area'] = 0.0
      assert_equal(:error, strict.run_check(:check_interior_lighting, 'Lighting', '90.1-2013', standard_comparison: true).flags.first.severity)
      data['lighting_per_area'] = actual / 1.3
      result = relative.run_check(:check_interior_lighting, 'Lighting', '90.1-2013', standard_comparison: true)
      assert_equal(:warning, result.flags.first.severity)
      typical = strict.run_check(:check_interior_lighting, 'Lighting', '90.1-2013')
      assert_equal(:warning, typical.flags.first.severity)
      assert_includes(typical.reference_basis, 'Typical building defaults')
    end
  end

  def test_initialize_syncs_context_onto_qaqc_module
    OpenstudioStandards::QAQC::QAQCRunner.new(model: @model, error_backtrace: true, utility_name: 'Test Utility')
    assert_same(@model, OpenstudioStandards::QAQC.instance_variable_get(:@model))
    assert_equal(true, OpenstudioStandards::QAQC.instance_variable_get(:@error_backtrace))
    assert_equal('Test Utility', OpenstudioStandards::QAQC.instance_variable_get(:@utility_name))
  end

  def test_sql_available_is_false_without_sql
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    refute(runner.sql_available?)
  end

  def test_prepare_simulation_outputs_is_explicit_and_idempotent
    air_loop = OpenStudio::Model::AirLoopHVAC.new(@model)
    plant_loop = OpenStudio::Model::PlantLoop.new(@model)
    boiler = OpenStudio::Model::BoilerHotWater.new(@model)
    chiller = OpenStudio::Model::ChillerElectricEIR.new(@model)
    tower = OpenStudio::Model::CoolingTowerSingleSpeed.new(@model)
    cooling_coil = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(@model)
    heating_coil = OpenStudio::Model::CoilHeatingElectric.new(@model)
    terminal = OpenStudio::Model::AirTerminalSingleDuctVAVReheat.new(@model, @model.alwaysOnDiscreteSchedule, heating_coil)
    zone = OpenStudio::Model::ThermalZone.new(@model)
    fixture_definition = OpenStudio::Model::WaterUseEquipmentDefinition.new(@model)
    fixture = OpenStudio::Model::WaterUseEquipment.new(fixture_definition)
    wildcard = OpenStudio::Model::OutputVariable.new('system node temperature', @model)
    wildcard.setReportingFrequency('Timestep')
    scheduled = OpenStudio::Model::OutputVariable.new('Boiler Part Load Ratio', @model)
    scheduled.setKeyValue(boiler.nameString)
    scheduled.setSchedule(@model.alwaysOnDiscreteSchedule)
    wrong_frequency = OpenStudio::Model::OutputVariable.new('Chiller Part Load Ratio', @model)
    wrong_frequency.setKeyValue(chiller.nameString)
    wrong_frequency.setReportingFrequency('Daily')
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    assert_equal(3, @model.getOutputVariables.size)

    added = runner.prepare_simulation_outputs
    assert_equal('SimpleAndTabular', @model.getOutputSQLite.optionType)
    assert_equal(['AllSummary'], @model.getOutputTableSummaryReports.summaryReports.to_a)
    assert_equal(['Cooling:*', 'Heating:*'], @model.getOutputMeters.map(&:nameString).sort)
    assert_empty(runner.check_results)
    tuples = added.map { |output| [output.variableName, output.reportingFrequency, output.keyValue] }
    [air_loop, plant_loop].each do |loop|
      assert_includes(tuples, ['System Node Standard Density Volume Flow Rate', 'Timestep', loop.supplyOutletNode.nameString])
    end
    refute(tuples.any? { |variable, _, _| variable == 'System Node Temperature' })
    [
      ['Boiler Part Load Ratio', boiler], ['Chiller Part Load Ratio', chiller],
      ['Cooling Tower Fan Electric Power', tower], ['Cooling Coil Total Cooling Rate', cooling_coil],
      ['Heating Coil Heating Rate', heating_coil], ['Heating Coil Air Heating Rate', heating_coil]
    ].each do |variable, component|
      assert_includes(tuples, [variable, 'Hourly', component.nameString])
    end
    assert_includes(tuples, ['Zone Air Terminal Sensible Cooling Rate', 'Hourly', "ADU #{terminal.nameString}"])
    assert_includes(tuples, ['Zone Predicted Sensible Load to Setpoint Heat Transfer Rate', 'Timestep', zone.nameString])
    ['Zone Air Temperature', 'Zone Thermostat Heating Setpoint Temperature',
     'Zone Thermostat Cooling Setpoint Temperature', 'Zone People Occupant Count',
     'Zone Heating Setpoint Not Met While Occupied Time',
     'Zone Cooling Setpoint Not Met While Occupied Time'].each do |variable|
      assert_includes(tuples, [variable, 'Timestep', zone.nameString])
    end
    ['Water Use Equipment Mixed Water Temperature', 'Water Use Equipment Target Water Temperature',
     'Water Use Equipment Total Mass Flow Rate'].each do |variable|
      assert_includes(tuples, [variable, 'Timestep', fixture.nameString])
    end
    assert_includes(tuples, ['Schedule Value', 'Timestep', air_loop.availabilitySchedule.nameString])
    assert_empty(runner.prepare_simulation_outputs)
    assert_equal(3 + added.size, @model.getOutputVariables.size)
    wildcard.remove
    node_temperatures = runner.prepare_simulation_outputs
    assert_equal(2, node_temperatures.size)
    assert_equal([air_loop, plant_loop].map { |loop| loop.supplyOutletNode.nameString }.sort,
                 node_temperatures.map(&:keyValue).sort)
    assert(node_temperatures.all? { |output| output.variableName == 'System Node Temperature' && output.reportingFrequency == 'Timestep' })
    @model.getOutputSQLite.setOptionType('Simple')
    @model.getOutputTableSummaryReports.remove
    @model.getOutputMeters.each(&:remove)
    summaries = @model.getOutputTableSummaryReports
    summaries.addSummaryReport('EnvelopeSummary')
    summaries.addSummaryReport('SystemSummary')
    daily = OpenStudio::Model::OutputMeter.new(@model)
    daily.setName('Heating:*')
    daily.setReportingFrequency('Daily')
    cumulative = OpenStudio::Model::OutputMeter.new(@model)
    cumulative.setName('Cooling:*')
    cumulative.setReportingFrequency('Hourly')
    cumulative.setCumulative(true)
    file_only = OpenStudio::Model::OutputMeter.new(@model)
    file_only.setName('*')
    file_only.setReportingFrequency('Hourly')
    file_only.setMeterFileOnly(true)
    assert_empty(runner.prepare_simulation_outputs)
    assert_equal('SimpleAndTabular', @model.getOutputSQLite.optionType)
    assert_equal(['EnvelopeSummary', 'SystemSummary', 'HVACSizingSummary', 'AnnualBuildingUtilityPerformanceSummary'].sort,
                 summaries.summaryReports.to_a.sort)
    assert_equal('Daily', daily.reportingFrequency)
    assert(cumulative.cumulative)
    assert(file_only.meterFileOnly)
    meters = @model.getOutputMeters.select do |meter|
      meter.reportingFrequency == 'Hourly' && !meter.cumulative && !meter.meterFileOnly
    end
    assert_equal(['Cooling:*', 'Heating:*'], meters.map(&:nameString).sort)
    before = @model.to_s
    assert_empty(runner.prepare_simulation_outputs)
    assert_equal(before, @model.to_s)
    summaries.remove
    @model.getOutputMeters.each(&:remove)
    summaries = @model.getOutputTableSummaryReports
    summaries.addSummaryReport('AllSummaryAndMonthly')
    meter = OpenStudio::Model::OutputMeter.new(@model)
    meter.setName('*')
    meter.setReportingFrequency('Hourly')
    meter.setMeterFileOnly(false)
    assert_empty(runner.prepare_simulation_outputs)
    assert_equal(['AllSummaryAndMonthly'], summaries.summaryReports.to_a)
    assert_equal([meter.handle], @model.getOutputMeters.map(&:handle))
  end

  def test_air_loop_missing_timeseries_uses_runner_sql_and_has_specific_fixes
    missing_temperature = OpenStudio::Model::AirLoopHVAC.new(@model)
    missing_temperature.setName('Missing air temperature')
    missing_flow = OpenStudio::Model::AirLoopHVAC.new(@model)
    missing_flow.setName('Missing air flow')
    flow_node = missing_flow.supplyOutletNode.nameString
    sql = Object.new
    sql.define_singleton_method(:connectionOpen) { true }
    sql.define_singleton_method(:availableEnvPeriods) { ['Annual'] }
    sql.define_singleton_method(:environmentType) { |_| OpenStudio::OptionalEnvironmentType.new(OpenStudio::EnvironmentType.new('WeatherRunPeriod')) }
    present_series = Struct.new(:get) do
      def empty?
        false
      end
    end.new(Struct.new(:samples) { alias_method :values, :samples }.new([20.0]))
    sql.define_singleton_method(:timeSeries) do |_period, _frequency, variable, node|
      variable == 'System Node Temperature' && node == flow_node ? present_series : OpenStudio::OptionalTimeSeries.new
    end
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model, sql: sql)
    result = runner.run_check(:check_air_loop_temperatures, 'HVAC')
    assert_equal(:findings, result.status, result.execution_error)
    temperature_flag = result.flags.find { |flag| flag.object_name == 'Missing air temperature' }
    flow_flag = result.flags.find { |flag| flag.object_name == 'Missing air flow' }
    assert_includes(temperature_flag.message, 'No supply-node temperature time series')
    assert_includes(flow_flag.message, 'No supply-node flow-rate time series')
    assert_includes(temperature_flag.fix, 'supply-node temperature time series')
    assert_includes(flow_flag.fix, 'supply-node flow-rate time series')
    [temperature_flag, flow_flag].each { |flag| assert_includes(flag.fix, 'prepare_simulation_outputs') }
  end

  def test_part_load_chiller_uses_ashrae_curve_selector
    standard = Standard.build('90.1-2019')
    ['AirCooled', 'WaterCooled'].each do |cooling_type|
      chiller = OpenStudio::Model::ChillerElectricEIR.new(@model)
      chiller.setName("#{cooling_type} Chiller")
      chiller.setCondenserType(cooling_type)
      chiller.setReferenceCapacity(500_000.0)
      chiller.additionalProperties.setFeature('compressor_type', 'Centrifugal') if cooling_type == 'WaterCooled'
      curve = OpenStudio::Model::CurveQuadratic.new(@model)
      curve.setCoefficient1Constant(10.0)
      curve.setCoefficient2x(0.0)
      curve.setCoefficient3xPOW2(0.0)
      chiller.setElectricInputToCoolingOutputRatioFunctionOfPLR(curve)
    end
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    result = runner.run_check(:check_hvac_part_load_efficiency, 'HVAC', '90.1-2019')
    assert_equal(:findings, result.status, result.execution_error)
    ['AirCooled Chiller', 'WaterCooled Chiller'].each do |name|
      flags = result.flags.select { |flag| flag.object_name == name }
      assert_equal(2, flags.size, flags.map(&:message).join('; '))
      assert(flags.all? { |flag| flag.message.include?('typical value') && flag.severity == :warning })
    end

    standard.stub(:chiller_electric_eir_get_eir_f_plr_curve_name, nil) do
      missing = Standard.stub(:build, standard) { runner.run_check(:check_hvac_part_load_efficiency, 'HVAC', '90.1-2019') }
      assert_equal(2, missing.flags.count { |flag| flag.message.include?("Can't find target eirfplr curve") && flag.fix.include?('reference record') })
    end
  end

  def test_split_load_checks_compare_space_type_values_and_identify_their_basis
    model = OpenStudio::Model::Model.new
    points = OpenStudio::Point3dVector.new
    [[0, 0], [0, 10], [10, 10], [10, 0]].each { |x, y| points << OpenStudio::Point3d.new(x, y, 0) }
    space = OpenStudio::Model::Space.fromFloorPrint(points, 3, model).get
    space_type = OpenStudio::Model::SpaceType.new(model)
    space_type.setName('Office')
    space.setSpaceType(space_type)
    lighting_definition = OpenStudio::Model::LightsDefinition.new(model)
    lighting_definition.setWattsperSpaceFloorArea(10.0)
    OpenStudio::Model::Lights.new(lighting_definition).setSpaceType(space_type)
    data = { 'lighting_per_area' => 0.0, 'electric_equipment_per_area' => 1.0,
             'gas_equipment_per_area' => 0.0, 'occupancy_per_area' => nil }
    reference = Object.new
    reference.define_singleton_method(:standards_data) { { 'space_types' => [] } }
    reference.define_singleton_method(:space_type_get_standards_data) { |_space_type| data }
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: model)

    Standard.stub(:build, reference) do
      lighting = runner.run_check(:check_interior_lighting, 'Interior Lighting')
      assert_equal(:findings, lighting.status)
      assert_equal(0.0, lighting.flags.first.expected_value)
      assert_includes(lighting.reference_basis, 'Typical building defaults (90.1-2019 dataset)')
      refute_nil(lighting.flags.first.fix)
      standard = runner.run_check(:check_interior_lighting, 'Interior Lighting', '90.1-2013', standard_comparison: true)
      assert_equal('Standard screening (90.1-2013) - relative reference', standard.reference_basis)
      assert_equal('90.1-2013', standard.flags.first.standard)
      OpenStudio::Model::Lights.new(lighting_definition).setSpace(space)
      direct = runner.run_check(:check_interior_lighting, 'Interior Lighting')
      assert_in_delta(lighting.flags.first.actual_value * 2, direct.flags.first.actual_value, 0.0001)
      electric = runner.run_check(:check_electric_equipment, 'Electric Equipment')
      assert_equal(:findings, electric.status)
      gas = runner.run_check(:check_gas_equipment, 'Gas Equipment')
      assert_equal(:passed, gas.status)
      occupancy = runner.run_check(:check_occupancy, 'Occupancy')
      assert_equal(:info, occupancy.flags.first.severity)
      assert_includes(occupancy.flags.first.message, 'not assessed')
      second_space = OpenStudio::Model::Space.fromFloorPrint(points, 3, model).get
      second_space.setSpaceType(space_type)
      zone = OpenStudio::Model::ThermalZone.new(model)
      zone.setMultiplier(3)
      second_space.setThermalZone(zone)
      weighted = runner.run_check(:check_interior_lighting, 'Interior Lighting')
      assert_in_delta(lighting.flags.first.actual_value * 1.25, weighted.flags.first.actual_value, 0.0001)
    end
    bad = runner.run_check(:check_interior_lighting, 'Interior Lighting', '90.1-2019', min_pass_pct: -1)
    assert_equal(:execution_error, bad.status)
    invalid = runner.run_check(:check_interior_lighting, 'Interior Lighting', 'not-a-template')
    assert_equal(:execution_error, invalid.status)
  end

  def test_missing_icc_space_type_dataset_is_reported_as_unassessed
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    [:check_interior_lighting, :check_electric_equipment, :check_gas_equipment,
     :check_occupancy, :check_internal_loads_schedules].each do |method|
      result = runner.run_check(method, 'Loads', 'ICC IECC 2015')
      refute_equal(:execution_error, result.status, result.execution_error)
      assert(result.flags.any? { |flag| flag.severity == :info && flag.message.include?('not assessed') })
    end
  end

  def test_split_check_specs_and_report_reference_metadata
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    qa = runner.class.checklist_specs(:qa)
    lighting_spec = qa.find { |spec| spec[:method] == :check_interior_lighting }
    assert_equal(['90.1-2019'], lighting_spec[:args])
    refute(lighting_spec.fetch(:kwargs, {})[:standard_comparison])
    screening = runner.class.checklist_specs(:ashrae_90_1, target_standard: '90.1-2013')
    assert(screening.find { |spec| spec[:method] == :check_interior_lighting }[:kwargs][:standard_comparison])
    result = runner.run_checks([lighting_spec]).first
    assert_equal('Typical building defaults (90.1-2019 dataset)', result.reference_basis)
    assert_equal(result.reference_basis, JSON.parse(runner.export_json)['checks'].first['reference_basis'])
    assert_equal(result.reference_basis, CSV.parse(runner.export_csv, headers: true).first['reference_basis'])
    sections = OpenstudioStandards::QAQC.create_sections_from_check_results([result], model: @model)
    model_section = sections.find { |section| section[:title] == 'Model and Site Information' }
    model_table = model_section[:tables].first
    assert_includes(model_table[:data], ['Model', 'Test Building'])
    assert_includes(model_table[:data].map(&:first), 'Floor area')
    assert_includes(sections.find { |section| section[:title] == 'Pre-Simulation Checks' }[:tables].first[:header], 'Reference basis')
  end

  def test_cooling_capacity_low_capacity_thresholds
    model = OpenStudio::Model::Model.new
    air_loop = OpenStudio::Model::AirLoopHVAC.new(model)
    air_loop.setDesignSupplyAirFlowRate(1.0)
    coil = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(model)
    coil.addToNode(air_loop.supplyOutletNode)
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: model)
    floor_area = 100.0
    area_ft2 = OpenStudio.convert(floor_area, 'm^2', 'ft^2').get

    OpenstudioStandards::HVAC.stub(:air_loop_hvac_floor_area, floor_area) do
      { 1199.0 => nil, 1201.0 => :warning, 1999.0 => :warning, 2001.0 => :error }.each do |ratio, severity|
        capacity = OpenStudio.convert(area_ft2 / ratio * 12_000.0, 'Btu/h', 'W').get
        coil.setRatedTotalCoolingCapacity(capacity)
        result = runner.run_check(:check_hvac_capacity, 'HVAC', '90.1-2013', requires_sql: false)
        refute_equal(:execution_error, result.status, result.execution_error)
        flags = result.flags.select { |flag| flag.message.include?('Cooling Capacity') }
        if severity.nil?
          assert_empty(flags)
        else
          assert_equal(1, flags.size)
          assert_equal(severity, flags.first.severity)
          assert_equal(severity == :warning ? 1200.0 : 2000.0, flags.first.expected_value)
          assert_in_delta(ratio, flags.first.actual_value, 0.01)
        end
      end
    end
  end

  def test_chiller_plant_loop_flow_rate_capacity_check
    model = OpenStudio::Model::Model.new
    loop = OpenStudio::Model::PlantLoop.new(model)
    loop.setName('Chilled Water')
    chiller = OpenStudio::Model::ChillerElectricEIR.new(model)
    chiller.setReferenceCapacity(OpenStudio.convert(120_000.0, 'Btu/h', 'W').get)
    loop.addSupplyBranchForComponent(chiller)
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: model)

    loop.setMaximumLoopFlowRate(OpenStudio.convert(25.0, 'gal/min', 'm^3/s').get)
    result = runner.run_check(:check_hvac_capacity, 'HVAC', '90.1-2013', requires_sql: false)
    assert_equal(:passed, result.status, result.execution_error)

    loop.setMaximumLoopFlowRate(OpenStudio.convert(10.0, 'gal/min', 'm^3/s').get)
    result = runner.run_check(:check_hvac_capacity, 'HVAC', '90.1-2013', requires_sql: false)
    assert_equal(:findings, result.status, result.execution_error)
    flag = result.flags.find { |item| item.object_name == 'Chilled Water' }
    refute_nil(flag)
    assert_equal(:error, flag.severity)
    assert_in_delta(1.0, flag.actual_value, 0.001)
    assert_equal(1.5, flag.expected_value)
    assert_includes(flag.message, 'gal/ton*min')
  end

  def test_efficiency_checks_report_missing_capacity_as_info
    coil = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(@model)
    coil.setName('Unsized DX Coil')
    fan = OpenStudio::Model::FanConstantVolume.new(@model)
    fan.setName('Unsized Fan')
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)

    [:check_hvac_efficiency, :check_hvac_part_load_efficiency].each do |method|
      result = runner.run_check(method, 'HVAC', '90.1-2019')
      refute_equal(:execution_error, result.status)
      flag = result.flags.find { |item| item.object_name == 'Unsized DX Coil' }
      refute_nil(flag)
      assert_equal(:info, flag.severity)
      assert_includes(flag.message, 'connect simulation SQL')
      if method == :check_hvac_efficiency
        fan_flag = result.flags.find { |item| item.object_name == 'Unsized Fan' }
        refute_nil(fan_flag)
        assert_equal(:info, fan_flag.severity)
      end
    end
  end

  def test_part_load_missing_reference_has_data_guidance_and_curve_deviation_has_model_guidance
    chiller = OpenStudio::Model::ChillerElectricEIR.new(@model)
    chiller.setName('Missing chiller curve')
    chiller.setCondenserType('AirCooled')
    chiller.setReferenceCapacity(10_000.0)
    ['Missing record', 'Missing coefficients', 'Different curve'].each do |name|
      coil = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(@model)
      coil.setName(name)
      coil.setRatedTotalCoolingCapacity(10_000.0)
    end
    standard = Object.new
    def standard.chiller_electric_eir_find_search_criteria(_chiller)
      { 'cooling_type' => 'AirCooled', 'condenser_type' => 'WithCondenser' }
    end
    def standard.coil_dx_find_search_criteria(coil)
      { 'name' => coil.name.to_s }
    end
    def standard.standards_data
      { 'chillers' => :chillers, 'unitary_acs' => :unitary_acs, 'heat_pumps' => :heat_pumps }
    end
    def standard.model_find_object(table, criteria, *_args)
      return {} if table == :chillers
      return nil if criteria['name'] == 'Missing record'

      { 'cool_eir_fflow' => criteria['name'] }
    end
    def standard.model_add_curve(model, name)
      return nil if name == 'Missing coefficients'

      curve = OpenStudio::Model::CurveQuadratic.new(model)
      curve.setCoefficient1Constant(10.0)
      curve.setCoefficient2x(0.0)
      curve.setCoefficient3xPOW2(0.0)
      curve
    end
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    result = Standard.stub(:build, standard) { runner.run_check(:check_hvac_part_load_efficiency, 'HVAC', '90.1-2019') }
    assert_equal(:findings, result.status, result.execution_error)
    ['Missing chiller curve', 'Missing record', 'Missing coefficients'].each do |name|
      flag = result.flags.find { |item| item.object_name == name }
      refute_nil(flag, name)
      assert_equal(:warning, flag.severity)
      assert_includes(flag.fix, 'referenc')
      refute_includes(flag.fix, 'model_apply_hvac_efficiency_standard')
      assert_equal(flag.fix, flag.to_h[:fix])
    end
    deviation = result.flags.find { |flag| flag.object_name == 'Different curve' }
    refute_nil(deviation)
    assert_includes(deviation.fix, 'model_apply_hvac_efficiency_standard')
    sections = OpenstudioStandards::QAQC.create_sections_from_check_results([result])
    table = sections.flat_map { |section| section[:tables] }.find { |item| item[:title].include?('Mechanical System Part Load Efficiency') }
    ['Missing chiller curve', 'Missing record', 'Missing coefficients'].each do |name|
      assert_equal(result.flags.find { |flag| flag.object_name == name }.fix, table[:data].find { |row| row[2] == name }.last)
    end
    refute_nil(table[:data].find { |row| row[2] == 'Different curve' }.last)
    Dir.mktmpdir('qaqc-missing-curves-') do |dir|
      runner.create_report(output_path: File.join(dir, 'report'), output_format: :both).each_value do |path|
        text = File.read(path)
        assert_includes(text, 'Missing chiller curve')
        assert_includes(text, 'Missing coefficients')
        assert_includes(text, 'model_apply_hvac_efficiency_standard') if path.end_with?('.html')
      end
    end
  end

  def test_plant_loop_missing_timeseries_has_output_guidance_and_sizing_mismatch_has_model_guidance
    missing_temperature = OpenStudio::Model::PlantLoop.new(@model)
    missing_temperature.setName('Missing temperature')
    missing_temperature.sizingPlant.setLoopType('Heating')
    missing_temperature.sizingPlant.setDesignLoopExitTemperature(60.0)
    schedule = OpenStudio::Model::ScheduleConstant.new(@model)
    schedule.setValue(30.0)
    OpenStudio::Model::SetpointManagerScheduled.new(@model, schedule).addToNode(missing_temperature.supplyOutletNode)
    missing_flow = OpenStudio::Model::PlantLoop.new(@model)
    missing_flow.setName('Missing flow')
    flow_node = missing_flow.supplyOutletNode.name.to_s

    sql = Object.new
    sql.define_singleton_method(:connectionOpen) { true }
    sql.define_singleton_method(:availableEnvPeriods) { ['Annual'] }
    sql.define_singleton_method(:environmentType) { |_| OpenStudio::OptionalEnvironmentType.new(OpenStudio::EnvironmentType.new('WeatherRunPeriod')) }
    present_series = Struct.new(:get) do
      def empty?
        false
      end
    end.new(Struct.new(:values).new([50.0]))
    sql.define_singleton_method(:timeSeries) do |_period, _frequency, variable, node|
      if variable == 'System Node Temperature' && node == flow_node
        present_series
      else
        OpenStudio::OptionalTimeSeries.new
      end
    end
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model, sql: sql)
    result = runner.run_check(:check_plant_loop_temperatures, 'HVAC')
    assert_equal(:findings, result.status, result.execution_error)
    temperature_flag = result.flags.find { |flag| flag.message.include?('No supply-node temperature time series') }
    flow_flag = result.flags.find { |flag| flag.message.include?('No supply-node flow-rate time series') }
    [temperature_flag, flow_flag].each do |flag|
      refute_nil(flag)
      assert_equal(:warning, flag.severity)
      assert_includes(flag.fix, 'Prepare the QAQC simulation outputs')
      assert_equal(flag.fix, flag.to_h[:fix])
    end
    mismatch = result.flags.find { |flag| flag.message.include?('sizing uses') }
    refute_nil(mismatch)
    assert_includes(mismatch.fix, 'plant-loop setpoint managers')
    sections = OpenstudioStandards::QAQC.create_sections_from_check_results([result])
    table = sections.flat_map { |section| section[:tables] }.find { |item| item[:title].include?('Plant Loop Temperatures') }
    [temperature_flag, flow_flag].each do |flag|
      assert_equal(flag.fix, table[:data].find { |row| row.include?(flag.message) }.last)
    end
    refute_nil(table[:data].find { |row| row.include?(mismatch.message) }.last)

    Dir.mktmpdir('qaqc-plant-temperatures-') do |dir|
      paths = runner.create_report(output_path: File.join(dir, 'report'), output_format: :both)
      html = Nokogiri::HTML(File.read(paths[:html]))
      [temperature_flag, flow_flag].each do |flag|
        row = html.css('tr').find { |item| item.xpath('./td').any? { |cell| cell.text.strip == flag.message } }
        refute_nil(row)
        assert_equal(flag.fix, row.xpath('./td').last.text.strip)
        markdown_row = File.readlines(paths[:markdown]).find { |line| line.include?(ERB::Util.html_escape(flag.message)) }
        refute_nil(markdown_row)
        assert_includes(markdown_row, flag.fix)
        refute_includes(markdown_row, 'plant-loop setpoint managers')
      end
    end
  end

  def test_run_check_captures_structured_flag_fields
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2013')

    flags = runner.all_flags
    assert_equal(1, flags.size)
    flag = flags.first
    assert_equal(:error, flag.severity)
    assert_equal('ThermalZone', flag.object_type)
    assert_equal('Plenum Zone', flag.object_name)
    assert_equal('check_plenum_loads', flag.check_method)
    refute_nil(flag.fix)
  end

  def test_run_check_skips_sql_required_check_when_sql_missing
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    returned_result = runner.run_check(:check_eui, 'Energy Use Intensity', '90.1-2013')

    result = runner.check_results.last
    assert_equal(true, result.status == :skipped)
    assert_equal(1, runner.flags_by_check_method('check_eui').size)
    assert_equal(:info, runner.flags_by_check_method('check_eui').first.severity)

    assert_same(result, returned_result)
    assert_equal('check_eui', returned_result.name)
    assert_nil(returned_result.elapsed_seconds)
  end

  def test_prerequisite_skips_have_no_fix_in_reports_or_exports
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_eui, 'Energy', '90.1-2019')
    runner.run_checklist(:calibration, target_standard: '90.1-2019')
    envelope = runner.class.checklist_specs(:qa).find { |spec| spec[:method] == :check_envelope_conductance }
    runner.run_checks([envelope])
    assert(runner.check_results.all? { |result| result.status == :skipped })
    runner.all_flags.each do |flag|
      assert_nil(flag.fix)
      assert_nil(flag.to_h[:fix])
      refute_includes(flag.to_s, 'Fix:')
    end
    assert(JSON.parse(runner.export_json)['checks'].all? { |check| check['flags'].all? { |flag| flag['fix'].nil? } })
    assert(CSV.parse(runner.export_csv, headers: true).all? { |row| row['fix'].nil? })
    sections = OpenstudioStandards::QAQC.create_sections_from_check_results(runner.check_results)
    detail_tables = sections.flat_map { |section| section[:tables] }.select { |table| table[:header].include?('Fix') }
    refute_empty(detail_tables)
    assert(detail_tables.all? { |table| table[:data].all? { |row| row.last.nil? } })
    Dir.mktmpdir('qaqc-skipped-fix-') do |dir|
      runner.create_report(output_path: File.join(dir, 'report'), output_format: :both).each_value do |path|
        text = File.read(path)
        assert_includes(text, 'requires a completed annual simulation')
        refute_includes(text, 'Review the stated reason, provide the required information')
        refute_includes(text, 'Confirm that the modeled and benchmark buildings use comparable')
      end
    end
  end

  def test_runner_records_execution_time_for_passes_and_failures
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    times = [10.0, 11.25, 20.0, 20.5]
    Process.stub(:clock_gettime, ->(_clock) { times.shift }) do
      result = runner.run_check(:check_plenum_loads, 'General', '90.1-2013')
      assert_equal(1.25, result.elapsed_seconds)
      failed = runner.run_check(:nonexistent_check, 'General')
      assert_equal(:execution_error, failed.status)
      assert_equal(0.5, failed.elapsed_seconds)
    end
    skipped = runner.run_check(:check_eui, 'Energy Use Intensity', '90.1-2013')
    assert_nil(skipped.elapsed_seconds)

    sections = OpenstudioStandards::QAQC.create_sections_from_check_results(runner.check_results)
    summaries = sections.flat_map { |section| section[:tables] }.select { |table| table[:title] == 'Check summary' }
    assert(summaries.all? { |summary| summary[:header].include?('Time (s)') })
    times_by_name = summaries.flat_map { |summary| summary[:data] }.to_h { |row| [row[0], row[5]] }
    assert_equal('1.250', times_by_name['Plenum Loads'])
    assert_equal('0.500', times_by_name['nonexistent_check'])
    assert_equal('N/A', times_by_name['check_eui'])
    runtime = sections.find { |section| section[:id] == 'qaqc-runtime-diagnostics' }
    assert_equal([['EnergyPlus simulation run time', 'N/A'], ['Total QAQC runtime', '1.750']],
                 runtime[:tables].first[:data])
    assert_equal('1.250', runtime[:tables].last[:data].find { |row| row.first == 'Pre-Simulation Checks' }.last)
    assert_equal('0.500', runtime[:tables].last[:data].find { |row| row.first == 'Checks with Unspecified Phase' }.last)
    assert_equal([1.25, 0.5, nil], JSON.parse(runner.export_json)['checks'].map { |check| check['elapsed_seconds'] })
    assert_equal(['1.25', '0.5', nil], CSV.parse(runner.export_csv, headers: true).map { |row| row['elapsed_seconds'] })
  end

  def test_run_check_requires_sql_override_forces_the_real_check_to_run
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model, benchmark_sql: Struct.new(:connectionOpen).new(true))
    # check_eui is sql-required by default; forcing requires_sql: false makes it actually call
    # the check (which will itself rescue the missing sql file and raise its own :error flag,
    # rather than being skipped by QAQCRunner's prerequisite system)
    runner.run_check(:check_eui, 'Energy Use Intensity', '90.1-2013', requires_sql: false)

    result = runner.check_results.last
    assert_equal(false, result.status == :skipped)
  end

  def test_run_checks_batch_runs_each_spec_in_order
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    specs = [
      { method: :check_plenum_loads, category: 'General', args: ['90.1-2013'] },
      { method: :check_occupied_zones_conditioned, category: 'General', args: ['90.1-2013'] }
    ]
    results = runner.run_checks(specs)

    assert_equal(2, results.size)
    assert_equal(2, runner.check_results.size)
    assert_equal('check_plenum_loads', runner.check_results[0].check_method)
    assert_equal('check_occupied_zones_conditioned', runner.check_results[1].check_method)
  end

  def test_flag_filtering_methods
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2013')
    runner.run_check(:check_eui, 'Energy Use Intensity', '90.1-2013')

    assert_equal(1, runner.flags_by_severity(:error).size)
    assert_equal(1, runner.flags_by_severity('info').size)
    assert_equal(1, runner.flags_by_object('ThermalZone', 'Plenum Zone').size)
    assert_equal(0, runner.flags_by_object('ThermalZone', 'Nonexistent Zone').size)
    assert_equal(1, runner.flags_by_category('General').size)
    assert_equal(0, runner.flags_by_category('Nonexistent Category').size)
    assert_equal(1, runner.flags_by_check_method(:check_plenum_loads).size)
  end

  def test_check_results_supply_html_reporting
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2013')

    sections = OpenstudioStandards::QAQC.create_sections_from_check_results(runner.check_results)
    refute_empty(sections)
  end

  def test_report_groups_checks_by_phase_including_skips_and_custom_specs
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_checks([
                        { method: :check_plenum_loads, category: 'General' },
                        { method: :check_eui, category: 'Energy', args: ['90.1-2019'] },
                        { method: :check_internal_loads, category: 'Loads', args: ['ICC IECC 2015'], requires_standard: true,
                          prerequisites: [:simulation_sql], requires_sql: true },
                        { method: :custom_check, category: 'Custom', phase: :pre_simulation },
                        { method: :other_check, category: 'Custom' }
                      ])
    assert_equal([:pre_simulation, :post_simulation, :post_simulation, :pre_simulation, nil],
                 runner.check_results.map(&:phase))
    sections = OpenstudioStandards::QAQC.create_sections_from_check_results(runner.check_results)
    rows = sections.to_h do |section|
      summary = section[:tables].find { |table| table[:title] == 'Check summary' }
      [section[:title], summary.nil? ? [] : summary[:data].map(&:first)]
    end
    assert_equal(['Plenum Loads', 'custom_check'], rows.fetch('Pre-Simulation Checks'))
    assert_equal(['check_internal_loads'], rows.fetch('Post-Simulation Checks'))
    assert_equal(['check_eui'], rows.fetch('Typical Building EUI Comparison'))
    assert_equal(['other_check'], rows.fetch('Checks with Unspecified Phase'))
    assert_raises(ArgumentError) { runner.run_checks([{ method: :custom_check, category: 'Custom', phase: :invalid }]) }
  end

  def test_report_navigation_and_section_order_in_both_formats
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2019')
    runner.run_check(:check_energyplus_diagnostics, 'Simulation Diagnostics', err_path: 'missing.err')
    runner.run_check(:check_eui, 'Energy', '90.1-2019')
    runner.run_checklist(:calibration, target_standard: '90.1-2019')
    expected = [
      ['check-results-summary', 'Check Results Summary'],
      ['model-and-site-information', 'Model and Site Information'],
      ['pre-simulation-checks', 'Pre-Simulation Checks'],
      ['energyplus-simulation-diagnostics', 'EnergyPlus Simulation Diagnostics'],
      ['post-simulation-checks', 'Post-Simulation Checks'],
      ['unmet-hours', 'Unmet Hours'],
      ['typical-building-eui-comparison', 'Typical Building EUI Comparison'],
      ['calibration', 'Calibration'],
      ['qaqc-runtime-diagnostics', 'QAQC Runtime Diagnostics']
    ]
    Dir.mktmpdir('qaqc-navigation-') do |dir|
      paths = runner.create_report(output_path: File.join(dir, 'report'), output_format: :both)
      html = File.read(paths[:html])
      markdown = File.read(paths[:markdown])
      positions = expected.map do |id, title|
        assert_includes(html, "href=\"##{id}\"")
        assert_includes(markdown, "[#{title}](##{id})")
        assert_includes(markdown, "<a id=\"#{id}\"></a>")
        html.index("<section id=\"#{id}\">")
      end
      refute_includes(positions, nil)
      assert_equal(positions.sort, positions)
      post = html[positions[4]...positions[5]]
      comparison = html[positions[6]...positions[7]]
      refute_includes(post, 'check_eui')
      assert_includes(comparison, 'check_eui')
      assert_includes(html[positions[7]...positions[8]], 'check_calibration')
      assert_includes(html[positions[8]..], 'Total QAQC runtime')
      assert_operator(html.index(OpenstudioStandards::QAQC::REPORT_DESCRIPTION), :<, html.index('Table of Contents'))
      introduction = html[html.index(OpenstudioStandards::QAQC::REPORT_DESCRIPTION)...html.index('<nav aria-label="Table of Contents">')]
      expected.each do |_id, title|
        assert_match(%r{<li><strong>#{Regexp.escape(title)}:</strong>\s*[^<]+</li>}, introduction)
      end
      assert_match(%r{<p>Notes:</p>\s*<ul>\s*<li>Flag counts.*?</li>\s*<li>Time \(s\).*?</li>\s*<li>Repeated similar findings.*?</li>\s*</ul>}m, introduction)
    end
  end

  def test_html_report_keeps_only_status_cells_on_one_line
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2019')
    runner.run_checks([{ method: :custom_check, category: 'Custom', phase: :pre_simulation }])
    Dir.mktmpdir('qaqc-status-') do |dir|
      path = runner.create_report(output_path: File.join(dir, 'report.html'))[:html]
      document = Nokogiri::HTML(File.read(path))
      assert_match(/\.check-status\s*\{[^}]*white-space:\s*nowrap;[^}]*overflow-wrap:\s*normal;/, document.at_css('style').text)
      table = document.at_css('#pre-simulation-checks > table')
      statuses = table.css('tbody > tr').map { |row| row.css('td')[3] }
      assert_equal(['findings', 'execution_error'], statuses.map(&:text))
      assert(statuses.all? { |cell| cell['class'] == 'check-status' })
      assert_empty(table.css('tbody > tr > td.check-status:not(:nth-child(4))'))
    end
  end

  def test_appendix_g_system_screen_requires_explicit_request
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    refute_includes(runner_class.default_check_specs('90.1-2019').map { |spec| spec[:method] }, :check_hvac_system_type)
    runner_class::CHECKLISTS.each do |name|
      specs = runner_class.checklist_specs(name, target_standard: '90.1-2019')
      refute_includes(specs.map { |spec| spec[:method] }, :check_hvac_system_type)
    end
    runner = runner_class.new(model: @model)
    called = nil
    screen = lambda do |category, standard|
      called = [category, standard]
      OpenstudioStandards::QAQC::CheckResult.new(check_method: 'check_hvac_system_type', category: category)
    end
    result = OpenstudioStandards::QAQC.stub(:check_hvac_system_type, screen) do
      runner.run_check(:check_hvac_system_type, 'HVAC', '90.1-2019')
    end
    assert_equal(['HVAC', '90.1-2019'], called)
    assert_equal(:passed, result.status)
    assert_equal(:pre_simulation, result.phase)
    assert_equal('Appendix G baseline system-type screen', result.reference_basis)
  end

  def test_runner_writes_selected_report_formats_and_escapes_markdown
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2019')
    runner.run_check(:check_eui, 'Energy', '90.1-2019')
    runner.check_results.first.flags.first.message.replace("Room | <script>bad</script>\nsecond line")
    Dir.mktmpdir('qaqc-report-') do |dir|
      path = File.join(dir, 'review.html')
      assert_equal({ html: path }, runner.create_report(output_path: path, reference_standard: '90.1-2019'))
      refute(File.exist?(File.join(dir, 'review.md')))
      markdown_path = File.join(dir, 'review.md')
      assert_equal({ markdown: markdown_path }, runner.create_report(output_path: path, output_format: :markdown))
      markdown = File.read(markdown_path)
      assert_includes(markdown, '**Reference standard:** Not specified')
      assert_includes(markdown, '## Pre-Simulation Checks')
      assert_includes(markdown, '## Post-Simulation Checks')
      assert_includes(markdown, 'Room \| &lt;script&gt;bad&lt;/script&gt;<br>second line')
      both = runner.create_report(output_path: File.join(dir, 'both'), output_format: 'both',
                                  reference_standard: '90.1-2019')
      assert_equal([:html, :markdown], both.keys)
      [both[:html], both[:markdown]].each do |report|
        text = File.read(report)
        assert_includes(text, '90.1-2019')
        assert_includes(text, 'Pre-Simulation Checks')
        assert_includes(text, 'Post-Simulation Checks')
        assert_includes(text, 'Plenum Loads')
      end
      assert_includes(File.read(both[:html]), 'check_eui')
      assert_includes(File.read(both[:markdown]), 'check\_eui')
      assert_raises(ArgumentError) { runner.create_report(output_path: path, output_format: :pdf) }
      assert_raises(ArgumentError) { runner.create_report(output_path: File.join(dir, 'bad.pdf')) }
    end
  end

  def test_results_retain_metadata_and_flag_objects_without_a_recording_registry
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2013')

    check = runner.check_results.first
    assert_equal('Plenum Loads', check.name)
    assert_equal(:findings, check.status)
    assert_same(check.flags.first, runner.all_flags.first)
    assert_equal('Plenum Zone', check.flags.first.object_name)
  end

  def test_default_check_specs_includes_site_checks
    specs = OpenstudioStandards::QAQC::QAQCRunner.default_check_specs('90.1-2013')
    methods = specs.map { |spec| spec[:method] }
    assert_includes(methods, :check_site_location_matches_weather_file)
    assert_includes(methods, :check_design_day_weather_file_alignment)
    assert_includes(methods, :check_climate_zone_matches_weather_file)
    assert_includes(methods, :check_weather_file_anomalies)
    assert_includes(methods, :check_water_mains_temperature)
    assert_includes(methods, :check_ground_temperatures_set)
    assert_includes(methods, :check_hvac_efficiency)
    refute_includes(methods, :check_weather_files)
  end

  def test_checklists_skip_standard_dependent_checks_without_a_target_standard
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    specs = runner_class.checklist_specs(:qa)
    runner = runner_class.new(model: @model)
    envelope_spec = specs.find { |spec| spec[:method] == :check_envelope_conductance }
    generic_specs = specs.select do |spec|
      [:check_plenum_loads, :check_schedule_coordination, :check_occupied_zones_conditioned].include?(spec[:method])
    end

    refute_nil(envelope_spec)
    assert(envelope_spec[:requires_standard])
    skipped = runner.run_checks([envelope_spec]).first
    assert_equal(:skipped, skipped.status)
    assert_equal(:info, skipped.flags.first.severity)
    assert_includes(skipped.skip_reason, 'no standard was provided')

    assert_equal(3, generic_specs.size)
    assert(generic_specs.none? { |spec| spec[:requires_standard] })
    generic_results = runner.run_checks(generic_specs)
    assert(generic_results.all? { |result| result.status != :skipped && result.status != :execution_error })
  end

  def test_checklists_partition_default_checks_and_identify_requirements
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    qa = runner_class.checklist_specs(:qa, target_standard: '90.1-2013')
    qc = runner_class.checklist_specs(:qc_basic, target_standard: '90.1-2013')
    benchmark = runner_class.checklist_specs(:qc_benchmark, target_standard: '90.1-2013')
    calibration = runner_class.checklist_specs(:calibration, target_standard: '90.1-2013')
    defaults = runner_class.default_check_specs('90.1-2013').map { |spec| spec[:method] }

    assert_empty(qa.map { |spec| spec[:method] } & qc.map { |spec| spec[:method] })
    assert_equal(defaults.sort, (qa + benchmark + calibration).map { |spec| spec[:method] }.sort)
    assert(qa.all? { |spec| spec[:phase] == :pre_simulation && !spec[:requires_sql] })
    assert(qc.all? { |spec| spec[:phase] == :post_simulation })
    diagnostic_spec = qc.find { |spec| spec[:method] == :check_energyplus_diagnostics }
    refute(diagnostic_spec[:requires_sql])
    refute_includes(diagnostic_spec[:prerequisites], :simulation_sql)
    assert(qc.reject { |spec| spec == diagnostic_spec }.all? { |spec| spec[:prerequisites].include?(:simulation_sql) })
    assert_includes(qa.map { |spec| spec[:method] }, :check_air_loop_fan_power)
    assert_includes(qc.map { |spec| spec[:method] }, :check_air_loop_temperatures)
    assert_includes(calibration.first[:prerequisites], :utility_bills)
    assert_equal(qc, runner_class.checklist_specs('qc', target_standard: '90.1-2013'))
  end

  def test_named_checklist_groups_and_legacy_aliases
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    target = '90.1-2013'
    {
      model_readiness: [:qa],
      simulation_review: [:qc, :qc_basic],
      reference_alignment: [:ashrae_90_1],
      utility_bill_calibration: [:calibration]
    }.each do |name, aliases|
      specs = runner_class.checklist_specs(name, target_standard: target)
      aliases.each { |legacy| assert_equal(specs, runner_class.checklist_specs(legacy, target_standard: target)) }
    end

    basic = runner_class.checklist_specs(:simulation_review, target_standard: target)
    comparison = runner_class.checklist_specs(:benchmark_comparison, target_standard: target)
    legacy = runner_class.checklist_specs(:qc_benchmark, target_standard: target)
    assert_equal([:check_heating_cooling_peak_demand, :check_eui, :check_eui_by_end_use],
                 comparison.map { |spec| spec[:method] })
    assert(comparison.all? { |spec| spec[:prerequisites].include?(:benchmark_sql) })
    assert_empty(basic.map { |spec| spec[:method] } & comparison.map { |spec| spec[:method] })
    assert_equal(legacy, (basic + comparison).sort_by { |spec| legacy.index(spec) })
    assert_raises(ArgumentError) { runner_class.checklist_specs(:reference_alignment, target_standard: 'NECB2011') }
  end

  def test_icc_internal_loads_move_to_qc_and_require_sql
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    qa = runner_class.checklist_specs(:qa, target_standard: 'ICC IECC 2015')
    qc = runner_class.checklist_specs(:qc_basic, target_standard: 'ICC IECC 2015')
    refute_includes(qa.map { |spec| spec[:method] }, :check_internal_loads)
    spec = qc.find { |item| item[:method] == :check_internal_loads }
    refute_nil(spec)
    assert(spec[:requires_sql])
    runner = runner_class.new(model: @model)
    runner.run_checks([spec])
    assert(runner.check_results.last.status == :skipped)
    assert_includes(runner.all_flags.last.message, 'completed annual simulation')
  end

  def test_qc_basic_reports_missing_simulation_without_running_checks
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    results = runner.run_checklist(:qc_basic, target_standard: '90.1-2013')

    refute_empty(results)
    assert(runner.check_results.all? { |result| (result.status == :skipped) })
    diagnostics, other = runner.check_results.partition { |result| result.check_method == 'check_energyplus_diagnostics' }
    assert_includes(diagnostics.first.skip_reason, 'No error-file path')
    assert_includes(diagnostics.first.flags.first.fix, 'Supply err_path')
    assert(other.flat_map(&:flags).all? { |flag| flag.message.include?('completed annual simulation') })
    assert_equal(results, runner.check_results)
  end

  def test_energyplus_diagnostics_without_sql_in_reports
    Dir.mktmpdir('qaqc-energyplus-') do |dir|
      err_path = File.join(dir, 'failed.err')
      File.write(err_path, <<~ERR)
           ** Warning ** A warning
           ** Severe  ** Problem <script> at component
           **   ~~~   ** First instance details
           ** Severe  ** Problem <script> at component
           **   ~~~   ** Second instance details
           **  Fatal  ** Simulation cannot continue
           **   ~~~   ** Fatal details
           ************* EnergyPlus Terminated--Error(s) Detected. 18 Warning; 7 Severe Errors; Elapsed Time=00hr 00min 01.00sec
      ERR
      runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model, err_path: err_path)
      spec = runner.class.checklist_specs(:qc_basic).find { |item| item[:method] == :check_energyplus_diagnostics }
      result = runner.run_checks([spec]).first
      assert_equal(:post_simulation, result.phase)
      assert_equal(:findings, result.status)
      assert_equal('Terminated', result.details[:completion])
      assert_equal([18, 7, 1], result.details.values_at(:warning_count, :severe_count, :fatal_count))
      assert_equal(2, result.flags.count { |flag| flag.object_type == 'EnergyPlus Severe' })
      assert_equal(1, result.flags.count { |flag| flag.object_type == 'EnergyPlus Fatal' })
      assert(result.flags.all? { |flag| !flag.fix.to_s.empty? })
      assert_includes(result.flags.find { |flag| flag.object_type == 'EnergyPlus Fatal' }.fix, 'severe or fatal diagnostic')
      assert_equal(err_path, JSON.parse(runner.export_json)['checks'].first['details']['source'])

      paths = runner.create_report(output_path: File.join(dir, 'report.html'), output_format: :both)
      html = File.read(paths[:html])
      markdown = File.read(paths[:markdown])
      assert_includes(html, 'Simulation Diagnostics')
      assert_includes(html, 'Show 2 instances')
      assert_includes(html, '&lt;script&gt;')
      refute_includes(html, 'Problem <script>')
      ['First instance details', 'Second instance details', 'Fatal details'].each do |text|
        assert_includes(html, text)
        assert_includes(markdown, text)
      end
      result.flags.map(&:fix).uniq.each do |fix|
        assert_includes(html, ERB::Util.html_escape(fix))
        assert_includes(markdown, fix)
      end
    end
  end

  def test_energyplus_diagnostics_finds_error_file_beside_sql_and_handles_missing_files
    Dir.mktmpdir('qaqc-energyplus-') do |dir|
      path = File.join(dir, 'eplusout.err')
      File.write(path, "Program Version,EnergyPlus\n   ************* EnergyPlus Completed Successfully-- 5 Warning; 0 Severe Errors; Elapsed Time=00hr 00min 01.00sec\n")
      sql = Struct.new(:path, :connectionOpen).new(File.join(dir, 'eplusout.sql'), true)
      runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model, sql: sql)
      result = runner.run_check(:check_energyplus_diagnostics, 'Simulation Diagnostics')
      assert_equal('Completed successfully', result.details[:completion])
      assert_equal(1.0, result.details[:simulation_runtime_seconds])
      assert_equal([5, 0, 0], result.details.values_at(:warning_count, :severe_count, :fatal_count))
      assert_equal(path, result.details[:source])
      missing = runner.run_check(:check_energyplus_diagnostics, 'Simulation Diagnostics', err_path: File.join(dir, 'missing.err'))
      assert_equal(:skipped, missing.status)
      assert_includes(missing.skip_reason, 'not found')
      assert_nil(missing.details[:warning_count])
      assert_includes(missing.flags.first.fix, 'error-file path')
      File.stub(:foreach, ->(*_args, **_kwargs) { raise Errno::EACCES, 'error file' }) do
        unreadable = runner.run_check(:check_energyplus_diagnostics, 'Simulation Diagnostics', err_path: path)
        assert_equal(:skipped, unreadable.status)
        assert_includes(unreadable.skip_reason, 'could not be read')
        assert_includes(unreadable.flags.first.fix, 'read permissions')
        [missing, unreadable].each do |check|
          sections = OpenstudioStandards::QAQC.create_sections_from_check_results([check])
          table = sections.find { |section| section[:title] == 'EnergyPlus Simulation Diagnostics' }[:tables].last
          assert_equal(check.flags.map(&:message), table[:data].map { |row| row[3] })
          assert_equal(check.flags.map(&:fix), table[:data].map(&:last))
        end
      end
      File.write(path, "   ** Severe  ** Incomplete run\n   **   ~~~   ** More details\n")
      incomplete = runner.run_check(:check_energyplus_diagnostics, 'Simulation Diagnostics')
      assert_equal('Unknown or incomplete', incomplete.details[:completion])
      assert_nil(incomplete.details[:simulation_runtime_seconds])
      assert_equal('Observed message records; totals unavailable', incomplete.details[:count_basis])
      assert_equal(1, incomplete.details[:severe_count])
      File.write(path, "   *************  ** Severe  ** Recurring severe error\n" \
                       "   *************  **   ~~~   ** This error occurred 4 total times;\n" \
                       "   ************* EnergyPlus Completed Successfully-- 0 Warning; 4 Severe Errors;\n")
      recurring = runner.run_check(:check_energyplus_diagnostics, 'Simulation Diagnostics')
      assert_equal(4, recurring.details[:severe_count])
      assert_equal('EnergyPlus Severe (recurring summary)', recurring.flags.first.object_type)
      assert_includes(recurring.flags.first.message, '4 total times')
      File.write(path, "   ************* EnergyPlus Completed Successfully-- 0 Warning; 4 Severe Errors;\n")
      missing_messages = runner.run_check(:check_energyplus_diagnostics, 'Simulation Diagnostics')
      assert_equal(:findings, missing_messages.status)
      assert_equal(:error, missing_messages.flags.first.severity)
      sections = OpenstudioStandards::QAQC.create_sections_from_check_results([missing_messages])
      diagnostic_table = sections.find { |section| section[:title] == 'EnergyPlus Simulation Diagnostics' }[:tables].last
      assert_includes(diagnostic_table[:data].first[3], 'individual severe messages could not be found')
    end
  end

  def test_qa_runs_without_simulation_sql
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_checklist(:qa, target_standard: '90.1-2013')
    refute_empty(runner.check_results)
    refute(runner.check_results.any? { |result| (result.status == :skipped) })
    refute_includes(runner.check_results.map(&:check_method), 'check_eui')
  end

  def test_calibration_reports_missing_utility_bills
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_checklist(:calibration, target_standard: '90.1-2013')
    assert(runner.check_results.last.status == :skipped)
    assert_includes(runner.all_flags.last.message, 'requires utility bills')
    assert_includes(runner.all_flags.last.message, 'completed annual simulation')

    result = runner.run_check(:check_calibration, 'Calibration', requires_sql: false)
    assert_equal(:findings, result.status, result.execution_error)
    assert_includes(result.flags.first.message, 'calibration could not be assessed')
    refute_empty(result.flags.first.fix)
  end

  def test_benchmark_checklist_extends_basic_and_reports_missing_sql
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    basic = runner_class.checklist_specs(:qc_basic, target_standard: '90.1-2013')
    benchmark = runner_class.checklist_specs(:qc_benchmark, target_standard: '90.1-2013')
    assert_equal(basic, benchmark.select { |spec| basic.include?(spec) })
    eui_specs = benchmark.select { |spec| [:check_eui, :check_eui_by_end_use].include?(spec[:method]) }
    assert_equal([:check_eui, :check_eui_by_end_use], eui_specs.map { |spec| spec[:method] })
    assert_empty(basic.map { |spec| spec[:method] } & eui_specs.map { |spec| spec[:method] })
    assert(eui_specs.all? { |spec| spec[:purposes].include?(:benchmark_comparison) })
    assert(eui_specs.all? { |spec| spec[:prerequisites].include?(:benchmark_sql) })
    peak_spec = benchmark.find { |spec| spec[:method] == :check_heating_cooling_peak_demand }
    refute_nil(peak_spec)
    assert_includes(peak_spec[:prerequisites], :benchmark_sql)
    refute_includes(basic.map { |spec| spec[:method] }, :check_heating_cooling_peak_demand)
    assert_includes(basic.map { |spec| spec[:method] }, :check_annual_lighting_use)
    assert_equal(basic.size + 3, benchmark.size)
    runner = runner_class.new(model: @model)
    runner.run_checks([benchmark.last])
    assert(runner.check_results.last.status == :skipped)
    assert_includes(runner.all_flags.last.message, 'benchmark sql file')
    assert_includes(runner.all_flags.last.message, 'simulation sql file')

    runner.benchmark_sql = Struct.new(:connectionOpen).new(false)
    runner.run_checks([benchmark.last])
    assert_includes(runner.all_flags.last.message, 'benchmark sql file')

    runner.benchmark_sql = Struct.new(:connectionOpen).new(true)
    runner.run_checks([benchmark.last])
    assert(runner.check_results.last.status == :skipped)
    assert_includes(runner.all_flags.last.message, 'completed annual simulation')
    refute_includes(runner.all_flags.last.message, 'benchmark sql file')
    assert_includes(runner.export_json, 'completed annual simulation')
  end

  def test_eui_checks_require_benchmark_sql
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    specs = runner_class.checklist_specs(:qc_benchmark, target_standard: '90.1-2013').select do |spec|
      [:check_eui, :check_eui_by_end_use].include?(spec[:method])
    end
    sql = Struct.new(:connectionOpen).new(true)
    runner = runner_class.new(model: @model, sql: sql)
    runner.run_checks(specs)
    assert(runner.check_results.all? { |result| result.status == :skipped })
    assert(runner.all_flags.all? { |flag| flag.message.include?('benchmark sql file') })
    runner = runner_class.new(model: @model, sql: sql, benchmark_sql: sql)
    check = OpenstudioStandards::QAQC::CheckResult.new(check_method: 'check_air_loop_temperatures')
    OpenstudioStandards::QAQC.stub(:check_eui, check) do
      OpenstudioStandards::QAQC.stub(:check_eui_by_end_use, check) do
        runner.run_checks(specs)
      end
    end
    assert_equal(2, runner.check_results.size)
    refute(runner.check_results.any? { |result| (result.status == :skipped) })
  end

  def test_efficiency_check_uses_numeric_cooling_coil_cops
    single_speed_coil = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(@model)
    single_speed_coil.setRatedTotalCoolingCapacity(10_000.0)
    two_speed_coil = OpenStudio::Model::CoilCoolingDXTwoSpeed.new(@model)
    two_speed_coil.setRatedHighSpeedTotalCoolingCapacity(10_000.0)
    standard = Object.new
    def standard.coil_cooling_dx_single_speed_standard_minimum_cop(_coil)
      3.0
    end
    def standard.coil_cooling_dx_two_speed_standard_minimum_cop(_coil)
      3.0
    end
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    Standard.stub(:build, standard) { runner.run_check(:check_hvac_efficiency, 'HVAC', '90.1-2013') }
    assert_equal(:passed, runner.check_results.last.status, runner.check_results.last.execution_error)
  end

  def test_efficiency_check_compares_packaged_heat_pump_cooling_and_heating
    cooling = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(@model)
    cooling.setName('Packaged Cooling')
    cooling.setRatedTotalCoolingCapacity(3_000.0)
    cooling.setRatedCOP(1.0)
    heating = OpenStudio::Model::CoilHeatingDXSingleSpeed.new(@model)
    heating.setName('Packaged Heating')
    heating.setRatedCOP(1.0)
    fan = OpenStudio::Model::FanOnOff.new(@model)
    supplemental = OpenStudio::Model::CoilHeatingElectric.new(@model)
    OpenStudio::Model::ZoneHVACPackagedTerminalHeatPump.new(@model, @model.alwaysOnDiscreteSchedule,
                                                            fan, heating, cooling, supplemental)
    standard = Standard.build('90.1-2019')
    expected_cooling = standard.coil_cooling_dx_single_speed_standard_minimum_cop(cooling, false, false, true)
    expected_heating = standard.coil_heating_dx_single_speed_standard_minimum_cop(heating, false, false, true)
    assert_kind_of(Numeric, expected_cooling)
    assert_kind_of(Numeric, expected_heating)
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    result = runner.run_check(:check_hvac_efficiency, 'HVAC', '90.1-2019')
    assert_equal(:findings, result.status, result.execution_error)
    assert_in_delta(expected_cooling, result.flags.find { |flag| flag.object_name == 'Packaged Cooling' }.expected_value, 0.0001)
    assert_in_delta(expected_heating, result.flags.find { |flag| flag.object_name == 'Packaged Heating' }.expected_value, 0.0001)
  end

  def test_efficiency_checks_treat_false_references_as_unassessed
    single = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(@model)
    single.setName('Missing Single')
    single.setRatedTotalCoolingCapacity(10_000.0)
    nil_single = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(@model)
    nil_single.setName('Nil Single')
    nil_single.setRatedTotalCoolingCapacity(10_000.0)
    valid_single = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(@model)
    valid_single.setName('Valid Single')
    valid_single.setRatedTotalCoolingCapacity(10_000.0)
    valid_single.setRatedCOP(1.0)
    two = OpenStudio::Model::CoilCoolingDXTwoSpeed.new(@model)
    two.setName('Missing Two')
    two.setRatedHighSpeedTotalCoolingCapacity(10_000.0)
    boiler = OpenStudio::Model::BoilerHotWater.new(@model)
    boiler.setName('Missing Boiler')
    boiler.setNominalCapacity(10_000.0)
    standard = Object.new
    def standard.coil_cooling_dx_single_speed_standard_minimum_cop(coil)
      return nil if coil.name.to_s == 'Nil Single'
      return 3.0 if coil.name.to_s == 'Valid Single'

      false
    end

    def standard.coil_cooling_dx_two_speed_standard_minimum_cop(_coil)
      false
    end

    def standard.boiler_hot_water_standard_minimum_thermal_efficiency(_boiler)
      false
    end
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    result = Standard.stub(:build, standard) { runner.run_check(:check_hvac_efficiency, 'HVAC', '90.1-2019') }
    assert_equal(:findings, result.status, result.execution_error)
    assert_equal(['Missing Boiler', 'Missing Single', 'Missing Two', 'Nil Single', 'Valid Single'], result.flags.map(&:object_name).sort)
    unavailable = result.flags.reject { |flag| flag.object_name == 'Valid Single' }
    assert(unavailable.all? { |flag| flag.severity == :warning && flag.fix.include?('reference') })
    assert_in_delta(3.0, result.flags.find { |flag| flag.object_name == 'Valid Single' }.expected_value, 0.0001)
  end

  def test_efficiency_check_compares_ptac_against_older_90_1_standard
    cooling = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(@model)
    cooling.setName('Packaged Air Conditioner')
    cooling.setRatedTotalCoolingCapacity(3_000.0)
    cooling.setRatedCOP(1.0)
    fan = OpenStudio::Model::FanOnOff.new(@model)
    heating = OpenStudio::Model::CoilHeatingElectric.new(@model)
    OpenStudio::Model::ZoneHVACPackagedTerminalAirConditioner.new(@model, @model.alwaysOnDiscreteSchedule,
                                                                  fan, heating, cooling)
    standard = Standard.build('90.1-2007')
    expected = standard.coil_cooling_dx_single_speed_standard_minimum_cop(cooling, false, false, true)
    assert_kind_of(Numeric, expected)
    result = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model).run_check(:check_hvac_efficiency, 'HVAC', '90.1-2007')
    assert_equal(:findings, result.status, result.execution_error)
    assert_in_delta(expected, result.flags.find { |flag| flag.object_name == 'Packaged Air Conditioner' }.expected_value, 0.0001)
  end

  def test_plant_capacity_handles_stratified_heater_capacity_getters
    plant = OpenStudio::Model::PlantLoop.new(@model)
    heater = OpenStudio::Model::WaterHeaterStratified.new(@model)
    heater.setHeater1Capacity(2_500.0)
    heater.setHeater2Capacity(3_000.0)
    plant.addSupplyBranchForComponent(heater)
    coil = OpenStudio::Model::CoilHeatingWater.new(@model)
    coil.setRatedCapacity(5_500.0)
    plant.addDemandBranchForComponent(coil)
    assert_in_delta(5_500.0, OpenstudioStandards::HVAC.plant_loop_total_heating_capacity(plant), 0.001)
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    result = runner.run_check(:check_plant_loop_capacity, 'HVAC', '90.1-2019')
    assert_equal(:passed, result.status, result.execution_error)
    heater.autosizeHeater1Capacity
    assert_in_delta(3_000.0, OpenstudioStandards::HVAC.plant_loop_total_heating_capacity(plant), 0.001)
    result = runner.run_check(:check_plant_loop_capacity, 'HVAC', '90.1-2019')
    assert_equal(:findings, result.status, result.execution_error)
    assert_equal(:info, result.flags.first.severity)
    assert_includes(result.flags.first.fix, 'heater 1 capacity')
  end

  def test_fan_checks_handle_missing_airflow_and_optional_coefficients
    loop = OpenStudio::Model::AirLoopHVAC.new(@model)
    fan = OpenStudio::Model::FanConstantVolume.new(@model)
    fan.setName('Sized Fan')
    fan.setMaximumFlowRate(1.0)
    fan.addToNode(loop.supplyInletNode)
    expected = OpenStudio.convert(fan.pressureRise / fan.fanEfficiency, 'W*s/m^3', 'W*min/ft^3').get
    assert_in_delta(expected, OpenstudioStandards::HVAC.fan_rated_w_per_cfm(fan), 0.0001)
    missing_loop = OpenStudio::Model::AirLoopHVAC.new(@model)
    missing = OpenStudio::Model::FanConstantVolume.new(@model)
    missing.setName('Unsized Fan')
    missing.addToNode(missing_loop.supplyInletNode)
    variable = OpenStudio::Model::FanVariableVolume.new(@model)
    variable.setName('Missing Fan Coefficient')
    variable.setMaximumFlowRate(1.0)
    variable.resetFanPowerCoefficient3
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    power = runner.run_check(:check_air_loop_fan_power, 'HVAC', '90.1-2019')
    refute_equal(:execution_error, power.status, power.execution_error)
    missing_flag = power.flags.find { |flag| flag.object_name == 'Unsized Fan' }
    assert_equal(:info, missing_flag.severity)
    assert_includes(missing_flag.fix, 'design airflow')
    part_load = runner.run_check(:check_hvac_part_load_efficiency, 'HVAC', '90.1-2019')
    refute_equal(:execution_error, part_load.status, part_load.execution_error)
    coefficient_flag = part_load.flags.find { |flag| flag.object_name == 'Missing Fan Coefficient' }
    assert_equal(:info, coefficient_flag.severity)
    assert_includes(coefficient_flag.fix, 'polynomial coefficients')
  end

  def test_pump_checks_report_unavailable_flow_and_power
    plant = OpenStudio::Model::PlantLoop.new(@model)
    plant.sizingPlant.setLoopType('Heating')
    pump = OpenStudio::Model::PumpConstantSpeed.new(@model)
    pump.setName('Pump Missing Flow')
    pump.addToNode(plant.supplyInletNode)
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    [:check_hvac_efficiency, :check_pump_power].each do |method|
      result = runner.run_check(method, 'HVAC', '90.1-2019')
      refute_equal(:execution_error, result.status, result.execution_error)
      flag = result.flags.find { |item| item.object_name == 'Pump Missing Flow' }
      assert_equal(:info, flag.severity)
      assert_includes(flag.message, 'flow is unavailable')
    end
    pump.setRatedFlowRate(0.01)
    result = runner.run_check(:check_pump_power, 'HVAC', '90.1-2019')
    flag = result.flags.find { |item| item.object_name == 'Pump Missing Flow' }
    assert_equal(:info, flag.severity)
    assert_includes(flag.message, 'pump power')

    headered_loop = OpenStudio::Model::PlantLoop.new(@model)
    headered_loop.sizingPlant.setLoopType('Heating')
    headered = OpenStudio::Model::HeaderedPumpsConstantSpeed.new(@model)
    headered.setName('Headered Pump')
    headered.addToNode(headered_loop.supplyInletNode)
    result = runner.run_check(:check_pump_power, 'HVAC', '90.1-2019')
    flag = result.flags.find { |item| item.object_name == 'Headered Pump' }
    assert_equal(:info, flag.severity)
    assert_includes(flag.message, 'flow is unavailable')
    headered.setTotalRatedFlowRate(0.01)
    result = runner.run_check(:check_pump_power, 'HVAC', '90.1-2019')
    flag = result.flags.find { |item| item.object_name == 'Headered Pump' }
    assert_equal(:info, flag.severity)
    assert_includes(flag.message, 'pump power')
    result = OpenstudioStandards::QAQC::CheckResult.new(check_method: 'check_pump_power')
    pump.stub(:ratedFlowRate, OpenStudio::OptionalDouble.new(0.0)) do
      OpenstudioStandards::QAQC.send(:with_available_pump_flow, [pump], 'PumpConstantSpeed', result, 'check_pump_power', '90.1-2019')
    end
    flag = result.flags.first
    assert_equal(:info, flag.severity)
    assert_includes(flag.message, 'flow is not positive')
  end

  def test_part_load_fan_check_handles_missing_reference_coefficient
    fan = OpenStudio::Model::FanVariableVolume.new(@model)
    fan.setName('Fan With Missing Reference')
    fan.setMaximumFlowRate(1.0)
    missing_coefficient = lambda do |target, **_kwargs|
      target.resetFanPowerCoefficient1
      true
    end
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    result = OpenstudioStandards::HVAC.stub(:fan_variable_volume_set_control_type, missing_coefficient) do
      runner.run_check(:check_hvac_part_load_efficiency, 'HVAC', '90.1-2019')
    end
    assert_equal(:findings, result.status, result.execution_error)
    flag = result.flags.find { |item| item.object_name == 'Fan With Missing Reference' }
    assert_equal(:info, flag.severity)
    assert_includes(flag.message, 'reference coefficients')
    assert_includes(flag.fix, 'reference')
  end

  def test_fan_and_pump_power_describe_typical_references
    air_loop = OpenStudio::Model::AirLoopHVAC.new(@model)
    fan = OpenStudio::Model::FanConstantVolume.new(@model)
    fan.addToNode(air_loop.supplyInletNode)
    plant_loop = OpenStudio::Model::PlantLoop.new(@model)
    plant_loop.sizingPlant.setLoopType('Heating')
    pump = OpenStudio::Model::PumpConstantSpeed.new(@model)
    pump.setRatedFlowRate(0.01)
    pump.setRatedPowerConsumption(100.0)
    pump.addToNode(plant_loop.supplyInletNode)
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    OpenstudioStandards::HVAC.stub(:fan_rated_w_per_cfm, 3.0) do
      flag = runner.run_check(:check_air_loop_fan_power, 'HVAC', '90.1-2013').flags.first
      assert_includes(flag.message, 'typical')
    end
    OpenstudioStandards::HVAC.stub(:pump_get_rated_w_per_gpm, 1.0) do
      flag = runner.run_check(:check_pump_power, 'HVAC', '90.1-2013').flags.first
      assert_includes(flag.message, 'typical')
    end
  end

  def test_efficiency_comparison_mode_controls_tolerance_and_severity
    { 'Low COP' => 1.0, 'High COP' => 5.0, 'Missing reference' => 3.0,
      'Inside low' => 2.9973, 'Outside low' => 2.9967,
      'Inside high' => 3.0027, 'Outside high' => 3.0033 }.each do |name, cop|
      coil = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(@model)
      coil.setName(name)
      coil.setRatedTotalCoolingCapacity(10_000.0)
      coil.setRatedCOP(cop)
    end
    two_speed = OpenStudio::Model::CoilCoolingDXTwoSpeed.new(@model)
    two_speed.setName('Two Speed')
    two_speed.setRatedHighSpeedTotalCoolingCapacity(10_000.0)
    two_speed.setRatedHighSpeedCOP(5.0)
    two_speed.setRatedLowSpeedCOP(1.0)
    standard = Object.new
    def standard.coil_cooling_dx_single_speed_standard_minimum_cop(coil)
      coil.name.to_s == 'Missing reference' ? nil : 3.0
    end
    def standard.coil_cooling_dx_two_speed_standard_minimum_cop(_coil)
      3.0
    end
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    runner = runner_class.new(model: @model)
    strict = runner_class.new(model: @model, comparison_mode: :strict)
    qa = runner_class.checklist_specs(:qa, target_standard: '90.1-2013').find { |spec| spec[:method] == :check_hvac_efficiency }
    alignment = runner_class.checklist_specs(:ashrae_90_1, target_standard: '90.1-2013').find { |spec| spec[:method] == :check_hvac_efficiency }
    refute(qa.fetch(:kwargs, {})[:standard_comparison])
    assert(alignment[:kwargs][:standard_comparison])
    Standard.stub(:build, standard) do
      [qa, alignment].each_with_index do |spec, index|
        result = runner.run_checks([spec]).first
        assert_equal(:findings, result.status, result.execution_error)
        assert_equal(5, result.flags.size)
        comparisons = result.flags.reject { |flag| flag.expected_value.nil? }
        assert_equal(4, comparisons.size)
        assert(comparisons.all? { |flag| flag.severity == :warning })
        assert(comparisons.all? { |flag| flag.message.include?(index.zero? ? 'typical value' : 'expected value') })
        assert_equal(:warning, result.flags.find { |flag| flag.object_name == 'Missing reference' }.severity)
        assert_includes(result.reference_basis, index.zero? ? 'reasonableness screen' : 'Standard screening')
      end
      direct = runner.run_check(:check_hvac_efficiency, 'HVAC', '90.1-2013')
      assert(direct.flags.all? { |flag| flag.severity == :warning })
      strict_result = strict.run_checks([alignment]).first
      assert_equal(:findings, strict_result.status, strict_result.execution_error)
      comparisons = strict_result.flags.select { |flag| flag.expected_value }
      assert_equal(['High COP', 'Low COP', 'Outside high', 'Outside low', 'Two Speed', 'Two Speed'], comparisons.map(&:object_name).sort)
      assert(comparisons.all? { |flag| flag.severity == :error })
      assert(comparisons.all? { |flag| flag.message.include?('expected value') })
      assert_includes(comparisons.find { |flag| flag.object_name == 'Outside low' }.message, '2.9967')
      assert_equal(:warning, strict_result.flags.find { |flag| flag.object_name == 'Missing reference' }.severity)
      assert_includes(strict_result.reference_basis, 'strict matching, 0.1% tolerance')
    end
    sections = OpenstudioStandards::QAQC.create_sections_from_check_results(runner.check_results)
    summary = sections.find { |section| section[:title] == 'Pre-Simulation Checks' }[:tables].first
    assert_equal(['khaki', 'khaki', 'khaki'], summary[:data_color].map { |colors| colors[3] })
    exported = JSON.parse(runner.export_json)['checks']
    assert_equal('warning', exported[0]['flags'].find { |flag| flag['object_name'] == 'Low COP' }['severity'])
    assert_equal('warning', exported[1]['flags'].find { |flag| flag['object_name'] == 'Low COP' }['severity'])
    assert_equal('error', JSON.parse(strict.export_json)['checks'][0]['flags'].find { |flag| flag['object_name'] == 'Outside low' }['severity'])
    invalid = runner.run_check(:check_hvac_efficiency, 'HVAC', 'NECB2011', standard_comparison: true)
    assert_equal(:execution_error, invalid.status)
    assert_includes(invalid.execution_error, 'requires a registered ASHRAE 90.1')
    assert_equal(:error, invalid.flags.last.severity)
  end

  def test_part_load_check_reaches_qaqc_helpers
    boiler = OpenStudio::Model::BoilerHotWater.new(@model)
    optional = Struct.new(:get) do
      def empty?
        false
      end
      def is_initialized
        true
      end
    end
    sql = Object.new
    sql.define_singleton_method(:connectionOpen) { true }
    sql.define_singleton_method(:availableEnvPeriods) { ['Annual'] }
    sql.define_singleton_method(:environmentType) { |_| optional.new(OpenStudio::EnvironmentType.new('WeatherRunPeriod')) }
    sql.define_singleton_method(:timeSeries) { |*_| optional.new(Struct.new(:values).new([0.0, 0.0, 0.0])) }
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model, sql: sql)
    result = runner.run_check(:check_hvac_equipment_part_load_ratios, 'HVAC')
    assert_equal(:findings, result.status, result.execution_error)
    flag = result.flags.find { |item| item.object_name == boiler.name.to_s }
    refute_nil(flag)
    assert_includes(flag.message, 'equipment never runs')
    series = Struct.new(:samples) { alias_method :values, :samples }
    sql.define_singleton_method(:timeSeries) { |*_| optional.new(series.new([0.0, 0.2])) }
    result = runner.run_check(:check_hvac_equipment_part_load_ratios, 'HVAC')
    flag = result.flags.find { |item| item.object_name == boiler.name.to_s }
    assert_equal(:error, flag.severity)
    assert_includes(flag.message, 'including hours off')
    assert_includes(flag.message, 'may indicate')
  end

  def test_schedule_coordination_checks_generic_rulesets_and_constant_loads
    occupancy = OpenstudioStandards::Schedules.create_simple_schedule(@model,
                                                                     'name' => 'Occupancy',
                                                                     'default_time_value_pairs' => { 8.0 => 0.0, 18.0 => 1.0, 24.0 => 0.0 })
    people = @model.getPeoples.first
    people.setNumberofPeopleSchedule(occupancy)
    space = people.space.get
    lights = OpenStudio::Model::Lights.new(OpenStudio::Model::LightsDefinition.new(@model))
    lights.setSpace(space)
    lights.setSchedule(@model.alwaysOnDiscreteSchedule)
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    result = runner.run_check(:check_schedule_coordination, 'Schedules', '90.1-2013')
    assert_equal(:findings, result.status, result.execution_error)
    assert_equal(2, result.flags.size)
    assert(result.flags.any? { |flag| flag.message.start_with?('The start time') })
    assert(result.flags.any? { |flag| flag.message.start_with?('The end time') })
    assert_equal(2, result.flags.map(&:report_group).uniq.size)
    assert(result.flags.all? { |flag| flag.report_group.include?('occupancy') })
  end

  def test_internal_load_schedule_describes_typical_building_reference
    type = OpenStudio::Model::SpaceType.new(@model)
    lights = OpenStudio::Model::Lights.new(OpenStudio::Model::LightsDefinition.new(@model))
    lights.setSpaceType(type)
    schedule = OpenStudio::Model::ScheduleConstant.new(@model)
    lights.setSchedule(schedule)
    [0.0, 1.0].each do |value|
      schedule.setValue(value)
      flag = OpenstudioStandards::QAQC.space_load_instance_schedule_check(lights, 1000.0, std: Object.new)
      assert_includes(flag.message, 'typical building')
      refute_includes(flag.message, 'DOE Prototype')
      assert_equal('check_internal_loads_schedules', flag.check_method)
      refute_empty(flag.fix)
    end
    description = OpenstudioStandards::QAQC.check_internal_loads('Loads', '90.1-2013', name_only: true).last
    assert_includes(description, 'typical buildings')
  end

  def test_checklists_respect_model_sql_connection
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    spec = runner_class.checklist_specs(:qc_basic, target_standard: '90.1-2013').find do |item|
      item[:method] == :check_air_loop_temperatures
    end
    sql = Struct.new(:connectionOpen, :path).new(true, 'simulation.sql')
    optional_sql = Struct.new(:get) do
      def empty?
        false
      end
    end
    runner = runner_class.new(model: @model, sql: sql)
    runner.run_checks([spec])
    assert(runner.check_results.last.status == :skipped)
    assert_includes(runner.all_flags.last.message, 'connected to the model')

    other_sql = Struct.new(:connectionOpen, :path).new(true, 'different.sql')
    @model.stub(:sqlFile, optional_sql.new(other_sql)) do
      runner.run_checks([spec])
      assert(runner.check_results.last.status == :skipped)
      assert_includes(runner.all_flags.last.message, 'different simulation sql files')
    end

    @model.stub(:sqlFile, optional_sql.new(sql)) do
      inferred = runner_class.new(model: @model)
      check = OpenstudioStandards::QAQC::CheckResult.new(check_method: 'check_air_loop_temperatures')
      OpenstudioStandards::QAQC.stub(:check_air_loop_temperatures, check) do
        inferred.run_checks([spec])
      end
      assert_same(sql, inferred.sql)
      refute(inferred.check_results.last.status == :skipped)
    end
  end

  def test_ashrae_alignment_is_limited_and_validates_standard
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    specs = runner_class.checklist_specs(:ashrae_90_1, target_standard: '90.1-2013')
    assert_equal([:check_envelope_conductance, :check_interior_lighting, :check_hvac_efficiency], specs.map { |spec| spec[:method] })
    assert_equal(specs.map { |spec| spec[:method] }.sort, runner_class::NUMERIC_STANDARD_COMPARISONS.sort)
    assert(specs.all? { |spec| spec[:purposes].include?(:standards_alignment) })
    assert_raises(ArgumentError) { runner_class.checklist_specs(:ashrae_90_1, target_standard: 'NECB2011') }
    assert_raises(ArgumentError) { runner_class.checklist_specs(:qa, target_standard: 'not-a-standard') }
    assert_raises(ArgumentError) { runner_class.checklist_specs(:not_a_checklist, target_standard: '90.1-2013') }
  end

  def test_export_json_and_csv_include_structured_fields
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2013')

    json_text = runner.export_json
    parsed = JSON.parse(json_text)
    assert_equal(1, parsed['metadata']['total_flags'])
    assert_equal('ThermalZone', parsed['checks'].first['flags'].first['object_type'])
    fields = ['severity', 'message', 'object_type', 'object_name', 'check_method', 'standard', 'actual_value', 'expected_value', 'fix']
    assert_equal(fields, parsed['checks'].first['flags'].first.keys)

    csv_text = runner.export_csv
    lines = csv_text.lines
    assert_includes(lines[0], 'check_name,category,reference_basis,status,description,skip_reason,execution_error,elapsed_seconds,severity')
    assert_includes(lines[1], 'ThermalZone')
    assert_equal(['check_name', 'category', 'reference_basis', 'status', 'description', 'skip_reason', 'execution_error', 'elapsed_seconds'] + fields,
                 CSV.parse(csv_text, headers: true).headers)
  end

  def test_export_json_and_csv_write_to_file_when_path_given
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2013')

    json_path = File.join(Dir.tmpdir, "qaqc_runner_test_#{Process.pid}.json")
    csv_path = File.join(Dir.tmpdir, "qaqc_runner_test_#{Process.pid}.csv")
    begin
      runner.export_json(json_path: json_path)
      runner.export_csv(csv_path: csv_path)
      assert(File.exist?(json_path))
      assert(File.exist?(csv_path))
    ensure
      File.delete(json_path) if File.exist?(json_path)
      File.delete(csv_path) if File.exist?(csv_path)
    end
  end
end

class TestQAQCStructuredResults < Minitest::Test
  QAQC = OpenstudioStandards::QAQC

  def check(name, flags = [])
    QAQC::CheckResult.new(check_method: 'check_example', name: name, category: 'General',
                          description: 'Check description', flags: flags)
  end

  def flag(severity, message = 'Finding')
    QAQC::QAQCFlag.new(severity: severity, message: message, object_type: 'Space', object_name: 'Room')
  end

  def test_simulation_extraction_requires_connected_sql_and_required_data
    assert_raises(ArgumentError) { QAQC.extract_simulation_results }
    assert_raises(ArgumentError) { QAQC.extract_simulation_results(sql: Struct.new(:connectionOpen).new(false)) }
    sql = Minitest::Mock.new
    sql.expect(:nil?, false)
    sql.expect(:connectionOpen, true)
    sql.expect(:execAndReturnFirstDouble, OpenStudio::OptionalDouble.new, [String])
    assert_raises(RuntimeError) { QAQC.extract_simulation_results(sql: sql) }
    sql.verify
  end

  def test_repeated_check_in_different_categories_keeps_findings_separate
    runner = QAQC::QAQCRunner.new(model: OpenStudio::Model::Model.new)
    ['First', 'Second'].each do |category|
      result = QAQC::CheckResult.new(check_method: 'example', category: category, flags: [flag(:warning, category)])
      QAQC.stub(:check_site_location_matches_weather_file, result) do
        runner.run_check(:check_site_location_matches_weather_file, category)
      end
    end
    assert_equal(['First'], runner.flags_by_category('First').map(&:message))
    assert_equal(['Second'], runner.flags_by_category('Second').map(&:message))
  end

  def test_check_status_distinguishes_findings_skips_and_execution_errors
    result = check('Example')
    assert_equal(:passed, result.status)
    result.flags << flag(:error)
    assert_equal(:findings, result.status)
    result.fail!(ArgumentError.new('Invalid input'))
    assert_equal(:execution_error, result.status)
    assert_equal(2, result.flags.size)
    assert_equal('ArgumentError: Invalid input', result.execution_error)
    skipped = QAQC::CheckResult.new(check_method: 'check_example', skip_reason: 'Missing SQL')
    assert_equal(:skipped, skipped.status)
  end

  def test_check_results_summary_counts_each_check_once_and_colors_rows
    error = check('Error', [flag(:warning), flag(:error), flag(:error)])
    failed = check('Failed', [flag(:warning)]).fail!(RuntimeError.new('Broken'))
    warning = check('Warning', [flag(:warning), flag(:info), flag(:warning)])
    info = check('Info', [flag(:info), flag(:info)])
    skipped = QAQC::CheckResult.new(check_method: 'check_skip', skip_reason: 'Missing data', flags: [flag(:info)])
    diagnostic = QAQC::CheckResult.new(check_method: 'check_energyplus_diagnostics', flags: [flag(:info)])
    results = [error, failed, warning, info, skipped, check('Pass'), diagnostic]
    sections = QAQC.create_sections_from_check_results(results, model: OpenStudio::Model::Model.new)
    assert_equal('Check Results Summary', sections[0][:title])
    assert_equal('Model and Site Information', sections[1][:title])
    table = sections.first[:tables].first
    assert_equal([['Errors', 2], ['Warnings', 1], ['Info', 2], ['Skipped', 1], ['Green Flags (passed)', 1]], table[:data])
    assert_equal(%w[indianred khaki lightblue lightgray lightgreen], table[:data_color].map(&:first))
    empty = QAQC.create_sections_from_check_results([]).first[:tables].first[:data]
    assert_equal([0, 0, 0, 0, 0], empty.map(&:last))

    Dir.mktmpdir('qaqc-result-summary-') do |dir|
      html_path = File.join(dir, 'report.html')
      md_path = File.join(dir, 'report.md')
      QAQC.create_qaqc_html('', sections, 'QAQC', output_path: html_path)
      QAQC.create_qaqc_markdown(sections, 'QAQC', output_path: md_path)
      html = File.read(html_path)
      assert_includes(html, 'href="#check-results-summary"')
      table[:data].each_with_index do |(label, count), index|
        color = table[:data_color][index].first
        assert_match(/<td style="background-color: #{color}">#{Regexp.escape(label)}<\/td>\s*<td style="background-color: #{color}">#{count}<\/td>/, html)
      end
      markdown = File.read(md_path)
      assert_includes(markdown, '[Check Results Summary](#check-results-summary)')
      assert_includes(markdown, '| Errors | 2 |')
      assert_includes(markdown, '| Green Flags (passed) | 1 |')
    end
  end

  def test_direct_check_retains_structured_flags_and_exception_status
    model = OpenStudio::Model::Model.new
    QAQC::QAQCRunner.new(model: model)
    result = QAQC.check_site_location_matches_weather_file('Site', name_only: false)
    assert_kind_of(QAQC::CheckResult, result)
    assert_equal('check_site_location_matches_weather_file', result.check_method)
    assert(result.flags.all? { |item| item.is_a?(QAQC::QAQCFlag) })
    QAQC.stub(:check_site_location_matches_weather_file, ->(*) { raise 'Broken check' }) do
      runner = QAQC::QAQCRunner.new(model: model)
      failed = runner.run_check(:check_site_location_matches_weather_file, 'Site')
      assert_equal(:execution_error, failed.status)
      assert_includes(failed.execution_error, 'Broken check')
    end
  end

  def test_exports_preserve_all_check_statuses_and_full_flag_metadata
    passed = check('Pass')
    finding = check('Review', [flag(:warning)])
    skipped = QAQC::CheckResult.new(name: 'Skip', check_method: 'check_skip', skip_reason: 'Missing SQL')
    failed = check('Failure').fail!(RuntimeError.new('Broken'))
    results = [passed, finding, skipped, failed]
    parsed = JSON.parse(QAQC.create_json_from_check_results(results))
    assert_equal(['passed', 'findings', 'skipped', 'execution_error'], parsed['checks'].map { |item| item['status'] })
    assert_equal('Room', parsed['checks'][1]['flags'].first['object_name'])
    assert_equal(2, parsed['metadata']['total_flags'])
    rows = CSV.parse(QAQC.create_csv_from_check_results(results), headers: true)
    assert_equal(4, rows.size)
    assert_nil(rows.first['severity'])
    assert_equal('Missing SQL', rows[2]['skip_reason'])
    assert_equal('Room', rows[1]['object_name'])
    assert_equal('check_example', rows[1]['check_method'])
    assert_equal('RuntimeError: Broken', rows[3]['execution_error'])
    refute(JSON.parse(QAQC.create_json_from_check_results(results, include_metadata: false)).key?('metadata'))
  end

  def test_default_html_template_escapes_content_and_writes_requested_path
    sections = QAQC.create_sections_from_check_results([check('Check <zone>', [flag(:warning, '<script>bad</script>')])])
    Dir.mktmpdir('qaqc-html-') do |dir|
      path = File.join(dir, 'review.html')
      html_path = QAQC.create_qaqc_html(
        '',
        sections,
        'QAQC <review>',
        output_path: path,
        reference_standard: '90.1-2019'
      )
      assert_equal(path, html_path)
      html = File.read(path)
      assert_includes(html, '<title>QAQC &lt;review&gt; - Reference Standard: 90.1-2019</title>')
      assert_includes(html, '<p class="reference-standard">Reference standard: 90.1-2019</p>')
      assert_includes(html, 'Check &lt;zone&gt;')
      assert_includes(html, '&lt;script&gt;')
      refute_includes(html, '<script>')
      assert_includes(html, 'Room')
      assert_includes(html, 'background-color: khaki')
    end
  end

  def test_html_grouped_fixes_are_shown_only_at_group_level
    flags = []
    [['Room 1', 'Repeated issue', 'Fix <A>', 'Repeated issue'],
     ['Room 2', 'Repeated issue', 'Fix <A>', 'Repeated issue'],
     ['Room 3', 'First differing issue', 'Fix B', nil],
     ['Room 4', 'Second differing issue', 'Fix B', nil],
     ['Room 5', 'Other issue', 'Fix C', nil],
     ['Room 6', 'Other issue', nil, nil]].each do |name, message, fix, group|
      flags << QAQC::QAQCFlag.new(severity: :warning, message: message, object_type: 'Space', object_name: name,
                                  fix: fix, report_group: group)
    end
    sections = QAQC.create_sections_from_check_results([check('Grouping', flags)])
    Dir.mktmpdir('qaqc-grouped-fixes-') do |dir|
      html_path = File.join(dir, 'report.html')
      md_path = File.join(dir, 'report.md')
      QAQC.create_qaqc_html('', sections, 'QAQC', output_path: html_path)
      QAQC.create_qaqc_markdown(sections, 'QAQC', output_path: md_path)
      document = Nokogiri::HTML(File.read(html_path))
      table = document.css('table').find { |item| item.at_css('caption')&.text&.include?('Flags Triggered for Grouping') }
      details = table.css('table.finding-instances')
      assert_equal(2, details.size)
      details.each do |detail|
        assert_equal(['Object type', 'Object name', 'Issue / diagnosis'], detail.css('th').map(&:text))
        refute_match(/Fix [<ABC]/, detail.text)
      end
      rows = table.xpath('./tbody/tr')
      assert_equal(['Fix <A>', 'Fix B', 'Fix C', ''], rows.map { |row| row.xpath('./td').last.text.strip })
      assert_equal(2, File.read(md_path).scan('Fix &lt;A&gt;').size)
      assert_equal(flags.map(&:fix), JSON.parse(QAQC.create_json_from_check_results([check('Grouping', flags)]))['checks'].first['flags'].map { |flag| flag['fix'] })
    end
  end

  def test_default_html_template_shows_when_reference_standard_is_not_specified
    Dir.mktmpdir('qaqc-html-') do |dir|
      path = File.join(dir, 'review.html')
      QAQC.create_qaqc_html('', [], 'QAQC', output_path: path)
      html = File.read(path)
      assert_includes(html, 'Reference Standard: Not specified')
      assert_includes(html, '<p class="reference-standard">Reference standard: Not specified</p>')
    end
  end

  def test_fix_uses_check_default_only_when_blank_and_can_be_suppressed
    default = QAQC::QAQCFlag::DEFAULT_FIXES.fetch('check_run_configuration')
    [
      [{ fix: 'Specific fix' }, 'Specific fix'],
      [{ fix: " \t" }, default],
      [{ fix: nil }, default],
      [{ fix: '' }, default],
      [{ fix: 'Specific fix', suppress_fix: true }, nil]
    ].each do |arguments, expected|
      flag = QAQC::QAQCFlag.new(severity: :warning, message: 'Failure', check_method: 'check_run_configuration', **arguments)
      if expected.nil?
        assert_nil(flag.fix)
        assert_nil(flag.to_h[:fix])
      else
        assert_equal(expected, flag.fix)
        assert_equal(expected, flag.to_h[:fix])
      end
    end
  end

  def test_check_method_fix_is_exported
    flag = QAQC::QAQCFlag.new(
      severity: :warning,
      message: 'Weather file mismatch',
      check_method: 'check_site_location_matches_weather_file'
    )
    result = QAQC::CheckResult.new(
      check_method: 'check_site_location_matches_weather_file',
      name: 'Site Location',
      category: 'Site',
      flags: [flag]
    )
    sections = QAQC.create_sections_from_check_results([result])
    assert_includes(flag.fix, 'model_set_building_location')

    Dir.mktmpdir('qaqc-fix-') do |dir|
      html = File.join(dir, 'review.html')
      QAQC.create_qaqc_html('', sections, 'QAQC', output_path: html)
      assert_includes(File.read(html), 'model_set_building_location')

      md = File.join(dir, 'review.md')
      QAQC.create_qaqc_markdown(sections, 'QAQC', output_path: md)
      assert_includes(File.read(md), 'weather module')
    end
  end

  def test_execution_failure_uses_contextual_fix_in_all_formats
    runner = QAQC::QAQCRunner.new(model: OpenStudio::Model::Model.new)
    result = runner.run_check(:check_surface_matching, 'Geometry', tolerance: -1)
    assert_equal(:execution_error, result.status)
    fix = result.flags.first.fix
    assert_includes(fix, 'exception')
    refute_includes(fix, 'Visualize the model')
    assert_equal(fix, result.flags.first.to_h[:fix])
    assert_includes(result.flags.first.to_s, fix)
    assert_equal(fix, JSON.parse(runner.export_json)['checks'].first['flags'].first['fix'])
    assert_equal(fix, CSV.parse(runner.export_csv, headers: true).first['fix'])
    Dir.mktmpdir('qaqc-exception-fix-') do |dir|
      paths = runner.create_report(output_format: :both, output_path: File.join(dir, 'report'))
      assert_includes(File.read(paths[:html]), fix)
      assert_includes(File.read(paths[:markdown]), 'Review the exception')
      assert_includes(File.read(paths[:markdown]), 'error\_backtrace: true')
    end
  end

  def test_missing_reference_construction_is_reported_as_unassessed
    model = OpenStudio::Model::Model.new
    points = OpenStudio::Point3dVector.new
    [[0, 0], [0, 10], [10, 10], [10, 0]].each { |x, y| points << OpenStudio::Point3d.new(x, y, 0) }
    space = OpenStudio::Model::Space.fromFloorPrint(points, 3, model).get
    space_type = OpenStudio::Model::SpaceType.new(model)
    space.setSpaceType(space_type)
    material = OpenStudio::Model::StandardOpaqueMaterial.new(model)
    construction = OpenStudio::Model::Construction.new(model)
    construction.insertLayer(0, material)
    space.surfaces.each { |surface| surface.setConstruction(construction) }
    reference = Object.new
    def reference.model_get_building_properties(*)
      { 'climate_zone' => '3A' }
    end

    def reference.model_find_climate_zone_set(*)
      'ClimateZone 3'
    end

    def reference.space_type_get_construction_properties(*)
      nil
    end
    runner = QAQC::QAQCRunner.new(model: model)
    result = Standard.stub(:build, reference) { runner.run_check(:check_envelope_conductance, 'Envelope', '90.1-2019') }
    flag = result.flags.find { |item| item.message.include?('reference was found') }
    refute_nil(flag)
    assert_equal(:info, flag.severity)
    assert_includes(flag.fix, 'applicable reference record')
    assert_equal(flag.fix, flag.to_h[:fix])
    Dir.mktmpdir('qaqc-construction-fix-') do |dir|
      runner.create_report(output_format: :both, output_path: File.join(dir, 'report')).each_value do |path|
        assert_includes(File.read(path), 'comparison was not assessed')
      end
    end
  end

  def test_custom_html_template_and_default_output_path_remain_supported
    Dir.mktmpdir('qaqc-html-') do |dir|
      template = File.join(dir, 'custom.erb')
      File.write(template, '<h1><%= ERB::Util.html_escape(@name) %></h1><p><%= @sections.size %></p>')
      Dir.chdir(dir) do
        path = QAQC.create_qaqc_html(template, [], 'Custom')
        assert_equal('./report.html', path)
        assert_equal('<h1>Custom</h1><p>0</p>', File.read(path))
      end
    end
  end
end
