require_relative '../helpers/minitest_helper'
require_relative './prm_check'
require_relative './prm_test_model_generator'
# Part of the ASHRAE 90.1 Appendix G Performance Rating Method (PRM) baseline automation implementation test suite
# @author Doug Maddox (PNNL), Jeremy Lerond (PNNL), and Yunyang Ye (PNNL)
class AppendixGPRMTests < Minitest::Test
  def test_infiltration
    model_hash = prm_test_helper('infiltration', require_prototype = true, require_baseline = true, require_proposed = true)
    check_infiltration(model_hash['prototype'], model_hash['baseline'], 'baseline')
    check_infiltration(model_hash['prototype'], model_hash['proposed'], 'proposed')
  end

  # Build a model with two adjacent 10 m x 10 m x 3 m conditioned spaces.
  # Each space gets one infiltration object using the requested calculation method.
  #
  # @param methods [Array<String>] infiltration calculation method for each of the two spaces
  # @return [OpenStudio::Model::Model] OpenStudio model object
  def create_two_space_infiltration_model(methods)
    model = OpenStudio::Model::Model.new
    methods.each_with_index do |method, i|
      origin = i * 10.0
      floor_print = OpenStudio::Point3dVector.new
      [[origin, 0.0], [origin + 10.0, 0.0], [origin + 10.0, 10.0], [origin, 10.0]].reverse_each do |x, y|
        floor_print << OpenStudio::Point3d.new(x, y, 0.0)
      end
      space = OpenStudio::Model::Space.fromFloorPrint(floor_print, 3.0, model).get
      space.setName("Space #{i + 1}")
      space.additionalProperties.setFeature('space_conditioning_category', 'NonResConditioned')
      infil = OpenStudio::Model::SpaceInfiltrationDesignFlowRate.new(model)
      case method
        when 'Flow/Area' then infil.setFlowperSpaceFloorArea(0.001)
        when 'Flow/ExteriorWallArea' then infil.setFlowperExteriorWallArea(0.001)
        when 'AirChanges/Hour' then infil.setAirChangesperHour(0.5)
      end
      infil.setSpace(space)
    end
    return model
  end

  # A model that consistently uses Flow/Area keeps that method.
  def test_infiltration_method_flow_per_area_is_preserved
    std = Standard.build('90.1-PRM-2019')
    model = create_two_space_infiltration_model(['Flow/Area', 'Flow/Area'])
    assert_equal('Flow/Area', std.model_get_infiltration_method(model))

    std.model_apply_standard_infiltration(model)
    model.getSpaces.each do |space|
      assert_equal(1, space.spaceInfiltrationDesignFlowRates.size)
      infil = space.spaceInfiltrationDesignFlowRates[0]
      assert(infil.flowperSpaceFloorArea.is_initialized, "#{space.name} should use per floor area infiltration.")
      assert(infil.flowperExteriorWallArea.empty?, "#{space.name} should not use per exterior wall area infiltration.")
    end
  end

  # Inconsistent methods across spaces are resolved to per exterior wall area.
  def test_infiltration_method_mixed_uses_exterior_wall_area
    std = Standard.build('90.1-PRM-2019')
    model = create_two_space_infiltration_model(['Flow/Area', 'Flow/ExteriorWallArea'])
    assert_equal('Flow/ExteriorWallArea', std.model_get_infiltration_method(model))

    std.model_apply_standard_infiltration(model)
    model.getSpaces.each do |space|
      infil = space.spaceInfiltrationDesignFlowRates[0]
      assert(infil.flowperExteriorWallArea.is_initialized, "#{space.name} should use per exterior wall area infiltration.")
      assert(infil.flowperSpaceFloorArea.empty?, "#{space.name} should not use per floor area infiltration.")
    end
  end

  # Methods other than Flow/Area and Flow/ExteriorWallArea are converted to per exterior wall area.
  def test_infiltration_method_air_changes_uses_exterior_wall_area
    std = Standard.build('90.1-PRM-2019')
    model = create_two_space_infiltration_model(['AirChanges/Hour', 'AirChanges/Hour'])
    std.model_apply_standard_infiltration(model)
    model.getSpaces.each do |space|
      assert(space.spaceInfiltrationDesignFlowRates[0].flowperExteriorWallArea.is_initialized, "#{space.name} should use per exterior wall area infiltration.")
    end
  end

  # Create the proposed model of a two space model for a given building user data and return the
  # initial (user model) and final (proposed model) I75Pa in cfm/ft2 of building envelope.
  #
  # @param user_building [Hash, nil] building user data, no building user data if nil
  # @return [Array<Double>] I75Pa of the user model and I75Pa of the proposed model
  def proposed_model_i75pa(user_building)
    std = Standard.build('90.1-PRM-2019')
    std.standards_data['userdata_building'] = [user_building] unless user_building.nil?
    model = create_two_space_infiltration_model(['Flow/ExteriorWallArea', 'Flow/ExteriorWallArea'])
    model.getBuilding.setName('Test Building')
    space_type = OpenStudio::Model::SpaceType.new(model)
    space_type.setStandardsSpaceType('office - enclosed')
    model.getSpaces.each { |space| space.setSpaceType(space_type) }
    proposed_model = std.model_create_prm_proposed_building(model)

    i75pa = lambda do |m|
      envelope_area_m2 = OpenstudioStandards::Geometry.model_get_envelope_area(m)
      OpenStudio.convert(std.model_current_building_envelope_infiltration_at_75pa(m, envelope_area_m2), 'm^3/s*m^2', 'cfm/ft^2').get
    end
    return i75pa.call(model), i75pa.call(proposed_model)
  end

  # Whole-building air leakage testing completed: the measured rate of the user model is kept.
  def test_proposed_infiltration_tested_uses_user_model_rate
    user_i75pa, proposed_i75pa = proposed_model_i75pa({ 'name' => 'Test Building', 'infiltration_modeled_from_field_verification_results' => true, 'air_barrier_verification' => true })
    assert_in_delta(user_i75pa, proposed_i75pa, 0.001)
    refute_in_delta(0.6, proposed_i75pa, 0.01, 'The user model rate should not be replaced by 0.6 cfm/ft2.')
  end

  # Air barrier verification per Section 5.9.1.2: 0.6 cfm/ft2.
  def test_proposed_infiltration_air_barrier_verification_uses_0_6
    _, proposed_i75pa = proposed_model_i75pa({ 'name' => 'Test Building', 'air_barrier_verification' => true })
    assert_in_delta(0.6, proposed_i75pa, 0.001)
  end

  # Neither testing nor verification: the baseline rate is used.
  def test_proposed_infiltration_default_uses_baseline_rate
    _, proposed_i75pa = proposed_model_i75pa({ 'name' => 'Test Building' })
    assert_in_delta(Standard.build('90.1-PRM-2019').prm_building_envelope_infiltration_rate, proposed_i75pa, 0.001)
  end

  # Without building user data the user model infiltration is left as is.
  def test_proposed_infiltration_without_user_data_is_unchanged
    user_i75pa, proposed_i75pa = proposed_model_i75pa(nil)
    assert_in_delta(user_i75pa, proposed_i75pa, 0.001)
  end
end
