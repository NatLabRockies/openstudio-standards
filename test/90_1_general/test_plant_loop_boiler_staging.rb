require_relative '../helpers/minitest_helper'

class TestPlantLoopBoilerStaging < Minitest::Test
  def setup
    @standard = Standard.build('90.1-PRM-2019')
    @model = OpenStudio::Model::Model.new
    @plant_loop = OpenStudio::Model::PlantLoop.new(@model)
    @plant_loop.setName('Hot Water Loop')
    @plant_loop.sizingPlant.setLoopType('Heating')
  end

  def add_boiler(name, capacity_w)
    boiler = OpenStudio::Model::BoilerHotWater.new(@model)
    boiler.setName(name)
    boiler.setNominalCapacity(capacity_w)
    @plant_loop.addSupplyBranchForComponent(boiler)
    return boiler
  end

  def test_two_boilers_are_staged
    boiler_2 = add_boiler('Hot Water Loop Boiler 2 of 2', 100_000.0)
    boiler_1 = add_boiler('Hot Water Loop Boiler 1 of 2', 100_000.0)

    assert(@standard.plant_loop_apply_prm_baseline_boiler_staging(@plant_loop))

    assert(@plant_loop.plantEquipmentOperationHeatingLoad.is_initialized)
    scheme = @plant_loop.plantEquipmentOperationHeatingLoad.get
    upper_limits = scheme.loadRangeUpperLimits.to_a
    assert_equal(2, upper_limits.size)
    assert_in_delta(100_000.0, upper_limits[0], 0.01)
    assert_in_delta(scheme.maximumUpperLimit, upper_limits[1], 0.01)

    # First stage: lead boiler only
    assert_equal([boiler_1.name.get], scheme.equipment(upper_limits[0]).map { |e| e.name.get })
    # Second stage: both boilers, lead boiler first
    assert_equal([boiler_1.name.get, boiler_2.name.get], scheme.equipment(upper_limits[1]).map { |e| e.name.get })

    # Re-applying replaces the existing scheme instead of adding a new one
    assert(@standard.plant_loop_apply_prm_baseline_boiler_staging(@plant_loop))
    assert_equal(1, @model.getPlantEquipmentOperationHeatingLoads.size)
  end

  def test_single_boiler_is_not_staged
    add_boiler('Hot Water Loop Boiler', 100_000.0)

    assert(@standard.plant_loop_apply_prm_baseline_boiler_staging(@plant_loop))
    assert(@plant_loop.plantEquipmentOperationHeatingLoad.empty?)
  end

  def test_boilers_without_capacity_are_not_staged
    add_boiler('Hot Water Loop Boiler 1 of 2', 100_000.0)
    boiler_2 = add_boiler('Hot Water Loop Boiler 2 of 2', 100_000.0)
    boiler_2.autosizeNominalCapacity

    refute(@standard.plant_loop_apply_prm_baseline_boiler_staging(@plant_loop))
    assert(@plant_loop.plantEquipmentOperationHeatingLoad.empty?)
  end
end
