require_relative '../../helpers/minitest_helper'

class TestSite < Minitest::Test
  def setup
    @qaqc = OpenstudioStandards::QAQC
    @weather = OpenstudioStandards::Weather
    @weather_file_path = @weather.get_standards_weather_file_path('USA_MD_Baltimore-Washington.Intl.AP.724060_TMY3.epw')
  end

  # builds a model with weather file, site info, design days, climate zone, water mains
  # temperature, and ground temperatures all set from the .epw/.stat file, then points the QAQC
  # module at it (as QAQCRunner does via #sync_context!)
  def build_model
    model = OpenStudio::Model::Model.new
    model.getBuilding.setName('Test Building')
    @weather.model_set_building_location(model, weather_file_path: @weather_file_path)
    @qaqc.instance_variable_set(:@model, model)
    @qaqc.instance_variable_set(:@error_backtrace, false)
    model
  end

  def flags_from(check_elem)
    check_elem.flags.map(&:to_s)
  end

  def test_check_site_location_matches_weather_file_passes_when_consistent
    build_model
    check_elem = @qaqc.check_site_location_matches_weather_file('Site')
    assert_empty(flags_from(check_elem))
  end

  def test_check_site_location_matches_weather_file_flags_latitude_mismatch
    model = build_model
    model.getSite.setLatitude(0.0)
    flags = flags_from(@qaqc.check_site_location_matches_weather_file('Site'))
    assert(flags.any? { |f| f.include?('latitude') })
  end

  def test_check_site_location_matches_weather_file_flags_missing_weather_file
    model = OpenStudio::Model::Model.new
    model.getBuilding.setName('Test Building')
    @qaqc.instance_variable_set(:@model, model)
    @qaqc.instance_variable_set(:@error_backtrace, false)
    flags = flags_from(@qaqc.check_site_location_matches_weather_file('Site'))
    assert_equal(1, flags.size)
    assert(flags.first.include?('[WARNING]'))
  end

  def test_check_design_day_weather_file_alignment_passes_when_consistent
    build_model
    check_elem = @qaqc.check_design_day_weather_file_alignment('Site')
    assert_empty(flags_from(check_elem))
  end

  def test_check_design_day_weather_file_alignment_flags_mismatched_design_day
    model = build_model
    model.getDesignDays.each do |dd|
      dd.setMaximumDryBulbTemperature(50.0) if dd.dayType == 'WinterDesignDay'
    end
    flags = flags_from(@qaqc.check_design_day_weather_file_alignment('Site'))
    assert(flags.any? { |f| f.include?('Winter design day') })
  end

  def test_check_design_day_weather_file_alignment_flags_missing_design_days
    model = OpenStudio::Model::Model.new
    model.getBuilding.setName('Test Building')
    @qaqc.instance_variable_set(:@model, model)
    @qaqc.instance_variable_set(:@error_backtrace, false)
    flags = flags_from(@qaqc.check_design_day_weather_file_alignment('Site'))
    assert_equal(1, flags.size)
    assert(flags.first.include?('[ERROR]'))
  end

  def test_check_climate_zone_matches_weather_file_passes_when_consistent
    build_model
    check_elem = @qaqc.check_climate_zone_matches_weather_file('Site')
    assert_empty(flags_from(check_elem))
  end

  def test_check_climate_zone_matches_weather_file_flags_mismatch
    model = build_model
    @weather.model_set_climate_zone(model, 'ASHRAE 169-2013-2A')
    result = @qaqc.check_climate_zone_matches_weather_file('Site')
    flags = flags_from(result)
    assert_equal(1, flags.size)
    assert_equal(:error, result.flags.first.severity)
    assert(flags.first.include?('ASHRAE 169-2013-2A'))
    assert(flags.first.include?('ASHRAE 169-2013-4A'))
  end

  def test_check_climate_zone_matches_weather_file_flags_unassigned_climate_zone
    model = build_model
    model.getClimateZones.clear
    result = @qaqc.check_climate_zone_matches_weather_file('Site')
    flags = flags_from(result)
    assert_equal(1, flags.size)
    assert_equal(:warning, result.flags.first.severity)
    assert(flags.first.include?('has not been defined'))
  end

  def test_check_climate_zone_matches_weather_file_reports_unavailable_weather_zone
    build_model
    @weather.stub(:model_get_climate_zone_from_weather_file, '') do
      result = @qaqc.check_climate_zone_matches_weather_file('Site')
      assert_equal(1, result.flags.size)
      assert_equal(:info, result.flags.first.severity)
    end
  end

  def test_check_weather_file_anomalies_passes_for_clean_weather_file
    build_model
    # Baltimore has a couple of real, moderate hour-to-hour dry-bulb swings that exceed the
    # default delta_std_dev_threshold (see test_check_weather_file_anomalies_flags_real_dry_bulb_jump);
    # generous thresholds here confirm there are no missing/out-of-range/stuck-sensor/more-extreme
    # issues
    check_elem = @qaqc.check_weather_file_anomalies('Site', delta_std_dev_threshold: 100.0, std_dev_threshold: 100.0)
    assert_empty(flags_from(check_elem))
  end

  def test_check_weather_file_anomalies_flags_real_dry_bulb_jump
    build_model
    # at the default threshold, Baltimore's real moderate hour-to-hour swings are (as intended)
    # surfaced as jumps
    flags = flags_from(@qaqc.check_weather_file_anomalies('Site'))
    assert_equal(1, flags.size)
    assert(flags.first.include?('Dry Bulb Temperature'))
    assert(flags.first.include?('sudden hour-to-hour jumps'))
  end

  def test_check_weather_file_anomalies_flags_injected_dry_bulb_jump
    require 'tmpdir'
    require 'fileutils'

    Dir.mktmpdir do |tmp_dir|
      corrupted_epw = File.join(tmp_dir, 'corrupted.epw')
      lines = File.readlines(@weather_file_path)
      # EPW data rows start after the 8-line header; Dry Bulb Temperature is field index 6
      fields = lines[108].split(',')
      fields[6] = (fields[6].to_f + 30.0).to_s
      lines[108] = fields.join(',')
      File.write(corrupted_epw, lines.join)

      model = OpenStudio::Model::Model.new
      model.getBuilding.setName('Test Building')
      @weather.model_set_weather_file(model, OpenStudio::EpwFile.new(corrupted_epw))
      @qaqc.instance_variable_set(:@model, model)
      @qaqc.instance_variable_set(:@error_backtrace, false)

      flags = flags_from(@qaqc.check_weather_file_anomalies('Site'))
      assert_equal(1, flags.size)
      assert(flags.first.include?('Dry Bulb Temperature'))
      assert(flags.first.include?('sudden hour-to-hour jumps'))
    end
  end

  def test_seasonal_outlier_run_descriptions_groups_consecutive_hours
    seasonal_outliers = [
      { index: 100, value: -5.0, z_score: -4.2 },
      { index: 101, value: -6.2, z_score: -5.3 },
      { index: 102, value: -4.0, z_score: -4.1 },
      { index: 200, value: 30.0, z_score: 4.5 }
    ]
    descriptions = @qaqc.seasonal_outlier_run_descriptions(seasonal_outliers)
    assert_equal(2, descriptions.size)
    assert_equal('-6.2 C at hours 100-102 (z-score -5.3)', descriptions[0])
    assert_equal('30.0 C at hour 200 (z-score 4.5)', descriptions[1])
  end

  def test_epw_file_get_annual_anomalies_detects_stuck_values
    # USA_IL_Chicago-OHare.Intl.AP.725300_TMY3.epw has known runs of >= 24 unchanging hourly
    # Atmospheric Station Pressure readings, a real (if benign) TMY3 data characteristic
    chicago_epw_path = @weather.get_standards_weather_file_path('USA_IL_Chicago-OHare.Intl.AP.725300_TMY3.epw')
    epw_file = OpenStudio::EpwFile.new(chicago_epw_path)

    anomalies = @weather.epw_file_get_annual_anomalies(epw_file)
    assert(anomalies.key?('Atmospheric Station Pressure'))
    refute_empty(anomalies['Atmospheric Station Pressure'][:stuck_runs])

    # raising the minimum stuck run length well above the known run lengths suppresses that flag;
    # also neutralize the dry-bulb jump/dip/seasonal checks (Chicago has its own real hour-to-hour
    # swings, unrelated to this test's focus) with generous thresholds to confirm a fully empty
    # result
    anomalies = @weather.epw_file_get_annual_anomalies(epw_file, stuck_value_hours: 1_000_000, delta_std_dev_threshold: 100.0, std_dev_threshold: 100.0)
    assert_empty(anomalies)
  end

  def test_check_water_mains_temperature_passes_when_set_from_weather_file
    build_model
    check_elem = @qaqc.check_water_mains_temperature('Site')
    assert_empty(flags_from(check_elem))
  end

  def test_check_water_mains_temperature_flags_schedule_method_without_schedule
    model = build_model
    model.getSiteWaterMainsTemperature.setCalculationMethod('Schedule')
    flags = flags_from(@qaqc.check_water_mains_temperature('Site'))
    assert_equal(1, flags.size)
    assert(flags.first.include?('[ERROR]'))
  end

  def test_check_water_mains_temperature_flags_correlation_method_without_values
    model = OpenStudio::Model::Model.new
    model.getBuilding.setName('Test Building')
    model.getSiteWaterMainsTemperature.setCalculationMethod('Correlation')
    @qaqc.instance_variable_set(:@model, model)
    @qaqc.instance_variable_set(:@error_backtrace, false)
    flags = flags_from(@qaqc.check_water_mains_temperature('Site'))
    assert_equal(1, flags.size)
    assert(flags.first.include?('[ERROR]'))
  end

  def test_check_ground_temperatures_set_passes_when_set_from_weather_file
    build_model
    check_elem = @qaqc.check_ground_temperatures_set('Site')
    assert_empty(flags_from(check_elem))
  end

  def test_check_ground_temperatures_set_flags_untouched_defaults
    model = OpenStudio::Model::Model.new
    model.getBuilding.setName('Test Building')
    @qaqc.instance_variable_set(:@model, model)
    @qaqc.instance_variable_set(:@error_backtrace, false)
    flags = flags_from(@qaqc.check_ground_temperatures_set('Site'))
    assert_equal(1, flags.size)
    assert(flags.first.include?('[WARNING]'))
  end
end
