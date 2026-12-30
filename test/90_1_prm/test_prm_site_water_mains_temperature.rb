require_relative '../helpers/minitest_helper'

class TestPRMSiteWaterMainsTemperature < Minitest::Test
  def setup
    @prm = Standard.build('90.1-PRM-2019')
    @climate_zone = 'ASHRAE 169-2013-4A'
    @sizing_run_dir = Dir.mktmpdir('prm_swmt')
    @prm.instance_variable_set(:@sizing_run_dir, @sizing_run_dir)
  end

  def teardown
    FileUtils.rm_rf(@sizing_run_dir)
  end

  def mains_objects(model)
    model.getObjectsByType('OS:Site:WaterMainsTemperature'.to_IddObjectType)
  end

  # No object in the user model: set from the stat file of the climate zone weather file
  def test_missing_object_set_from_climate_zone_stat_file
    model = OpenStudio::Model::Model.new
    assert(mains_objects(model).empty?)

    assert_equal(false, @prm.handle_site_water_mains_temperature(model, @climate_zone))

    assert_equal(1, mains_objects(model).size)
    mains = model.getSiteWaterMainsTemperature
    weather_file = OpenstudioStandards::Weather.climate_zone_weather_file_map[@climate_zone]
    stat_path = OpenstudioStandards::Weather.get_standards_weather_file_path(weather_file).sub('.epw', '.stat')
    stat_file = OpenstudioStandards::Weather::StatFile.load(stat_path)
    assert_in_delta(stat_file.mean_dry_bulb, mains.annualAverageOutdoorAirTemperature.get, 0.001)
    assert_in_delta(stat_file.delta_dry_bulb, mains.maximumDifferenceInMonthlyAverageOutdoorAirTemperatures.get, 0.001)
  end

  # An existing object with no inputs is treated as missing
  def test_empty_object_set_from_climate_zone_stat_file
    model = OpenStudio::Model::Model.new
    model.getSiteWaterMainsTemperature
    assert_equal(1, mains_objects(model).size)

    assert_equal(false, @prm.handle_site_water_mains_temperature(model, @climate_zone))
    assert(model.getSiteWaterMainsTemperature.annualAverageOutdoorAirTemperature.is_initialized)
  end

  # User-defined annual inputs are kept as is
  def test_user_annual_inputs_kept
    model = OpenStudio::Model::Model.new
    mains = model.getSiteWaterMainsTemperature
    mains.setAnnualAverageOutdoorAirTemperature(7.5)
    mains.setMaximumDifferenceInMonthlyAverageOutdoorAirTemperatures(20.0)

    assert_equal(true, @prm.handle_site_water_mains_temperature(model, @climate_zone))

    assert_in_delta(7.5, mains.annualAverageOutdoorAirTemperature.get, 0.001)
    assert_in_delta(20.0, mains.maximumDifferenceInMonthlyAverageOutdoorAirTemperatures.get, 0.001)
  end

  # A user-defined temperature schedule is kept as is
  def test_user_schedule_kept
    model = OpenStudio::Model::Model.new
    schedule = OpenStudio::Model::ScheduleConstant.new(model)
    schedule.setValue(12.0)
    mains = model.getSiteWaterMainsTemperature
    assert(mains.setTemperatureSchedule(schedule))

    assert_equal(true, @prm.handle_site_water_mains_temperature(model, @climate_zone))

    assert_equal(schedule.handle.to_s, mains.temperatureSchedule.get.handle.to_s)
    refute(mains.annualAverageOutdoorAirTemperature.is_initialized)
  end
end
