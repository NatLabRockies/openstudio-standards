require_relative '../helpers/minitest_helper'

# Part of the ASHRAE 90.1 Appendix G Performance Rating Method (PRM) baseline automation implementation test suite
# Check the fan power curve of the System 11 (single zone VAV) baseline fan, 90.1-2019 Table G3.1.3.15.
class AppendixGPRMTests < Minitest::Test
  SZ_VAV_PRM_COEFFICIENTS = [0.0013, 0.1470, 0.9506, -0.0998].freeze

  def fan_power_coefficients(fan)
    return [fan.fanPowerCoefficient1.get, fan.fanPowerCoefficient2.get, fan.fanPowerCoefficient3.get, fan.fanPowerCoefficient4.get]
  end

  def test_single_zone_vav_90_1_prm_fan_control_type
    model = OpenStudio::Model::Model.new
    fan = OpenStudio::Model::FanVariableVolume.new(model)
    assert(OpenstudioStandards::HVAC.fan_variable_volume_set_control_type(fan, control_type: 'Single Zone VAV 90.1 PRM'))

    fan_power_coefficients(fan).zip(SZ_VAV_PRM_COEFFICIENTS).each do |actual, expected|
      assert_in_delta(expected, actual, 1e-9, 'Unexpected fan power coefficient for Single Zone VAV 90.1 PRM.')
    end
    assert_equal('Fraction', fan.fanPowerMinimumFlowRateInputMethod)
    assert_in_delta(0.0, fan.fanPowerMinimumFlowFraction, 1e-9)
  end

  def test_single_zone_vav_fan_control_type_by_standard
    assert_equal('Single Zone VAV 90.1 PRM', Standard.build('90.1-PRM-2019').air_loop_hvac_single_zone_vav_fan_control_type)
    # Other standards keep the original single zone VAV curve
    assert_equal('Single Zone VAV', Standard.build('90.1-2019').air_loop_hvac_single_zone_vav_fan_control_type)
  end
end
