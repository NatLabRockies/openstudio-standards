require_relative '../helpers/minitest_helper'

# Unit tests of the PRM baseline condenser water loop temperatures and
# cooling tower controls per G3.1.3.11 and Table G3.1.3.11
class AppendixGPRMTests < Minitest::Test
  # Create a condenser water loop, apply the PRM condenser water temperatures
  # and return the cooling tower and the condenser water setpoint manager
  #
  # @param template [String] standard template
  # @param climate_zone [String] ASHRAE climate zone value, e.g. '4A', nil for none
  # @param design_days [Hash] summer design day names and wet-bulb temperatures (F)
  # @return [Array] cooling tower and setpoint manager
  def prm_cw_loop_for(template, climate_zone, design_days)
    model = OpenStudio::Model::Model.new
    model.getClimateZones.setClimateZone('ASHRAE', climate_zone) unless climate_zone.nil?
    design_days.each do |name, wb_f|
      dd = OpenStudio::Model::DesignDay.new(model)
      dd.setName(name)
      dd.setDayType('SummerDesignDay')
      dd.setHumidityConditionType('Wetbulb')
      dd.setWetBulbOrDewPointAtMaximumDryBulb(OpenStudio.convert(wb_f, 'F', 'C').get)
    end
    cw_loop = OpenstudioStandards::HVAC.model_add_cw_loop(model,
                                                          cooling_tower_type: 'Open Cooling Tower',
                                                          cooling_tower_fan_type: 'Propeller or Axial',
                                                          cooling_tower_capacity_control: 'Variable Speed Fan',
                                                          number_of_cells_per_tower: 1,
                                                          number_cooling_towers: 1)
    std = Standard.build(template)
    assert(std.plant_loop_apply_prm_baseline_condenser_water_temperatures(cw_loop))

    tower = model.getCoolingTowerVariableSpeeds[0]
    spm = cw_loop.supplyOutletNode.setpointManagers.map(&:to_SetpointManagerFollowOutdoorAirTemperature).find(&:is_initialized).get
    return [tower, spm]
  end

  def c_to_f(temperature_c)
    return OpenStudio.convert(temperature_c, 'C', 'F').get
  end

  def test_condenser_water_float_down_temperature_by_climate_zone
    design_days = { 'Ann Clg .4% Condns WB=>MDB' => 75.0 }
    expected = { '5B' => 65, '5C' => 65, '6B' => 65, '8' => 65,
                 '0B' => 70, '3C' => 70, '4C' => 70, '5A' => 70, '6A' => 70, '7' => 70,
                 '3A' => 75, '4A' => 75,
                 '0A' => 80, '1A' => 80, '2A' => 80 }
    expected.each do |climate_zone, temperature_f|
      _tower, spm = prm_cw_loop_for('90.1-PRM-2019', climate_zone, design_days)
      assert_in_delta(temperature_f, c_to_f(spm.minimumSetpointTemperature), 0.01, "Wrong leaving condenser water temperature for climate zone #{climate_zone}")
    end

    # Unknown climate zone defaults to 70F
    _tower, spm = prm_cw_loop_for('90.1-PRM-2019', nil, design_days)
    assert_in_delta(70.0, c_to_f(spm.minimumSetpointTemperature), 0.01)

    # Pre-2016 PRM keeps 70F
    _tower, spm = prm_cw_loop_for('90.1-2013', '2A', design_days)
    assert_in_delta(70.0, c_to_f(spm.minimumSetpointTemperature), 0.01)
  end

  def test_condenser_water_design_conditions
    # 0.4% WB=>MDB design day is used even if other design days are present
    design_days = { 'Ann Clg .4% Condns WB=>MDB' => 75.0, 'Ann Clg 1% Condns WB=>MDB' => 76.0, 'Ann Clg 2% Condns WB=>MDB' => 72.0 }
    tower, spm = prm_cw_loop_for('90.1-PRM-2019', '4C', design_days)
    approach_r = 25.72 - (0.24 * 75.0)
    assert_equal('CoolToolsCrossFlow', tower.modelType.get)
    assert_in_delta(75.0, c_to_f(tower.designInletAirWetBulbTemperature.get), 0.01)
    assert_in_delta(approach_r, tower.designApproachTemperature.get * 1.8, 0.01)
    assert_in_delta(10.0, tower.designRangeTemperature.get * 1.8, 0.01)
    assert_in_delta(75.0 + approach_r, c_to_f(spm.maximumSetpointTemperature), 0.01)

    # Without a 0.4% design day, the worst case of the other WB=>MDB design days is used
    design_days = { 'Ann Clg 1% Condns WB=>MDB' => 74.0, 'Ann Clg 2% Condns WB=>MDB' => 72.0 }
    tower, _spm = prm_cw_loop_for('90.1-PRM-2019', '4C', design_days)
    assert_in_delta(74.0, c_to_f(tower.designInletAirWetBulbTemperature.get), 0.01)

    # Approach is evaluated with the design wet-bulb limited to 55F
    design_days = { 'Ann Clg .4% Condns WB=>MDB' => 50.0 }
    tower, _spm = prm_cw_loop_for('90.1-PRM-2019', '5B', design_days)
    assert_in_delta(25.72 - (0.24 * 55.0), tower.designApproachTemperature.get * 1.8, 0.01)
  end
end
