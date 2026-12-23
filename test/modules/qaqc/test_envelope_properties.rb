require_relative '../../helpers/minitest_helper'

class TestQAQCEnvelopeProperties < Minitest::Test
  QAQC = OpenstudioStandards::QAQC
  METHODS = [:check_exterior_shade_properties, :check_thermal_mass, :check_thermal_bridging].freeze

  def setup
    @model = OpenStudio::Model::Model.new
    @runner = QAQC::QAQCRunner.new(model: @model)
  end

  def check(method)
    result = @runner.run_check(method, 'Envelope')
    refute_equal(:execution_error, result.status, result.execution_error)
    result
  end

  def points
    vector = OpenStudio::Point3dVector.new
    [[0, 0, 0], [0, 5, 0], [5, 5, 0], [5, 0, 0]].each { |point| vector << OpenStudio::Point3d.new(*point) }
    vector
  end

  def space
    OpenStudio::Model::Space.fromFloorPrint(points, 3.0, @model).get
  end

  def construction(material)
    construction = OpenStudio::Model::Construction.new(@model)
    construction.insertLayer(0, material)
    construction
  end

  def simple_window(u_factor = 2.0)
    material = OpenStudio::Model::SimpleGlazing.new(@model)
    material.setUFactor(u_factor)
    material.setSolarHeatGainCoefficient(0.8)
    construction(material)
  end

  def default_constructions(glazing)
    set = OpenStudio::Model::DefaultConstructionSet.new(@model)
    opaque = OpenStudio::Model::DefaultSurfaceConstructions.new(@model)
    opaque_construction = construction(opaque_mass)
    opaque.setWallConstruction(opaque_construction)
    opaque.setRoofCeilingConstruction(opaque_construction)
    opaque.setFloorConstruction(opaque_construction)
    set.setDefaultExteriorSurfaceConstructions(opaque)
    subsurfaces = OpenStudio::Model::DefaultSubSurfaceConstructions.new(@model)
    subsurfaces.setFixedWindowConstruction(glazing)
    subsurfaces.setOperableWindowConstruction(glazing)
    set.setDefaultExteriorSubSurfaceConstructions(subsurfaces)
    set
  end

  def envelope_check(standard = '90.1-2019')
    result = @runner.run_check(:check_envelope_conductance, 'Envelope', standard)
    refute_equal(:execution_error, result.status, result.execution_error)
    result
  end

  def set_climate
    @model.getClimateZones.setClimateZone('ASHRAE', '3A')
  end

  def opaque_mass
    material = OpenStudio::Model::StandardOpaqueMaterial.new(@model)
    material.setThickness(0.1)
    material.setDensity(1000)
    material.setSpecificHeat(900)
    material.setThermalConductivity(1.0)
    material
  end

  def window(room)
    wall = room.surfaces.find { |surface| surface.surfaceType == 'Wall' }
    wall.setWindowToWallRatio(0.3).get
  end

  def shade
    group = OpenStudio::Model::ShadingSurfaceGroup.new(@model)
    group.setShadingSurfaceType('Site')
    shade = OpenStudio::Model::ShadingSurface.new(points, @model)
    shade.setShadingSurfaceGroup(group)
    shade
  end

  def schedule(value)
    schedule = OpenStudio::Model::ScheduleConstant.new(@model)
    schedule.setValue(value)
    schedule
  end

  def test_checklist_and_all_checks_do_not_mutate_model
    room = space
    room.surfaces.each { |surface| surface.setConstruction(construction(opaque_mass)) }
    shade
    @model.getBuilding
    before = @model.to_s
    specs = QAQC::QAQCRunner.checklist_specs(:qa, target_standard: '90.1-2013')
    assert_empty(METHODS - specs.map { |spec| spec[:method] })
    METHODS.each do |method|
      assert_equal(3, QAQC.public_send(method, 'Envelope', name_only: true).size)
      check(method)
    end
    assert_equal(before, @model.to_s)
  end

  def test_opaque_shade_without_schedule_or_construction_is_valid
    shade
    assert_empty(check(:check_exterior_shade_properties).flags)
  end

  def test_shade_schedules_include_sizing_days_and_shared_transparent_schedule_is_reported_once
    first = shade
    second = shade
    sch = OpenStudio::Model::ScheduleRuleset.new(@model)
    sch.defaultDaySchedule.addValue(OpenStudio::Time.new(0, 24, 0, 0), 1.0)
    day = OpenStudio::Model::ScheduleDay.new(@model)
    day.addValue(OpenStudio::Time.new(0, 24, 0, 0), 0.5)
    sch.setSummerDesignDaySchedule(day)
    first.setTransmittanceSchedule(sch)
    second.setTransmittanceSchedule(sch)
    assert_empty(check(:check_exterior_shade_properties).flags)
    day.clearValues
    day.addValue(OpenStudio::Time.new(0, 24, 0, 0), 1.0)
    sch.setSummerDesignDaySchedule(day)
    flags = check(:check_exterior_shade_properties).flags
    assert_equal(1, flags.size)
    assert_equal(:info, flags.first.severity)
    assert_equal(sch.name.to_s, flags.first.object_name)
    assert_includes(flags.first.message, 'fully transparent')
  end

  def test_shade_transmittance_schedule_fraction_is_not_range_checked
    shade.setTransmittanceSchedule(schedule(1.1))
    assert_empty(check(:check_exterior_shade_properties).flags)
  end

  def test_shade_reflectance_and_unsupported_schedule
    object = shade
    object.setConstruction(construction(opaque_mass))
    assert_empty(check(:check_exterior_shade_properties).flags)
    object.setTransmittanceSchedule(OpenStudio::Model::ScheduleCompact.new(@model))
    flags = check(:check_exterior_shade_properties).flags
    assert(flags.any? { |flag| flag.severity == :info && flag.message.include?('not assessed') })
  end

  def test_existing_envelope_comparison_only_uses_actual_simple_glazing_shgc
    type = OpenStudio::Model::SpaceType.new(@model)
    room = space
    room.setSpaceType(type)
    room.surfaces.each { |surface| surface.setConstruction(construction(opaque_mass)) }
    detailed = OpenStudio::Model::StandardGlazing.new(@model)
    detailed.setSolarTransmittanceatNormalIncidence(0.9)
    detailed.setThickness(0.006)
    detailed.setConductivity(1.0)
    opening = window(room)
    opening.setConstruction(construction(detailed))
    standard = Object.new
    standard.define_singleton_method(:space_type_get_construction_properties) do |_space_type, _surface, _construction|
      { 'assembly_maximum_u_value' => 1.0, 'assembly_maximum_solar_heat_gain_coefficient' => 0.5 }
    end
    standard.define_singleton_method(:standards_data) do
      { 'construction_properties' => [{ 'intended_surface_type' => 'ExteriorWindow', 'standards_construction_type' => 'Fixed',
                                        'climate_zone_set' => 'ClimateZone 3', 'building_category' => 'Nonresidential',
                                        'assembly_maximum_u_value' => 1.0, 'assembly_maximum_solar_heat_gain_coefficient' => 0.5 }] }
    end
    standard.define_singleton_method(:space_type_get_standards_data) { |_type| nil }
    standard.define_singleton_method(:model_get_building_properties) { |_model| { 'climate_zone' => '3A' } }
    standard.define_singleton_method(:model_find_climate_zone_set) { |_model, _climate| 'ClimateZone 3' }
    Standard.stub(:build, standard) do
      result = @runner.run_check(:check_envelope_conductance, 'Envelope', '90.1-2013')
      refute_equal(:execution_error, result.status, result.execution_error)
      assert(result.flags.any? { |flag| flag.message.include?('solar transmittance is not SHGC') })
      refute(result.flags.any? { |flag| flag.message.start_with?('SHGC of') })
    end
    simple = OpenStudio::Model::SimpleGlazing.new(@model)
    simple.setUFactor(2.0)
    simple.setSolarHeatGainCoefficient(0.9)
    opening.setConstruction(construction(simple))
    Standard.stub(:build, standard) do
      result = @runner.run_check(:check_envelope_conductance, 'Envelope', '90.1-2013')
      refute_equal(:execution_error, result.status, result.execution_error)
      relative_flag = result.flags.find { |flag| flag.message.start_with?('SHGC of') }
      assert_equal(:warning, relative_flag.severity)
      assert_includes(relative_flag.message, 'typical value')
      strict = QAQC::QAQCRunner.new(model: @model, comparison_mode: :strict)
      result = strict.run_check(:check_envelope_conductance, 'Envelope', '90.1-2013')
      strict_flag = result.flags.find { |flag| flag.message.start_with?('SHGC of') }
      assert_equal(:error, strict_flag.severity)
      assert_includes(strict_flag.message, 'expected value')
      assert_includes(result.reference_basis, 'strict matching, 0.1% tolerance')
      simple.setSolarHeatGainCoefficient(0.50049)
      result = strict.run_check(:check_envelope_conductance, 'Envelope', '90.1-2013')
      refute(result.flags.any? { |flag| flag.message.start_with?('SHGC of') })
      simple.setSolarHeatGainCoefficient(0.50051)
      result = strict.run_check(:check_envelope_conductance, 'Envelope', '90.1-2013')
      flag = result.flags.find { |finding| finding.message.start_with?('SHGC of') }
      assert_equal(:error, flag.severity)
      assert_includes(flag.message, '0.50051')
    end
  end

  def test_no_windows_does_not_request_window_references
    set_climate
    room = space
    room.setSpaceType(OpenStudio::Model::SpaceType.new(@model))
    @model.getBuilding.setDefaultConstructionSet(default_constructions(simple_window))
    standard = Standard.build('90.1-2019')
    standard.stub(:standards_data, -> { raise 'window reference requested' }) do
      Standard.stub(:build, standard) do
        # The opaque reference lookup uses standards_data, so use a separate lookup stub.
        standard.stub(:model_find_climate_zone_set, 'ClimateZone 3') do
          standard.stub(:space_type_get_construction_properties, { 'assembly_maximum_u_value' => 1.0 }) do
            result = envelope_check
            refute(result.flags.any? { |flag| flag.message.include?('Window') })
          end
        end
      end
    end
  end

  def test_effective_building_space_and_surface_constructions_and_space_without_type
    set_climate
    building_glazing = simple_window(4.0)
    space_glazing = simple_window(6.0)
    direct_glazing = simple_window(8.0)
    @model.getBuilding.setDefaultConstructionSet(default_constructions(building_glazing))
    first = space
    second = space
    third = space
    second.setDefaultConstructionSet(default_constructions(space_glazing))
    window(first)
    window(second)
    window(third).setConstruction(direct_glazing)

    before = @model.to_s
    result = envelope_check
    assert_equal(before, @model.to_s)
    window_flags = result.flags.select { |flag| flag.message.start_with?('U value of') }
    assert_equal([building_glazing, space_glazing, direct_glazing].map { |c| c.name.to_s }.sort,
                 window_flags.map(&:object_name).sort)
    refute(result.flags.any? { |flag| flag.message.include?('no effective construction') || flag.message.include?('Not setup') })
  end

  def test_window_references_follow_vintage_and_opening_type
    set_climate
    room = space
    glazing = simple_window(7.0)
    @model.getBuilding.setDefaultConstructionSet(default_constructions(glazing))
    opening = window(room)
    fixed = envelope_check.flags.find { |flag| flag.message.start_with?('U value of') && flag.object_name == glazing.name.to_s }
    assert_in_delta(0.42, fixed.expected_value, 0.00001)
    opening.setSubSurfaceType('OperableWindow')
    operable = envelope_check.flags.find { |flag| flag.message.start_with?('U value of') && flag.object_name == glazing.name.to_s }
    assert_in_delta(0.54, operable.expected_value, 0.00001)

    missing_frame = envelope_check('90.1-2013').flags.find { |flag| flag.message.include?('framing category') }
    assert_equal(:info, missing_frame.severity)
    assert_includes(missing_frame.fix, 'construction classification')
    glazing.standardsInformation.setFenestrationFrameType('Metal Framing')
    metal = envelope_check('90.1-2013').flags.find { |flag| flag.message.start_with?('U value of') && flag.object_name == glazing.name.to_s }
    assert_in_delta(0.6, metal.expected_value, 0.00001)
    opening.setSubSurfaceType('FixedWindow')
    metal_fixed = envelope_check('90.1-2013').flags.find { |flag| flag.message.start_with?('U value of') && flag.object_name == glazing.name.to_s }
    assert_in_delta(0.5, metal_fixed.expected_value, 0.00001)
    opening.setSubSurfaceType('OperableWindow')
    metal_2016 = envelope_check('90.1-2016').flags.find { |flag| flag.message.start_with?('U value of') && flag.object_name == glazing.name.to_s }
    assert_in_delta(0.6, metal_2016.expected_value, 0.00001)
    unknown_storefront = envelope_check('90.1-2007').flags.find { |flag| flag.message.include?('framing category') }
    refute_nil(unknown_storefront)
    glazing.standardsInformation.setFenestrationType('Curtain Wall')
    curtain = envelope_check('90.1-2007').flags.find { |flag| flag.message.start_with?('U value of') && flag.object_name == glazing.name.to_s }
    assert_in_delta(0.6, curtain.expected_value, 0.00001)
    glazing.standardsInformation.setFenestrationFrameType('Non-Metal Framing')
    nonmetal = envelope_check('90.1-2007').flags.find { |flag| flag.message.start_with?('U value of') && flag.object_name == glazing.name.to_s }
    assert_in_delta(0.65, nonmetal.expected_value, 0.00001)
    nonmetal_2010 = envelope_check('90.1-2010').flags.find { |flag| flag.message.start_with?('U value of') && flag.object_name == glazing.name.to_s }
    assert_in_delta(0.65, nonmetal_2010.expected_value, 0.00001)
  end

  def test_effective_space_type_and_story_defaults_are_respected
    set_climate
    @model.getBuilding.setDefaultConstructionSet(default_constructions(simple_window(4.0)))
    type_glazing = simple_window(6.0)
    story_glazing = simple_window(8.0)
    type = OpenStudio::Model::SpaceType.new(@model)
    type.setDefaultConstructionSet(default_constructions(type_glazing))
    story = OpenStudio::Model::BuildingStory.new(@model)
    story.setDefaultConstructionSet(default_constructions(story_glazing))
    first = space
    first.setSpaceType(type)
    second = space
    second.setBuildingStory(story)
    window(first)
    window(second)
    flags = envelope_check.flags.select { |flag| flag.message.start_with?('U value of') }
    assert_equal([type_glazing, story_glazing].map { |c| c.name.to_s }.sort, flags.map(&:object_name).sort)
  end

  def test_reference_applicability_and_missing_data_are_not_fabricated
    set_climate
    room = space
    glazing = simple_window
    @model.getBuilding.setDefaultConstructionSet(default_constructions(glazing))
    opening = window(room)
    old_vintage = envelope_check('90.1-2004')
    assert(old_vintage.flags.any? { |flag| flag.message.include?('orientation or projection-factor') })
    refute(old_vintage.flags.any? { |flag| flag.object_name == glazing.name.to_s && flag.message.start_with?('U value of') })

    opening.setMultiplier(10)
    oversized = envelope_check
    flag = oversized.flags.find { |finding| finding.message.include?('window-to-wall ratio') }
    assert_equal(:info, flag.severity)
    assert_includes(flag.fix, 'applicable reference record')
    refute(oversized.flags.any? { |finding| finding.object_name == glazing.name.to_s && finding.message.start_with?('U value of') })
  end

  def test_missing_effective_construction_reports_actual_surface
    set_climate
    room = space
    opening = window(room)
    result = envelope_check
    flag = result.flags.find { |finding| finding.object_name == opening.name.to_s }
    assert_equal(:error, flag.severity)
    assert_includes(flag.message, 'no effective construction')
    assert_includes(flag.message, room.name.to_s)
    assert_includes(flag.fix, 'default construction set')
  end

  def test_missing_climate_zone_does_not_abort_the_check
    room = space
    @model.getBuilding.setDefaultConstructionSet(default_constructions(simple_window))
    window(room)
    result = envelope_check
    assert(result.flags.any? { |flag| flag.message.include?('climate-zone reference is unavailable') })
  end

  def test_massless_surfaces_and_inherited_internal_mass
    room = space
    insulation = OpenStudio::Model::MasslessOpaqueMaterial.new(@model)
    room.surfaces.each { |surface| surface.setConstruction(construction(insulation)) }
    flag = check(:check_thermal_mass).flags.first
    assert_equal(:info, flag.severity)
    assert_includes(flag.message, 'massless')
    type = OpenStudio::Model::SpaceType.new(@model)
    room.setSpaceType(type)
    definition = OpenStudio::Model::InternalMassDefinition.new(@model)
    definition.setSurfaceArea(10.0)
    definition.setConstruction(construction(opaque_mass))
    mass = OpenStudio::Model::InternalMass.new(definition)
    mass.setSpaceType(type)
    assert_empty(check(:check_thermal_mass).flags)
    mass.setMultiplier(0.0)
    assert_includes(check(:check_thermal_mass).flags.first.message, 'No explicit heat-storage')
  end

  def test_mass_presence_does_not_hide_unassessed_constructions
    room = space
    room.surfaces.first.setConstruction(construction(opaque_mass))
    flags = check(:check_thermal_mass).flags
    assert_equal(1, flags.size)
    assert_includes(flags.first.message, 'some constructions')
  end

  def test_bridging_marker_is_evidence_not_proof_and_absence_is_advisory
    building = @model.getBuilding
    flag = check(:check_thermal_bridging).flags.first
    assert_equal(:info, flag.severity)
    assert_includes(flag.message, 'may be included')
    building.additionalProperties.setFeature('psi_quality', 'good')
    flag = check(:check_thermal_bridging).flags.first
    assert_equal(:info, flag.severity)
    assert_includes(flag.message, 'verify actual treatment')
  end
end
