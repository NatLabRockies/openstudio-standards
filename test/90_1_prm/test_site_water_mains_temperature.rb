require_relative '../helpers/minitest_helper'
require_relative './prm_check'
require_relative './prm_test_model_generator'
# Part of the ASHRAE 90.1 Appendix G Performance Rating Method (PRM) baseline automation implementation test suite
class AppendixGPRMTests < Minitest::Test
  # The user model defines a SiteWaterMainsTemperature object: it is kept in the proposed and baseline models
  def test_site_water_mains_temperature_user_defined
    model_hash = prm_test_helper('site_water_mains_temperature_user_defined', require_prototype = true, require_baseline = true, require_proposed = true)
    check_site_water_mains_temperature(model_hash['prototype'].values.first, model_hash['proposed'].values.first, model_hash['baseline'].values.first, true)
  end

  # The user model has no SiteWaterMainsTemperature object: it is set from the climate zone stat file
  def test_site_water_mains_temperature_missing
    model_hash = prm_test_helper('site_water_mains_temperature_missing', require_prototype = true, require_baseline = true, require_proposed = true)
    check_site_water_mains_temperature(model_hash['prototype'].values.first, model_hash['proposed'].values.first, model_hash['baseline'].values.first, false)
  end
end
