require_relative '../../helpers/minitest_helper'

class TestQAQCVentilation < Minitest::Test
  QAQC = OpenstudioStandards::QAQC
  METHODS = [:check_infiltration_inputs, :check_demand_controlled_ventilation, :check_energy_recovery,
             :check_outdoor_air_rates, :check_outdoor_air_loads].freeze

  def setup
    @model = OpenStudio::Model::Model.new
    @model.getBuilding
    @model.getClimateZones.setClimateZone('ASHRAE', '5A')
    @runner = QAQC::QAQCRunner.new(model: @model)
  end

  def constant(value)
    schedule = OpenStudio::Model::ScheduleConstant.new(@model)
    schedule.setValue(value)
    schedule
  end

  def space
    points = OpenStudio::Point3dVector.new
    [[0, 0], [0, 10], [10, 10], [10, 0]].each { |x, y| points << OpenStudio::Point3d.new(x, y, 0) }
    room = OpenStudio::Model::Space.fromFloorPrint(points, 3.0, @model).get
    room.surfaces.select { |surface| surface.surfaceType == 'Floor' }.each { |surface| surface.setOutsideBoundaryCondition('Ground') }
    type = OpenStudio::Model::SpaceType.new(@model)
    type.additionalProperties.setFeature('ventilation_space_type', 'airport_concourse_ventilation')
    room.setSpaceType(type)
    room
  end

  def loop_with_oa(room = nil)
    air_loop = OpenStudio::Model::AirLoopHVAC.new(@model)
    air_loop.setDesignSupplyAirFlowRate(5.0)
    controller = OpenStudio::Model::ControllerOutdoorAir.new(@model)
    controller.setMinimumOutdoorAirFlowRate(4.0)
    system = OpenStudio::Model::AirLoopHVACOutdoorAirSystem.new(@model, controller)
    system.addToNode(air_loop.supplyInletNode)
    unless room.nil?
      zone = OpenStudio::Model::ThermalZone.new(@model)
      room.setThermalZone(zone)
      air_loop.addBranchForZone(zone)
    end
    [air_loop, controller, system]
  end

  def run_check(method, options = {})
    args = [:check_demand_controlled_ventilation, :check_energy_recovery, :check_outdoor_air_rates].include?(method) ? ['90.1-2013'] : []
    result = @runner.run_check(method, 'Ventilation', *args, **options)
    refute_equal(:execution_error, result.status, result.execution_error)
    result
  end

  def infiltration(room)
    load = OpenStudio::Model::SpaceInfiltrationDesignFlowRate.new(@model)
    load.setSpace(room)
    load.setFlowperExteriorSurfaceArea(0.001)
    load.setSchedule(constant(1.0))
    load
  end

  def design_days
    winter = OpenStudio::Model::DesignDay.new(@model)
    winter.setDayType('WinterDesignDay')
    winter.setMaximumDryBulbTemperature(-10.0)
    winter.setDailyDryBulbTemperatureRange(0.0)
    winter.setBarometricPressure(101_325.0)
    summer = OpenStudio::Model::DesignDay.new(@model)
    summer.setDayType('SummerDesignDay')
    summer.setMaximumDryBulbTemperature(35.0)
    summer.setBarometricPressure(101_325.0)
    summer.setHumidityConditionType('HumidityRatio')
    summer.setHumidityRatioAtMaximumDryBulb(0.02)
    [winter, summer]
  end

  def test_checklist_registration_and_no_model_mutation
    room = space
    infiltration(room)
    loop_with_oa(room)
    design_days
    before = @model.to_s
    specs = QAQC::QAQCRunner.checklist_specs(:qa, target_standard: '90.1-2013')
    assert_empty(METHODS - specs.map { |spec| spec[:method] })
    METHODS.each { |method| run_check(method) }
    assert_equal(before, @model.to_s)
    refute_includes(specs.map { |spec| spec[:method] }, :check_internal_loads)
  end

  def test_infiltration_checks_inherited_objects_and_reports_no_assumed_target
    room = space
    load = infiltration(room)
    load.setSpaceType(room.spaceType.get)
    result = run_check(:check_infiltration_inputs)
    assert_equal([:info], result.flags.map(&:severity))
    assert_includes(result.flags.first.message, 'No airtightness reference')
    load.setConstantTermCoefficient(0.0)
    result = run_check(:check_infiltration_inputs)
    assert(result.flags.any? { |flag| flag.severity == :warning && flag.message.include?('coefficients are zero') })
    load.setSchedule(constant(1.1))
    assert(run_check(:check_infiltration_inputs).flags.any? { |flag| flag.severity == :error })
  end

  def test_exterior_space_missing_infiltration_and_alternative_leakage_model
    room = space
    assert_equal(:warning, run_check(:check_infiltration_inputs).flags.first.severity)
    leakage = OpenStudio::Model::SpaceInfiltrationEffectiveLeakageArea.new(@model)
    leakage.setSpace(room)
    result = run_check(:check_infiltration_inputs)
    assert_equal([:info], result.flags.map(&:severity))
    assert_includes(result.flags.first.message, 'not assessed')
  end

  def test_infiltration_flow_severity_depends_on_each_spaces_outdoor_boundary
    exterior = space
    interior = space
    interior.surfaces.each { |surface| surface.setOutsideBoundaryCondition('Adiabatic') }
    interior.setSpaceType(exterior.spaceType.get)
    load = infiltration(exterior)
    load.setSpaceType(exterior.spaceType.get)
    flags = run_check(:check_infiltration_inputs).flags.select { |flag| flag.message.include?('design flow or all weather coefficients are zero') }
    assert_equal(1, flags.size)
    assert_equal(:info, flags.first.severity)
    assert_includes(flags.first.message, interior.name.to_s)

    load.setFlowperExteriorSurfaceArea(0.0)
    flags = run_check(:check_infiltration_inputs).flags.select { |flag| flag.message.include?('design flow or all weather coefficients are zero') }
    assert_equal(:info, flags.find { |flag| flag.message.include?(interior.name.to_s) }.severity)
    assert_equal(:warning, flags.find { |flag| flag.message.include?(exterior.name.to_s) }.severity)

    load.setDesignFlowRate(1.0)
    reference = { method: 'nist', airtightness_value: 3.6, pressure: 4.0, area_basis: '5-sided' }
    flags = run_check(:check_infiltration_inputs, reference: reference).flags.select { |flag| flag.message.include?('nominal infiltration') }
    assert_equal(:info, flags.find { |flag| flag.message.include?(interior.name.to_s) }.severity)
    assert_equal(:warning, flags.find { |flag| flag.message.include?(exterior.name.to_s) }.severity)
  end

  def test_explicit_reference_area_basis_tolerance_and_paired_schedules
    room = space
    first = infiltration(room)
    second = infiltration(room)
    first.setSchedule(constant(0.5))
    second.setSchedule(constant(0.5))
    reference = { method: 'nist', airtightness_value: 3.6, pressure: 4.0, area_basis: '5-sided' }
    assert_empty(run_check(:check_infiltration_inputs, reference: reference).flags)
    first.setFlowperExteriorSurfaceArea(0.0012)
    assert_empty(run_check(:check_infiltration_inputs, reference: reference).flags)
    first.setFlowperExteriorSurfaceArea(0.001201)
    assert_equal(1, run_check(:check_infiltration_inputs, reference: reference).flags.size)
    first.setFlowperExteriorSurfaceArea(0.001)
    assert_equal(2, run_check(:check_infiltration_inputs, reference: reference.merge(area_basis: '4-sided')).flags.size)
    off = constant(0.0)
    first.setSchedule(off)
    second.setSchedule(off)
    result = run_check(:check_infiltration_inputs)
    assert_equal(1, result.flags.count { |flag| flag.message.include?('schedule is zero') })
  end

  def test_missing_sizing_is_not_treated_as_no_dcv_or_recovery_requirement
    air_loop, controller = loop_with_oa
    controller.autosizeMinimumOutdoorAirFlowRate
    [:check_demand_controlled_ventilation, :check_energy_recovery, :check_outdoor_air_loads].each do |method|
      result = run_check(method)
      assert(result.flags.any? { |flag| flag.severity == :info && flag.message.include?('unavailable before sizing') })
    end
    assert(air_loop.sqlFile.empty?) if air_loop.respond_to?(:sqlFile)
  end

  def test_dcv_requirement_and_enabled_configuration
    room = space
    definition = OpenStudio::Model::PeopleDefinition.new(@model)
    definition.setNumberofPeople(100.0)
    people = OpenStudio::Model::People.new(definition)
    people.setSpace(room)
    people.setNumberofPeopleSchedule(constant(1.0))
    _air_loop, controller = loop_with_oa(room)
    result = run_check(:check_demand_controlled_ventilation)
    assert(result.flags.any? { |flag| flag.message.include?('is required') && flag.standard == '90.1-2013' })
    controller.controllerMechanicalVentilation.setDemandControlledVentilation(true)
    result = run_check(:check_demand_controlled_ventilation)
    assert(result.flags.any? { |flag| flag.message.include?('no per-person') })
    oa = OpenStudio::Model::DesignSpecificationOutdoorAir.new(@model)
    oa.setOutdoorAirFlowperPerson(0.003)
    room.setDesignSpecificationOutdoorAir(oa)
    assert_empty(run_check(:check_demand_controlled_ventilation).flags)
  end

  def test_recovery_requirement_and_zero_effectiveness
    _air_loop, _controller, system = loop_with_oa
    assert(run_check(:check_energy_recovery).flags.any? { |flag| flag.message.include?('is required') })
    exchanger = OpenStudio::Model::HeatExchangerAirToAirSensibleAndLatent.new(@model)
    exchanger.addToNode(system.outboardOANode.get)
    assert_empty(run_check(:check_energy_recovery).flags)
    [:SensibleEffectivenessat75HeatingAirFlow, :LatentEffectivenessat75HeatingAirFlow,
     :SensibleEffectivenessat75CoolingAirFlow, :LatentEffectivenessat75CoolingAirFlow,
     :SensibleEffectivenessat100HeatingAirFlow, :LatentEffectivenessat100HeatingAirFlow,
     :SensibleEffectivenessat100CoolingAirFlow, :LatentEffectivenessat100CoolingAirFlow].each { |field| exchanger.public_send("set#{field}", 0.0) }
    assert(run_check(:check_energy_recovery).flags.any? { |flag| flag.message.include?('effectiveness inputs are zero') })
  end

  def test_recovery_constant_availability_matches_ruleset_without_mutation
    air_loop, _controller, _system = loop_with_oa
    air_loop.setAvailabilitySchedule(constant(0.5))
    ruleset = OpenStudio::Model::ScheduleRuleset.new(@model)
    ruleset.defaultDaySchedule.addValue(OpenStudio::Time.new(0, 24, 0, 0), 0.5)
    ['90.1-2013', '90.1-2016', '90.1-2019'].each do |template|
      standard = Standard.build(template)
      before = @model.to_s
      constant_limit = standard.air_loop_hvac_energy_recovery_ventilator_flow_limit(air_loop, 'ASHRAE 169-2013-5A', 0.8)
      assert_equal(before, @model.to_s)
      air_loop.setAvailabilitySchedule(ruleset)
      ruleset_limit = standard.air_loop_hvac_energy_recovery_ventilator_flow_limit(air_loop, 'ASHRAE 169-2013-5A', 0.8)
      assert_equal(ruleset_limit, constant_limit)
      air_loop.setAvailabilitySchedule(constant(0.5))
    end
  end

  def test_space_outdoor_air_override_and_inclusive_tolerance
    room = space
    OpenstudioStandards::Ventilation.create_typical_ventilation(@model, template: '90.1-2013')
    assert_empty(run_check(:check_outdoor_air_rates).flags)
    inherited = room.designSpecificationOutdoorAir.get
    override = inherited.clone(@model).to_DesignSpecificationOutdoorAir.get
    room.setDesignSpecificationOutdoorAir(override)
    original = override.outdoorAirFlowperFloorArea
    override.setOutdoorAirFlowperFloorArea(original * 1.2)
    assert_empty(run_check(:check_outdoor_air_rates).flags)
    override.setOutdoorAirFlowperFloorArea(original * 1.201)
    result = run_check(:check_outdoor_air_rates)
    assert_equal(1, result.flags.size)
    assert_equal(room.name.to_s, result.flags.first.object_name)
    assert_in_delta(original, inherited.outdoorAirFlowperFloorArea, 1.0e-9)
    other = space
    other.resetSpaceType
    flags = run_check(:check_outdoor_air_rates).flags
    missing = flags.find { |flag| flag.object_name == other.name.to_s }
    assert_equal(:info, missing.severity)
    assert_includes(missing.fix, 'ventilation reference dataset')
    assert_equal(missing.fix, missing.to_h[:fix])
    refute_nil(flags.find { |flag| flag.object_name == room.name.to_s }.fix)
  end

  def test_outdoor_air_ach_and_maximum_method
    room = space
    rates = { per_person: 0.0, per_area: 0.0, air_changes: 1.0, source: 'test reference' }
    oa = OpenStudio::Model::DesignSpecificationOutdoorAir.new(@model)
    oa.setOutdoorAirFlowAirChangesperHour(1.0)
    oa.setOutdoorAirFlowRate(room.volume / 3600.0)
    oa.setOutdoorAirMethod('Maximum')
    room.setDesignSpecificationOutdoorAir(oa)
    QAQC.stub(:ventilation_target_rates, rates) { assert_empty(run_check(:check_outdoor_air_rates).flags) }
    oa.setOutdoorAirMethod('Sum')
    QAQC.stub(:ventilation_target_rates, rates) do
      result = run_check(:check_outdoor_air_rates)
      assert_equal(1, result.flags.size)
      assert_in_delta(room.volume / 3600.0, result.flags.first.expected_value, 1.0e-9)
    end
  end

  def test_outdoor_air_load_estimates_and_missing_humidity
    _air_loop, controller = loop_with_oa
    controller.setMinimumOutdoorAirFlowRate(1.0)
    _winter, summer = design_days
    result = run_check(:check_outdoor_air_loads)
    assert_equal([:info, :info], result.flags.map(&:severity))
    heating = result.flags.find { |flag| flag.actual_value.key?(:heating_sensible_w) }.actual_value[:heating_sensible_w]
    cooling = result.flags.find { |flag| flag.actual_value.key?(:cooling_latent_w) }.actual_value
    assert_in_delta(37_555, heating, 30)
    assert_in_delta(13_327, cooling[:cooling_sensible_w], 30)
    assert_in_delta(30_110, cooling[:cooling_latent_w], 30)
    summer.setHumidityConditionType('Enthalpy')
    result = run_check(:check_outdoor_air_loads)
    assert(result.flags.any? { |flag| flag.message.include?('latent not assessed') })
  end

  def test_wetbulb_humidity_uses_sdk_percent_rh_and_agrees_with_dewpoint
    _winter, summer = design_days
    state = OpenStudio::AirState.fromDryBulbRelativeHumidityPressure(35.0, 50.0, summer.barometricPressure).get
    summer.setHumidityConditionType('Wetbulb')
    summer.setWetBulbOrDewPointAtMaximumDryBulb(state.wetbulb)
    assert_in_delta(state.humidityRatio, QAQC.ventilation_design_day_humidity(summer), 1.0e-6)
    summer.setHumidityConditionType('Dewpoint')
    summer.setWetBulbOrDewPointAtMaximumDryBulb(state.dewpoint)
    assert_in_delta(state.humidityRatio, QAQC.ventilation_design_day_humidity(summer), 1.0e-6)
  end

  def test_native_doas_loads_are_not_counted_again_on_child_air_loops
    child, _controller, _system = loop_with_oa
    central = OpenStudio::Model::ControllerOutdoorAir.new(@model)
    central.setMinimumOutdoorAirFlowRate(2.0)
    oa = OpenStudio::Model::AirLoopHVACOutdoorAirSystem.new(@model, central)
    doas = OpenStudio::Model::AirLoopHVACDedicatedOutdoorAirSystem.new(oa)
    assert(doas.addAirLoop(child))
    design_days
    result = run_check(:check_outdoor_air_loads)
    assert_equal(2, result.flags.size)
    assert(result.flags.all? { |flag| flag.object_name == doas.name.to_s })
    result = run_check(:check_energy_recovery)
    assert(result.flags.any? { |flag| flag.object_name == doas.name.to_s && flag.message.include?('does not support') })
  end

  def test_invalid_reference_and_tolerance_are_explicit_execution_errors
    result = @runner.run_check(:check_infiltration_inputs, 'Infiltration', reference: { method: 'nist' })
    assert_equal(:execution_error, result.status)
    result = @runner.run_check(:check_outdoor_air_rates, 'Ventilation', '90.1-2013', tolerance: -0.1)
    assert_equal(:execution_error, result.status)
  end

  def test_a_missing_humidity_day_does_not_reuse_another_days_latent_estimate
    loop_with_oa
    _winter, summer = design_days
    missing = summer.clone(@model).to_DesignDay.get
    missing.setName('Missing Humidity')
    missing.setHumidityConditionType('Enthalpy')
    result = run_check(:check_outdoor_air_loads)
    flag = result.flags.find { |item| item.message.start_with?('Missing Humidity:') }
    assert_nil(flag.actual_value[:cooling_latent_w])
    assert_includes(flag.message, 'latent not assessed')
  end

  def test_missing_climate_and_unimplemented_standard_rules_report_unassessed_coverage
    loop_with_oa
    @model.getClimateZones.clear
    result = run_check(:check_energy_recovery)
    assert(result.flags.any? { |flag| flag.severity == :info && flag.message.include?('climate zone is missing') })
    result = @runner.run_check(:check_demand_controlled_ventilation, 'Ventilation', 'DOE Ref Pre-1980')
    refute_equal(:execution_error, result.status, result.execution_error)
    assert(result.flags.any? { |flag| flag.severity == :info && flag.message.include?('no implemented') })
  end
end
