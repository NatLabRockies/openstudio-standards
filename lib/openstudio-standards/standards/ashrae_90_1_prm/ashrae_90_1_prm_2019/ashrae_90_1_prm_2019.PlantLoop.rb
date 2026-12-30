class ASHRAE901PRM2019 < ASHRAE901PRM
  # @!group PlantLoop

  # Minimum flow of the baseline variable-speed pumps, as a fraction of design flow.
  # 90.1-2019 G3.1.3.5 requires hot-water pumps with a minimum of 25% of design flow, G3.1.3.10 requires
  # VSD secondary chilled-water pumps (300 tons or more) and the VSD building distribution pump of
  # purchased chilled water to have a minimum of 25% of design flow.
  #
  # @return [Double] minimum flow fraction
  def plant_loop_prm_pump_minimum_flow_fraction
    return 0.25
  end
end
