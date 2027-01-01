require_relative '../../helpers/minitest_helper'

class TestQAQCHVACTopologyAndControls < Minitest::Test
  QAQC = OpenstudioStandards::QAQC
  METHODS = [:check_zone_hvac_connectivity, :check_plant_hvac_connectivity, :check_outdoor_air_control_consistency,
             :check_hvac_hard_sized_inputs, :check_equipment_curve_physical_behavior].freeze

  def setup
    @model = OpenStudio::Model::Model.new
    @runner = QAQC::QAQCRunner.new(model: @model)
  end

  def check(method)
    result = @runner.run_check(method, 'HVAC')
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

  def test_registration_metadata_and_checks_do_not_mutate_empty_model
    specs = QAQC::QAQCRunner.checklist_specs(:qa, target_standard: nil)
    assert_empty(METHODS - specs.map { |spec| spec[:method] })
    count = @model.objects.size
    METHODS.each do |method|
      assert_equal(3, QAQC.public_send(method, 'HVAC', name_only: true).size)
      check(method)
    end
    assert_equal(count, @model.objects.size)
  end

  def test_conditioned_zone_without_service_but_not_ideal_or_free_running_zone
    controlled = OpenStudio::Model::ThermalZone.new(@model)
    controlled.setThermostatSetpointDualSetpoint(OpenStudio::Model::ThermostatSetpointDualSetpoint.new(@model))
    ideal = OpenStudio::Model::ThermalZone.new(@model)
    ideal.setThermostatSetpointDualSetpoint(OpenStudio::Model::ThermostatSetpointDualSetpoint.new(@model))
    ideal.setUseIdealAirLoads(true)
    free = OpenStudio::Model::ThermalZone.new(@model)
    flags = check(:check_zone_hvac_connectivity).flags
    assert(flags.any? { |flag| flag.object_name == controlled.nameString && flag.message.include?('no identified conditioning') })
    refute(flags.any? { |flag| [ideal.nameString, free.nameString].include?(flag.object_name) })
    OpenStudio::Model::ZoneHVACBaseboardConvectiveElectric.new(@model).addToThermalZone(controlled)
    refute(check(:check_zone_hvac_connectivity).flags.any? { |flag| flag.object_name == controlled.nameString })
  end

  def test_disconnected_zone_equipment_and_air_terminal_are_reported
    equipment = OpenStudio::Model::ZoneHVACBaseboardConvectiveElectric.new(@model)
    terminal = OpenStudio::Model::AirTerminalSingleDuctVAVNoReheat.new(@model, constant(1.0))
    flags = check(:check_zone_hvac_connectivity).flags
    assert(flags.any? { |flag| flag.object_name == equipment.nameString && flag.message.include?('not connected') })
    assert(flags.any? { |flag| flag.object_name == terminal.nameString && flag.message.include?('missing an inlet') })
    zone = OpenStudio::Model::ThermalZone.new(@model)
    equipment.addToThermalZone(zone)
    OpenStudio::Model::AirLoopHVAC.new(@model).addBranchForZone(zone, terminal.to_StraightComponent)
    flags = check(:check_zone_hvac_connectivity).flags
    refute(flags.any? { |flag| [equipment.nameString, terminal.nameString].include?(flag.object_name) })
  end

  def test_conditioned_zone_served_by_ventilation_only_loop
    zone = OpenStudio::Model::ThermalZone.new(@model)
    zone.setThermostatSetpointDualSetpoint(OpenStudio::Model::ThermostatSetpointDualSetpoint.new(@model))
    terminal = OpenStudio::Model::AirTerminalSingleDuctVAVNoReheat.new(@model, constant(1.0))
    air_loop = OpenStudio::Model::AirLoopHVAC.new(@model)
    air_loop.addBranchForZone(zone, terminal.to_StraightComponent)
    assert(check(:check_zone_hvac_connectivity).flags.any? { |flag| flag.object_name == zone.nameString && flag.message.include?('no identified heating or cooling') })
    OpenStudio::Model::CoilHeatingElectric.new(@model).addToNode(air_loop.supplyOutletNode)
    refute(check(:check_zone_hvac_connectivity).flags.any? { |flag| flag.object_name == zone.nameString })
  end

  def test_plant_load_without_supply_pump_and_setpoint_and_a_connected_loop
    loop = OpenStudio::Model::PlantLoop.new(@model)
    load = OpenStudio::Model::CoilHeatingWater.new(@model)
    loop.addDemandBranchForComponent(load)
    flags = check(:check_plant_hvac_connectivity).flags
    assert(flags.any? { |flag| flag.message.include?('no identified supply equipment') })
    assert(flags.any? { |flag| flag.message.include?('No supported pump') })
    assert(flags.any? { |flag| flag.message.include?('no setpoint manager') })
    OpenStudio::Model::PumpVariableSpeed.new(@model).addToNode(loop.supplyInletNode)
    loop.addSupplyBranchForComponent(OpenStudio::Model::BoilerHotWater.new(@model))
    OpenStudio::Model::SetpointManagerScheduled.new(@model, constant(50)).addToNode(loop.loopTemperatureSetpointNode)
    assert_empty(check(:check_plant_hvac_connectivity).flags)
  end

  def test_disconnected_water_component_is_advisory
    coil = OpenStudio::Model::CoilCoolingWater.new(@model)
    flags = check(:check_plant_hvac_connectivity).flags
    assert(flags.any? { |flag| flag.object_name == coil.nameString && flag.severity == :info && flag.message.include?('not connected') })
  end

  def test_disconnected_air_coil_is_advisory_and_connected_coil_is_not
    coil = OpenStudio::Model::CoilHeatingElectric.new(@model)
    assert(check(:check_zone_hvac_connectivity).flags.any? { |flag| flag.object_name == coil.nameString && flag.message.include?('air-side coil') })
    loop = OpenStudio::Model::AirLoopHVAC.new(@model)
    coil.addToNode(loop.supplyOutletNode)
    refute(check(:check_zone_hvac_connectivity).flags.any? { |flag| flag.object_name == coil.nameString })
  end

  def test_boiler_on_cooling_sized_plant_is_advisory
    loop = OpenStudio::Model::PlantLoop.new(@model)
    loop.sizingPlant.setLoopType('Cooling')
    loop.addSupplyBranchForComponent(OpenStudio::Model::BoilerHotWater.new(@model))
    assert(check(:check_plant_hvac_connectivity).flags.any? { |flag| flag.severity == :warning && flag.message.include?('boiler') && flag.message.include?('Cooling') })
  end

  def test_outdoor_air_limits_schedules_and_economizer_conflicts
    controller = OpenStudio::Model::ControllerOutdoorAir.new(@model)
    controller.setMinimumOutdoorAirFlowRate(2)
    controller.setMaximumOutdoorAirFlowRate(1)
    controller.setMinimumFractionofOutdoorAirSchedule(constant(0.8))
    controller.setMaximumFractionofOutdoorAirSchedule(constant(0.5))
    controller.setEconomizerControlType('FixedDryBulb')
    controller.setEconomizerMinimumLimitDryBulbTemperature(25)
    controller.setEconomizerMaximumLimitDryBulbTemperature(20)
    flags = check(:check_outdoor_air_control_consistency).flags
    assert(flags.any? { |flag| flag.message.include?('minimum outdoor-air flow exceeds') })
    assert(flags.any? { |flag| flag.message.include?('fraction schedule exceeds') })
    assert(flags.any? { |flag| flag.message.include?('minimum dry-bulb limit exceeds') })
    controller.autosizeMaximumOutdoorAirFlowRate
    controller.setMaximumFractionofOutdoorAirSchedule(constant(1.0))
    controller.setEconomizerControlType('NoEconomizer')
    flags = check(:check_outdoor_air_control_consistency).flags
    assert(flags.any? { |flag| flag.severity == :info && flag.message.include?('before sizing') })
    refute(flags.any? { |flag| flag.severity == :error })
  end

  def test_outdoor_air_schedules_are_compared_at_the_same_time
    controller = OpenStudio::Model::ControllerOutdoorAir.new(@model)
    controller.setMaximumOutdoorAirFlowRate(1)
    controller.setMinimumFractionofOutdoorAirSchedule(ruleset(12 => 0.1, 24 => 0.8))
    controller.setMaximumFractionofOutdoorAirSchedule(ruleset(12 => 0.2, 24 => 0.9))
    refute(check(:check_outdoor_air_control_consistency).flags.any? { |flag| flag.message.include?('fraction schedule exceeds') })
    controller.setMaximumFractionofOutdoorAirSchedule(OpenStudio::Model::ScheduleCompact.new(@model))
    assert(check(:check_outdoor_air_control_consistency).flags.any? { |flag| flag.message.include?('not assessed') })
  end

  def test_hard_sized_limits_and_unresolved_autosizing
    loop = OpenStudio::Model::PlantLoop.new(@model)
    loop.setMinimumLoopFlowRate(2)
    loop.setMaximumLoopFlowRate(1)
    loop.setMinimumLoopTemperature(40)
    loop.setMaximumLoopTemperature(30)
    pump = OpenStudio::Model::PumpVariableSpeed.new(@model)
    pump.setMinimumFlowRate(2)
    pump.setRatedFlowRate(1)
    boiler = OpenStudio::Model::BoilerHotWater.new(@model)
    boiler.setMinimumPartLoadRatio(0.9)
    boiler.setMaximumPartLoadRatio(0.5)
    flags = check(:check_hvac_hard_sized_inputs).flags
    assert(flags.any? { |flag| flag.object_name == loop.nameString && flag.message.include?('plant loop flow') && flag.severity == :error })
    assert(flags.any? { |flag| flag.object_name == loop.nameString && flag.message.include?('plant loop temperature') && flag.severity == :error })
    assert(flags.any? { |flag| flag.object_name == pump.nameString && flag.message.include?('pump flow') && flag.severity == :error })
    assert(flags.any? { |flag| flag.object_name == boiler.nameString && flag.message.include?('part-load ratio') && flag.severity == :error })
    assert(flags.any? { |flag| flag.object_name == boiler.nameString && flag.message.include?('autosized or unspecified') })
    loop.autosizeMaximumLoopFlowRate
    refute(check(:check_hvac_hard_sized_inputs).flags.any? { |flag| flag.object_name == loop.nameString && flag.message.include?('flow') && flag.severity == :error })
  end

  def test_curve_behavior_checks_domain_and_role_not_only_rated_point
    coil = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(@model)
    curve = OpenStudio::Model::CurveQuadratic.new(@model)
    curve.setMinimumValueofx(0)
    curve.setMaximumValueofx(1)
    curve.setCoefficient1Constant(-0.2)
    curve.setCoefficient2x(1.2)
    curve.setCoefficient3xPOW2(0)
    coil.setTotalCoolingCapacityFunctionOfFlowFractionCurve(curve)
    flags = check(:check_equipment_curve_physical_behavior).flags
    assert(flags.any? { |flag| flag.object_name == curve.nameString && flag.message.include?('nonfinite or negative') })
    curve.setCoefficient1Constant(1)
    curve.setCoefficient2x(0)
    refute(check(:check_equipment_curve_physical_behavior).flags.any? { |flag| flag.object_name == curve.nameString })
    curve.setCoefficient1Constant(0.5)
    coil.setPartLoadFractionCorrelationCurve(curve)
    flags = check(:check_equipment_curve_physical_behavior).flags
    assert(flags.any? { |flag| flag.object_name == curve.nameString && flag.message.include?('physically inappropriate') })
  end

  def test_chiller_part_load_energy_modifier_is_not_a_cycling_fraction
    chiller = OpenStudio::Model::ChillerElectricEIR.new(@model)
    curve = OpenStudio::Model::CurveQuadratic.new(@model)
    curve.setMinimumValueofx(0)
    curve.setMaximumValueofx(1)
    curve.setCoefficient1Constant(1.5)
    curve.setCoefficient2x(0)
    curve.setCoefficient3xPOW2(0)
    chiller.setElectricInputToCoolingOutputRatioFunctionOfPLR(curve)
    refute(check(:check_equipment_curve_physical_behavior).flags.any? { |flag| flag.object_name == curve.nameString })
  end

  def test_biquadratic_curve_is_sampled_inside_its_domain
    coil = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(@model)
    curve = OpenStudio::Model::CurveBiquadratic.new(@model)
    curve.setMinimumValueofx(0)
    curve.setMaximumValueofx(1)
    curve.setMinimumValueofy(0)
    curve.setMaximumValueofy(1)
    curve.setCoefficient1Constant(0.9)
    curve.setCoefficient2x(-4)
    curve.setCoefficient3xPOW2(4)
    coil.setTotalCoolingCapacityFunctionOfTemperatureCurve(curve)
    assert(check(:check_equipment_curve_physical_behavior).flags.any? { |flag| flag.object_name == curve.nameString && flag.message.include?('nonfinite or negative') })
  end

  def test_unassessed_boiler_efficiency_curve_is_reported
    boiler = OpenStudio::Model::BoilerHotWater.new(@model)
    boiler.setNormalizedBoilerEfficiencyCurve(OpenStudio::Model::CurveQuadratic.new(@model))
    assert(check(:check_equipment_curve_physical_behavior).flags.any? { |flag| flag.object_name == boiler.nameString && flag.message.include?('not assessed') })
  end
end
