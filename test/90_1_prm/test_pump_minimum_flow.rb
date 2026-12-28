require_relative '../helpers/minitest_helper'
require 'minitest/mock'

# Tests the pumping control (curve and minimum flow) applied to baseline plant loops.
# 90.1-2019 Appendix G (G3.1.3.5, G3.1.3.10) requires a minimum flow of 25% of design flow for hot-water pumps,
# VSD secondary chilled-water pumps and the VSD building distribution pump of purchased chilled water.
# Earlier editions (e.g. 90.1-2013) have no minimum flow requirement.
class TestPumpMinimumFlow < Minitest::Test
  # coefficient 2 of the part load curve identifies the control type
  RIDING_CURVE_COEFF2 = 3.2485
  VSD_NO_RESET_COEFF2 = 0.5726
  CONSTANT_FLOW_COEFF2 = 1.0

  def setup
    @prm2019 = Standard.build('90.1-PRM-2019')
    @prm2013 = Standard.build('90.1-2013')
  end

  def add_variable_speed_pump(model, node)
    pump = OpenStudio::Model::PumpVariableSpeed.new(model)
    pump.setRatedFlowRate(0.01)
    pump.addToNode(node)
    return pump
  end

  # Chilled water loop with a chiller (or purchased chilled water) of the given capacity,
  # a supply (primary) pump and optionally a demand (secondary) pump
  def create_chw_loop(model, tons, district: false, secondary: true)
    loop = OpenStudio::Model::PlantLoop.new(model)
    loop.sizingPlant.setLoopType('Cooling')
    capacity_w = OpenStudio.convert(tons, 'ton', 'W').get
    if district
      dist = OpenStudio::Model::DistrictCooling.new(model)
      dist.setNominalCapacity(capacity_w)
      loop.addSupplyBranchForComponent(dist)
    else
      chiller = OpenStudio::Model::ChillerElectricEIR.new(model, OpenStudio::Model::CurveBiquadratic.new(model), OpenStudio::Model::CurveBiquadratic.new(model), OpenStudio::Model::CurveQuadratic.new(model))
      chiller.setReferenceCapacity(capacity_w)
      loop.addSupplyBranchForComponent(chiller)
    end
    primary = add_variable_speed_pump(model, loop.supplyInletNode)
    secondary_pump = secondary ? add_variable_speed_pump(model, loop.demandInletNode) : nil
    return loop, primary, secondary_pump
  end

  def create_hw_loop(model)
    loop = OpenStudio::Model::PlantLoop.new(model)
    loop.sizingPlant.setLoopType('Heating')
    pump = add_variable_speed_pump(model, loop.supplyInletNode)
    return loop, pump
  end

  def assert_pump(pump, coeff2, min_fraction, msg)
    assert_in_delta(coeff2, pump.coefficient2ofthePartLoadPerformanceCurve, 0.001, "#{msg}: pump curve")
    assert_in_delta(min_fraction, pump.designMinimumFlowRateFraction, 0.001, "#{msg}: minimum flow fraction")
  end

  def test_helper_sets_minimum_flow_fraction
    model = OpenStudio::Model::Model.new
    pump = OpenStudio::Model::PumpVariableSpeed.new(model)
    assert(OpenstudioStandards::HVAC.pump_variable_speed_set_minimum_flow_fraction(pump, 0.25))
    assert_in_delta(0.25, pump.designMinimumFlowRateFraction, 0.001)

    headered = OpenStudio::Model::HeaderedPumpsVariableSpeed.new(model)
    assert(OpenstudioStandards::HVAC.pump_variable_speed_set_minimum_flow_fraction(headered, 0.25))
    assert_in_delta(0.25, headered.minimumFlowRateFraction, 0.001)
  end

  def test_hot_water_pump_minimum_flow
    # Same result above and below 120,000 ft2 for minimum flow, curve changes (120,000 ft2 or more is VSD)
    { 119_999.0 => RIDING_CURVE_COEFF2, 120_000.0 => VSD_NO_RESET_COEFF2 }.each do |area_ft2, coeff2|
      area_m2 = OpenStudio.convert(area_ft2, 'ft^2', 'm^2').get
      OpenstudioStandards::HVAC.stub(:plant_loop_total_floor_area_served, area_m2) do
        model = OpenStudio::Model::Model.new
        loop, pump = create_hw_loop(model)
        @prm2019.plant_loop_apply_prm_baseline_hot_water_pumping_type(loop)
        assert_pump(pump, coeff2, 0.25, "2019 HW #{area_ft2} ft2")

        model = OpenStudio::Model::Model.new
        loop, pump = create_hw_loop(model)
        @prm2013.plant_loop_apply_prm_baseline_hot_water_pumping_type(loop)
        assert_pump(pump, coeff2, 0.0, "2013 HW #{area_ft2} ft2")
      end
    end
  end

  def test_secondary_chilled_water_pump_minimum_flow
    # 300 tons or more: VSD, minimum flow in 2019. Less than 300 tons: riding the curve, no minimum flow.
    { 299.0 => [RIDING_CURVE_COEFF2, 0.0], 300.0 => [VSD_NO_RESET_COEFF2, 0.25], 500.0 => [VSD_NO_RESET_COEFF2, 0.25] }.each do |tons, (coeff2, min_2019)|
      model = OpenStudio::Model::Model.new
      loop, primary, secondary = create_chw_loop(model, tons)
      @prm2019.plant_loop_apply_prm_baseline_chilled_water_pumping_type(loop)
      assert_pump(primary, CONSTANT_FLOW_COEFF2, 0.0, "2019 CHW #{tons} tons primary")
      assert_pump(secondary, coeff2, min_2019, "2019 CHW #{tons} tons secondary")

      model = OpenStudio::Model::Model.new
      loop, primary, secondary = create_chw_loop(model, tons)
      @prm2013.plant_loop_apply_prm_baseline_chilled_water_pumping_type(loop)
      assert_pump(primary, CONSTANT_FLOW_COEFF2, 0.0, "2013 CHW #{tons} tons primary")
      assert_pump(secondary, coeff2, 0.0, "2013 CHW #{tons} tons secondary")
    end
  end

  def test_purchased_chilled_water_pump
    # 2019: always VSD with a 25% minimum flow, whatever the capacity
    [100.0, 300.0, 500.0].each do |tons|
      model = OpenStudio::Model::Model.new
      loop, pump, = create_chw_loop(model, tons, district: true, secondary: false)
      @prm2019.plant_loop_apply_prm_baseline_chilled_water_pumping_type(loop)
      assert_pump(pump, VSD_NO_RESET_COEFF2, 0.25, "2019 purchased CHW #{tons} tons")
    end

    # 2013: no minimum flow, curve depends on capacity
    { 100.0 => RIDING_CURVE_COEFF2, 300.0 => VSD_NO_RESET_COEFF2 }.each do |tons, coeff2|
      model = OpenStudio::Model::Model.new
      loop, pump, = create_chw_loop(model, tons, district: true, secondary: false)
      @prm2013.plant_loop_apply_prm_baseline_chilled_water_pumping_type(loop)
      assert_pump(pump, coeff2, 0.0, "2013 purchased CHW #{tons} tons")
    end
  end
end
