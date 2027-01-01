require_relative '../../helpers/minitest_helper'

class TestQAQCControls < Minitest::Test
  QAQC = OpenstudioStandards::QAQC
  METHODS = [:check_thermostat_setpoint_coordination, :check_thermostat_setbacks, :check_zone_sizing_factors,
             :check_design_day_load_schedules, :check_equipment_curve_normalization, :check_vav_terminal_airflow, :check_combustion_elevation].freeze

  def setup
    @model = OpenStudio::Model::Model.new
    @runner = QAQC::QAQCRunner.new(model: @model)
  end

  def constant(value)
    schedule = OpenStudio::Model::ScheduleConstant.new(@model)
    schedule.setValue(value)
    schedule
  end

  def ruleset(pairs)
    schedule = OpenStudio::Model::ScheduleRuleset.new(@model)
    schedule.defaultDaySchedule.clearValues
    pairs.each { |hour, value| schedule.defaultDaySchedule.addValue(OpenStudio::Time.new(0, 0, (hour * 60).round, 0), value) }
    schedule
  end

  def zone(heating, cooling)
    zone = OpenStudio::Model::ThermalZone.new(@model)
    thermostat = OpenStudio::Model::ThermostatSetpointDualSetpoint.new(@model)
    thermostat.setHeatingSetpointTemperatureSchedule(heating)
    thermostat.setCoolingSetpointTemperatureSchedule(cooling)
    zone.setThermostatSetpointDualSetpoint(thermostat)
    zone
  end

  def people(zone, schedule)
    space = OpenStudio::Model::Space.new(@model)
    space.setThermalZone(zone) unless zone.nil?
    load = OpenStudio::Model::People.new(OpenStudio::Model::PeopleDefinition.new(@model))
    load.setSpace(space)
    load.setNumberofPeopleSchedule(schedule)
    load
  end

  def check(method, options = {})
    result = @runner.run_check(method, 'Controls', **options)
    refute_equal(:execution_error, result.status, result.execution_error)
    result
  end

  def test_all_new_checks_are_in_qa_and_metadata_does_not_change_the_model
    specs = QAQC::QAQCRunner.checklist_specs(:qa, target_standard: '90.1-2013')
    assert_empty(METHODS - specs.map { |spec| spec[:method] })
    count = @model.objects.size
    METHODS.each { |method| assert_equal(3, QAQC.public_send(method, 'Controls', name_only: true).size) }
    assert_equal(count, @model.objects.size)
  end

  def test_setpoint_coordination_uses_coincident_profiles_not_unrelated_extrema
    heating = ruleset(12.0 => 20.0, 24.0 => 25.0)
    cooling = ruleset(12.0 => 22.0, 24.0 => 27.0)
    zone(heating, cooling)
    assert_empty(check(:check_thermostat_setpoint_coordination).flags)
  end

  def test_subhourly_crossed_setpoints_and_configurable_deadband
    heating = ruleset(8.0 => 20.0, 8.25 => 26.0, 24.0 => 20.0)
    controlled = zone(heating, constant(24.0))
    result = check(:check_thermostat_setpoint_coordination)
    assert_equal(1, result.flags.size)
    assert_equal(:error, result.flags.first.severity)
    assert_equal(controlled.name.to_s, result.flags.first.object_name)
    assert_in_delta(-2.0, result.flags.first.actual_value, 0.001)
    controlled.thermostatSetpointDualSetpoint.get.setHeatingSetpointTemperatureSchedule(constant(23.0))
    result = check(:check_thermostat_setpoint_coordination)
    assert_equal(:warning, result.flags.first.severity)
    assert_equal(2.0, result.flags.first.expected_value)
    assert_empty(check(:check_thermostat_setpoint_coordination, minimum_deadband: 0.0).flags)
  end

  def test_unsupported_thermostat_schedule_reports_coverage_instead_of_passing_silently
    zone(OpenStudio::Model::ScheduleCompact.new(@model), constant(24.0))
    result = check(:check_thermostat_setpoint_coordination)
    assert_equal(:info, result.flags.first.severity)
    assert_includes(result.flags.first.message, 'not assessed')
  end

  def test_setbacks_use_occupancy_and_allow_continuous_operation
    heating = ruleset(8.0 => 16.0, 18.0 => 21.0, 24.0 => 16.0)
    cooling = ruleset(8.0 => 29.0, 18.0 => 24.0, 24.0 => 29.0)
    controlled = zone(heating, cooling)
    occupancy = ruleset(8.0 => 0.0, 18.0 => 1.0, 24.0 => 0.0)
    load = people(controlled, occupancy)
    assert_empty(check(:check_thermostat_setbacks).flags)
    thermostat = controlled.thermostatSetpointDualSetpoint.get
    thermostat.setHeatingSetpointTemperatureSchedule(constant(21.0))
    thermostat.setCoolingSetpointTemperatureSchedule(constant(24.0))
    assert_equal(2, check(:check_thermostat_setbacks).flags.size)
    load.setNumberofPeopleSchedule(constant(1.0))
    result = check(:check_thermostat_setbacks)
    assert(result.flags.all? { |flag| flag.severity == :info })
    assert_includes(result.flags.first.message, 'not assessed')
  end

  def test_missing_occupancy_and_setpoint_schedule_are_reported
    controlled = zone(constant(21.0), constant(24.0))
    assert_includes(check(:check_thermostat_setbacks).flags.first.message, 'Occupancy schedules are missing')
    controlled.thermostatSetpointDualSetpoint.get.resetHeatingSetpointTemperatureSchedule
    assert_includes(check(:check_thermostat_setpoint_coordination).flags.first.message, 'schedule is missing')
  end

  def test_zone_sizing_overrides_replace_global_factors_and_ranges_are_inclusive
    controlled = zone(constant(21.0), constant(24.0))
    global = @model.getSizingParameters
    global.setHeatingSizingFactor(1.4)
    global.setCoolingSizingFactor(1.5)
    controlled.sizingZone.setZoneHeatingSizingFactor(1.4)
    assert_empty(check(:check_zone_sizing_factors).flags)
    controlled.sizingZone.setZoneHeatingSizingFactor(0.0)
    assert_empty(check(:check_zone_sizing_factors).flags)
    global.setCoolingSizingFactor(1.501)
    result = check(:check_zone_sizing_factors)
    assert_equal(1, result.flags.size)
    assert_in_delta(1.501, result.flags.first.actual_value, 0.0001)
    assert_includes(result.flags.first.message, 'global value')
    controlled.sizingZone.setZoneCoolingSizingFactor(1.1)
    assert_empty(check(:check_zone_sizing_factors).flags)
  end

  def test_design_day_load_profiles_and_nonmutation
    schedule = ruleset(24.0 => 0.5)
    summer = OpenStudio::Model::ScheduleDay.new(@model)
    summer.addValue(OpenStudio::Time.new(0, 24, 0, 0), 1.0)
    winter = OpenStudio::Model::ScheduleDay.new(@model)
    winter.addValue(OpenStudio::Time.new(0, 24, 0, 0), 0.0)
    schedule.setSummerDesignDaySchedule(summer)
    schedule.setWinterDesignDaySchedule(winter)
    people(nil, schedule)
    count = @model.objects.size
    assert_empty(check(:check_design_day_load_schedules).flags)
    assert_equal(count, @model.objects.size)
    schedule.winterDesignDaySchedule.addValue(OpenStudio::Time.new(0, 24, 0, 0), 0.5)
    result = check(:check_design_day_load_schedules)
    assert_equal(1, result.flags.size)
    assert_includes(result.flags.first.message, 'Winter')
  end

  def test_design_day_defaults_and_constants_do_not_silently_bypass_checks
    people(nil, ruleset(24.0 => 0.5))
    assert_equal(2, check(:check_design_day_load_schedules).flags.size)
    @model.getPeoples.first.setNumberofPeopleSchedule(constant(1.0))
    assert_equal(1, check(:check_design_day_load_schedules).flags.size)
    assert_empty(check(:check_design_day_load_schedules, winter_value: 1.0).flags)
  end

  def normalized_cooling_coil
    coil = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(@model)
    temperature = OpenStudio::Model::CurveBiquadratic.new(@model)
    temperature.setCoefficient1Constant(1.0)
    temperature.setMinimumValueofx(10.0)
    temperature.setMaximumValueofx(30.0)
    temperature.setMinimumValueofy(0.0)
    temperature.setMaximumValueofy(50.0)
    fraction = OpenStudio::Model::CurveQuadratic.new(@model)
    fraction.setCoefficient1Constant(1.0)
    fraction.setCoefficient2x(0.0)
    fraction.setCoefficient3xPOW2(0.0)
    fraction.setMinimumValueofx(0.0)
    fraction.setMaximumValueofx(1.0)
    coil.setTotalCoolingCapacityFunctionOfTemperatureCurve(temperature)
    coil.setEnergyInputRatioFunctionOfTemperatureCurve(temperature)
    coil.setTotalCoolingCapacityFunctionOfFlowFractionCurve(fraction)
    coil.setEnergyInputRatioFunctionOfFlowFractionCurve(fraction)
    coil.setPartLoadFractionCorrelationCurve(fraction)
    [coil, temperature, fraction]
  end

  def test_curve_normalization_boundaries_and_temperature_domains
    _coil, temperature, fraction = normalized_cooling_coil
    assert_empty(check(:check_equipment_curve_normalization).flags)
    fraction.setCoefficient1Constant(1.05)
    assert_empty(check(:check_equipment_curve_normalization).flags)
    fraction.setCoefficient1Constant(1.051)
    result = check(:check_equipment_curve_normalization)
    assert_equal(1, result.flags.size)
    assert_equal(fraction.name.to_s, result.flags.first.object_name)
    fraction.setCoefficient1Constant(1.0)
    temperature.setMinimumValueofx(0.0)
    temperature.setMaximumValueofx(1.0)
    result = check(:check_equipment_curve_normalization, rated_points: { temperature.name.to_s => [0.5, 35.0] })
    assert_equal(1, result.flags.size)
    assert_includes(result.flags.first.message, '0-to-1')
    refute_includes(result.flags.first.message, 'fall outside')
    invalid = @runner.run_check(:check_equipment_curve_normalization, 'Controls', rated_points: { 'unknown curve' => [1.0] })
    assert_equal(:execution_error, invalid.status)
    assert_includes(invalid.execution_error, 'Unknown rated-point curve keys')
    invalid = @runner.run_check(:check_equipment_curve_normalization, 'Controls', rated_points: { temperature.name.to_s => [35.0] })
    assert_equal(:execution_error, invalid.status)
    assert_includes(invalid.execution_error, '2 finite numbers')
  end

  def test_vav_active_input_and_coincident_turndown_schedules
    terminal = OpenStudio::Model::AirTerminalSingleDuctVAVNoReheat.new(@model, @model.alwaysOnDiscreteSchedule)
    terminal.setZoneMinimumAirFlowInputMethod('Constant')
    terminal.setConstantMinimumAirFlowFraction(0.5)
    assert_empty(check(:check_vav_terminal_airflow).flags)
    terminal.setConstantMinimumAirFlowFraction(0.6)
    assert_equal(:warning, check(:check_vav_terminal_airflow).flags.first.severity)
    terminal.setMinimumAirFlowTurndownSchedule(constant(0.5))
    assert_empty(check(:check_vav_terminal_airflow).flags)
    terminal.setZoneMinimumAirFlowInputMethod('Scheduled')
    terminal.setMinimumAirFlowFractionSchedule(ruleset(12.0 => 0.8, 24.0 => 0.2))
    terminal.setMinimumAirFlowTurndownSchedule(ruleset(12.0 => 0.2, 24.0 => 0.8))
    assert_empty(check(:check_vav_terminal_airflow).flags)
    terminal.setMinimumAirFlowFractionSchedule(constant(-0.5))
    terminal.setMinimumAirFlowTurndownSchedule(constant(-0.5))
    assert_equal(:error, check(:check_vav_terminal_airflow).flags.first.severity)
  end

  def test_chiller_curve_normalization_uses_equipment_reference_temperatures
    chiller = OpenStudio::Model::ChillerElectricEIR.new(@model)
    chiller.setReferenceLeavingChilledWaterTemperature(10.0)
    chiller.setReferenceEnteringCondenserFluidTemperature(30.0)
    temperature = OpenStudio::Model::CurveBiquadratic.new(@model)
    temperature.setCoefficient1Constant(0.0)
    temperature.setCoefficient2x(0.1)
    temperature.setMinimumValueofx(0.0)
    temperature.setMaximumValueofx(20.0)
    temperature.setMinimumValueofy(0.0)
    temperature.setMaximumValueofy(50.0)
    fraction = OpenStudio::Model::CurveQuadratic.new(@model)
    fraction.setCoefficient1Constant(1.0)
    fraction.setCoefficient2x(0.0)
    fraction.setCoefficient3xPOW2(0.0)
    fraction.setMinimumValueofx(0.0)
    fraction.setMaximumValueofx(1.0)
    chiller.setCoolingCapacityFunctionOfTemperature(temperature)
    chiller.setElectricInputToCoolingOutputRatioFunctionOfTemperature(temperature)
    chiller.setElectricInputToCoolingOutputRatioFunctionOfPLR(fraction)
    assert_empty(check(:check_equipment_curve_normalization).flags)
    chiller.setReferenceLeavingChilledWaterTemperature(9.0)
    result = check(:check_equipment_curve_normalization)
    assert_equal(1, result.flags.size)
    assert_in_delta(0.9, result.flags.first.actual_value, 0.0001)
  end

  def test_vav_fixed_flow_needs_a_known_design_maximum
    terminal = OpenStudio::Model::AirTerminalSingleDuctVAVNoReheat.new(@model, @model.alwaysOnDiscreteSchedule)
    terminal.setZoneMinimumAirFlowInputMethod('FixedFlowRate')
    terminal.setFixedMinimumAirFlowRate(0.6)
    assert_equal(:info, check(:check_vav_terminal_airflow).flags.first.severity)
    terminal.setMaximumAirFlowRate(1.0)
    assert_equal(:warning, check(:check_vav_terminal_airflow).flags.first.severity)
    terminal.setMaximumAirFlowRate(0.0)
    assert_equal(:error, check(:check_vav_terminal_airflow).flags.first.severity)
  end

  def test_combustion_elevation_is_strictly_above_threshold_and_does_not_derate
    boiler = OpenStudio::Model::BoilerHotWater.new(@model)
    boiler.setFuelType('NaturalGas')
    electric = OpenStudio::Model::BoilerHotWater.new(@model)
    electric.setFuelType('Electricity')
    boiler.setNominalCapacity(100_000.0)
    @model.getSite.setElevation(500.0)
    assert_empty(check(:check_combustion_elevation).flags)
    @model.getSite.setElevation(500.1)
    result = check(:check_combustion_elevation)
    assert_equal([boiler.name.to_s], result.flags.map(&:object_name))
    assert_in_delta(100_000.0, boiler.nominalCapacity.get, 0.001)
  end

  def test_invalid_configuration_produces_an_execution_error
    result = @runner.run_check(:check_zone_sizing_factors, 'Controls', heating_range: [2.0, 1.0])
    assert_equal(:execution_error, result.status)
    assert_includes(result.execution_error, 'ordered positive')
    result = @runner.run_check(:check_vav_terminal_airflow, 'Controls', maximum_fraction: 1.1)
    assert_equal(:execution_error, result.status)
  end
end
