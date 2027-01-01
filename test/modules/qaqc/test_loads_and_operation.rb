require_relative '../../helpers/minitest_helper'

class TestQAQCLoadsAndOperation < Minitest::Test
  def setup
    @model = OpenStudio::Model::Model.new
    @model.getYearDescription.setCalendarYear(2009)
    @model.getRunPeriod.setBeginMonth(1)
    @model.getRunPeriod.setBeginDayOfMonth(1)
    @model.getRunPeriod.setEndMonth(1)
    @model.getRunPeriod.setEndDayOfMonth(1)
    @space = OpenStudio::Model::Space.new(@model)
    @space.setName('Classroom')
    @space.setFloorArea(100)
    @zone = OpenStudio::Model::ThermalZone.new(@model)
    @space.setThermalZone(@zone)
    @type = OpenStudio::Model::SpaceType.new(@model)
    @space.setSpaceType(@type)
    @runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model, error_backtrace: true)
  end

  def constant(value)
    schedule = OpenStudio::Model::ScheduleConstant.new(@model)
    schedule.setValue(value)
    schedule
  end

  def people(owner = @space, count = 10, schedule = constant(1))
    definition = OpenStudio::Model::PeopleDefinition.new(@model)
    definition.setNumberofPeople(count)
    object = OpenStudio::Model::People.new(definition)
    owner.is_a?(OpenStudio::Model::SpaceType) ? object.setSpaceType(owner) : object.setSpace(owner)
    object.setNumberofPeopleSchedule(schedule) unless schedule.nil?
    object
  end

  def lights(owner = @space, schedule = constant(1))
    definition = OpenStudio::Model::LightsDefinition.new(@model)
    definition.setLightingLevel(100)
    object = OpenStudio::Model::Lights.new(definition)
    owner.is_a?(OpenStudio::Model::SpaceType) ? object.setSpaceType(owner) : object.setSpace(owner)
    object.setSchedule(schedule) unless schedule.nil?
    object
  end

  def check(method, *, **)
    result = @runner.run_check(method, 'Phase 2', *, **)
    refute_equal(:execution_error, result.status, result.execution_error)
    assert(result.flags.all? { |flag| !flag.fix.to_s.empty? })
    result
  end

  def test_inherited_schedules_missing_schedules_and_water_default
    object = lights(@type, nil)
    defaults = OpenStudio::Model::DefaultScheduleSet.new(@model)
    defaults.setLightingSchedule(constant(1))
    @type.setDefaultScheduleSet(defaults)
    fixture = OpenStudio::Model::WaterUseEquipment.new(OpenStudio::Model::WaterUseEquipmentDefinition.new(@model))
    fixture.waterUseEquipmentDefinition.setPeakFlowRate(0.001)
    fixture.setSpace(@space)
    assert_empty(check(:check_load_schedule_assignments).flags)
    defaults.resetLightingSchedule
    assert_equal([object.handle], check(:check_load_schedule_assignments).flags.map { |flag| @model.getModelObjectByName(flag.object_name).get.handle })
    object.setSchedule(constant(0))
    assert_includes(check(:check_load_schedule_assignments).flags.first.message, 'never positive')
  end

  def test_inactivity_uses_only_requested_dates_and_preserves_model
    schedule = OpenStudio::Model::ScheduleRuleset.new(@model)
    schedule.defaultDaySchedule.addValue(OpenStudio::Time.new(0, 24), 1)
    rule = OpenStudio::Model::ScheduleRule.new(schedule)
    rule.setStartDate(OpenStudio::Date.new(OpenStudio::MonthOfYear.new(1), 1, 2009))
    rule.setEndDate(OpenStudio::Date.new(OpenStudio::MonthOfYear.new(1), 1, 2009))
    rule.setApplyAllDays(true)
    rule.daySchedule.addValue(OpenStudio::Time.new(0, 24), 0)
    lights(@space, schedule)
    before = @model.to_s
    assert_equal(1, check(:check_load_schedule_assignments).flags.size)
    assert_equal(before, @model.to_s)
    @model.getRunPeriod.setBeginDayOfMonth(2)
    @model.getRunPeriod.setEndDayOfMonth(2)
    assert_empty(check(:check_load_schedule_assignments).flags)
  end

  def test_accounting_applies_each_multiplier_once_and_flags_only_potential_duplicates
    occupant = people(@type, 5)
    occupant.setMultiplier(2)
    @zone.setMultiplier(4)
    inherited = lights(@type)
    direct = OpenStudio::Model::Lights.new(inherited.lightsDefinition)
    direct.setSpace(@space)
    direct.setSchedule(constant(1))
    result = check(:check_load_accounting)
    totals = result.details[:spaces].first[:effective_loads]
    assert_equal(40, totals[:people])
    assert_equal(800, totals[:lights])
    assert_equal(1, result.flags.count { |flag| flag.message.include?('same lights definition') })
    direct.remove
    lights(@space)
    refute(check(:check_load_accounting).flags.any? { |flag| flag.message.include?('same lights definition') })
  end

  def test_people_without_loads_respects_inherited_lighting
    people
    lights(@type)
    findings = check(:check_occupied_space_loads).flags
    assert_equal(1, findings.size)
    assert_includes(findings.first.message, 'equipment')
  end

  def test_activity_reference_is_typical_and_unknown_classifications_are_unassessed
    occupant = people
    occupant.setActivityLevelSchedule(constant(200))
    reference = Object.new
    reference.define_singleton_method(:space_type_get_standards_data) { |_| { 'occupancy_activity_schedule' => 'Seated' } }
    reference.define_singleton_method(:standards_data) { { 'schedules' => [{ 'name' => 'Seated', 'values' => [120.0] }] } }
    Standard.stub(:build, reference) do
      flag = check(:check_occupant_activity).flags.first
      assert_equal(:warning, flag.severity)
      assert_equal([120.0, 120.0], flag.expected_value)
      occupant.activityLevelSchedule.get.to_ScheduleConstant.get.setValue(120)
      assert_empty(check(:check_occupant_activity).flags)
    end
    @space.resetSpaceType
    assert_includes(check(:check_occupant_activity).flags.first.message, 'not assessed')
    occupant.resetActivityLevelSchedule
    assert_includes(check(:check_occupant_activity).flags.first.message, 'No effective occupant activity')
  end

  def test_totals_do_not_assume_room_capacities_are_unique_population
    people(@space, 10)
    other = OpenStudio::Model::Space.new(@model)
    other.setName('Cafeteria')
    other.setFloorArea(100)
    other.setPartofTotalFloorArea(false)
    people(other, 10)
    result = check(:check_occupancy_totals)
    assert_equal(20, result.details[:design_people])
    assert_equal(20, result.details[:coincident_peak_people])
    refute(result.flags.any? { |flag| flag.severity == :warning })
    result = check(:check_occupancy_totals, population_limit: 15,
                                            shared_population_groups: [{ spaces: ['Classroom', 'Cafeteria'], population_limit: 10 }])
    assert_equal(2, result.flags.count { |flag| flag.severity == :warning })
  end

  def test_coincident_loads_are_aggregated
    people
    lights(@space, constant(0))
    lights(@type, constant(1))
    assert_empty(check(:check_coincident_load_coordination).flags)
    @type.lights.first.setSchedule(constant(0))
    result = check(:check_coincident_load_coordination)
    assert_equal(24.0, result.flags.first.actual_value)
    @space.people.first.setNumberofPeopleSchedule(constant(0))
    @type.lights.first.setSchedule(constant(1))
    assert_includes(check(:check_coincident_load_coordination).flags.first.message, 'unoccupied')
  end

  def test_subhourly_ventilation_conflicts_and_occupancy_jumps
    people
    schedule = OpenStudio::Model::ScheduleRuleset.new(@model)
    schedule.defaultDaySchedule.addValue(OpenStudio::Time.new(0, 0, 20), 0)
    schedule.defaultDaySchedule.addValue(OpenStudio::Time.new(0, 24), 1)
    outdoor_air = OpenStudio::Model::DesignSpecificationOutdoorAir.new(@model)
    outdoor_air.setOutdoorAirFlowperPerson(0.01)
    outdoor_air.setOutdoorAirFlowRateFractionSchedule(schedule)
    @space.setDesignSpecificationOutdoorAir(outdoor_air)
    assert_empty(check(:check_coincident_load_coordination).flags)
    finding = check(:check_coincident_load_coordination, minimum_hours: 0.25).flags.first
    assert_in_delta(1.0 / 3, finding.actual_value)
    assert_includes(finding.message, 'actual ventilation was not established')
    @space.people.first.setNumberofPeopleSchedule(schedule)
    assert(check(:check_occupancy_totals).flags.any? { |flag| flag.message.include?('abruptly') })
  end

  def test_it_equipment_and_luminaires_are_included_in_effective_loads
    people
    fixture_definition = OpenStudio::Model::LuminaireDefinition.new(@model)
    fixture_definition.setLightingPower(100)
    fixture = OpenStudio::Model::Luminaire.new(fixture_definition)
    fixture.setSpaceType(@type)
    fixture.setMultiplier(2)
    fixture.setSchedule(constant(1))
    it_definition = OpenStudio::Model::ElectricEquipmentITEAirCooledDefinition.new(@model)
    it_definition.setDesignLevel(150)
    equipment = OpenStudio::Model::ElectricEquipmentITEAirCooled.new(it_definition)
    equipment.setSpace(@space)
    equipment.setMultiplier(3)
    equipment.setDesignPowerInputSchedule(constant(1))
    totals = check(:check_load_accounting).details[:spaces].first[:effective_loads]
    assert_equal(200, totals[:lights])
    assert_equal(450, totals[:equipment])
    assert_empty(check(:check_occupied_space_loads).flags)
    assert_empty(check(:check_load_schedule_assignments).flags)
  end

  def test_invalid_or_unsupported_profiles_are_not_treated_as_zero
    occupant = people(@space, 10, constant(-1))
    assert_nil(check(:check_occupancy_totals).details[:coincident_peak_people])
    occupant.setNumberofPeopleSchedule(OpenStudio::Model::ScheduleYear.new(@model))
    result = check(:check_occupancy_totals)
    assert_nil(result.details[:coincident_peak_people])
    assert(result.flags.any? { |flag| flag.message.include?('not assessed') })
    invalid = @runner.run_check(:check_occupancy_totals, 'Occupancy',
                                shared_population_groups: [{ spaces: ['Unknown'], population_limit: 5 }])
    assert_equal(:execution_error, invalid.status)
    assert_includes(invalid.execution_error, 'unknown space')
  end

  def test_zone_and_mapped_plant_availability
    people
    off = constant(0)
    other_zone = OpenStudio::Model::ThermalZone.new(@model)
    other_space = OpenStudio::Model::Space.new(@model)
    other_space.setThermalZone(other_zone)
    people(other_space)
    ideal = OpenStudio::Model::ZoneHVACIdealLoadsAirSystem.new(@model)
    ideal.setAvailabilitySchedule(off)
    ideal.addToThermalZone(other_zone)
    loop = OpenStudio::Model::AirLoopHVAC.new(@model)
    loop.addBranchForZone(@zone)
    coil = OpenStudio::Model::CoilHeatingWater.new(@model)
    coil.addToNode(loop.supplyOutletNode)
    plant = OpenStudio::Model::PlantLoop.new(@model)
    plant.addDemandBranchForComponent(coil)
    manager = OpenStudio::Model::AvailabilityManagerScheduled.new(@model)
    manager.setSchedule(off)
    plant.addAvailabilityManager(manager)
    findings = check(:check_equipment_availability).flags
    names = findings.select { |flag| flag.severity == :warning }.map(&:object_name)
    assert_includes(names, ideal.nameString)
    assert_includes(names, plant.nameString)
    plant.availabilityManagers.each(&:remove)
    manager = OpenStudio::Model::AvailabilityManagerScheduledOff.new(@model)
    manager.setSchedule(constant(1))
    plant.addAvailabilityManager(manager)
    assert_includes(check(:check_equipment_availability).flags.map(&:object_name), plant.nameString)
  end

  def test_explicit_holidays_use_the_holiday_profile_without_mutation
    schedule = OpenStudio::Model::ScheduleRuleset.new(@model)
    schedule.defaultDaySchedule.addValue(OpenStudio::Time.new(0, 24), 1)
    holiday = OpenStudio::Model::ScheduleDay.new(@model)
    holiday.addValue(OpenStudio::Time.new(0, 24), 0)
    schedule.setHolidaySchedule(holiday)
    OpenStudio::Model::RunPeriodControlSpecialDays.new('1/1', @model)
    lights(@space, schedule)
    before = @model.to_s
    assert_includes(check(:check_load_schedule_assignments).flags.first.message, 'never positive')
    assert_equal(before, @model.to_s)
  end

  def test_occupied_unavailable_equipment_and_simulated_demand
    people
    loop = OpenStudio::Model::AirLoopHVAC.new(@model)
    loop.addBranchForZone(@zone)
    off = constant(0)
    loop.setAvailabilitySchedule(off)
    result = check(:check_equipment_availability)
    assert_equal(24.0, result.flags.first.actual_value)
    date = OpenStudio::Date.new(OpenStudio::MonthOfYear.new(1), 1, 2009)
    interval = OpenStudio::Time.new(0, 1)
    demand = OpenStudio::TimeSeries.new(date, interval, OpenStudio::Vector.new(2, 100.0), 'W')
    availability = OpenStudio::TimeSeries.new(date, interval, OpenStudio::Vector.new(2, 0.0), '')
    sql = Object.new
    sql.define_singleton_method(:connectionOpen) { true }
    sql.define_singleton_method(:availableEnvPeriods) { ['Annual'] }
    sql.define_singleton_method(:environmentType) { |_| OpenStudio::OptionalEnvironmentType.new(OpenStudio::EnvironmentType.new('WeatherRunPeriod')) }
    sql.define_singleton_method(:timeSeries) do |_period, frequency, variable, _key|
      raise "Unexpected SQL frequency: #{frequency}" unless frequency == 'Zone Timestep'

      OpenStudio::OptionalTimeSeries.new(variable == 'Schedule Value' ? availability : demand)
    end
    @runner.sql = sql
    result = check(:check_thermostat_demand_availability)
    assert_equal(2.0, result.flags.first.actual_value)
    assert_includes(result.flags.first.message, 'does not establish unmet load')
    availability = OpenStudio::TimeSeries.new(date, OpenStudio::Time.new(0, 0, 30), OpenStudio::Vector.new(2, 0.0), '')
    assert_includes(check(:check_thermostat_demand_availability).flags.first.message, 'do not align')
    sql.define_singleton_method(:timeSeries) { |*_args| OpenStudio::OptionalTimeSeries.new }
    assert_equal(:info, check(:check_thermostat_demand_availability).flags.first.severity)
  end

  def test_registration_metadata_and_invalid_reference_inputs
    specs = @runner.class.checklist_specs(:qa)
    assert_includes(specs.map { |spec| spec[:method] }, :check_occupancy_totals)
    refute_includes(specs.map { |spec| spec[:method] }, :check_thermostat_demand_availability)
    assert_equal('General model validation', @runner.class.reference_basis(:check_thermostat_demand_availability))
    before = @model.to_s
    locations = {
      check_load_schedule_assignments: 'schedules.rb',
      check_coincident_load_coordination: 'schedules.rb',
      check_load_accounting: 'internal_loads.rb',
      check_occupied_space_loads: 'internal_loads.rb',
      check_occupant_activity: 'internal_loads.rb',
      check_occupancy_totals: 'internal_loads.rb',
      check_equipment_availability: 'hvac_availability.rb',
      check_thermostat_demand_availability: 'hvac_availability.rb'
    }
    phase2 = @runner.class.default_check_specs.select { |spec| locations.key?(spec[:method]) }
    assert_equal(locations.keys.sort, phase2.map { |spec| spec[:method] }.sort)
    phase2.each do |spec|
      assert_equal(locations.fetch(spec[:method]), File.basename(OpenstudioStandards::QAQC.method(spec[:method]).source_location.first))
      metadata = OpenstudioStandards::QAQC.public_send(spec[:method], spec[:category], *spec.fetch(:args, []), name_only: true)
      assert_equal(3, metadata.size)
      check(spec[:method], *spec.fetch(:args, [])) unless spec[:method] == :check_thermostat_demand_availability
    end
    assert_equal(before, @model.to_s)
    invalid = @runner.run_check(:check_occupancy_totals, 'Occupancy', population_limit: -1)
    assert_equal(:execution_error, invalid.status)
    assert_includes(invalid.execution_error, 'population_limit')
  end
end
