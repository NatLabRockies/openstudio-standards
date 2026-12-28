require_relative '../helpers/minitest_helper'
require_relative 'prm_check'
require_relative 'prm_test_model_generator'
# Part of the ASHRAE 90.1 Appendix G Performance Rating Method (PRM) baseline automation implementation test suite
class AppendixGPRMTests < Minitest::Test
  def test_heated_only_system_zones
    model_hash = prm_test_helper('heated_only_system_zones', require_prototype = false, require_baseline = true)
    check_heated_only_system_zones(model_hash['baseline'])
  end
end
