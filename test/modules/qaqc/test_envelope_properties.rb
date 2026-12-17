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
      assert(result.flags.any? { |flag| flag.message.start_with?('SHGC of') })
    end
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
