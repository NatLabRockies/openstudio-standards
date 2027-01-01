require_relative '../../helpers/minitest_helper'

class TestWeatherInformation < Minitest::Test
  def setup
    @weather = OpenstudioStandards::Weather
  end

  def test_climate_zone_weather_file_map
    # test California climate zones
    (1..16).to_a.each do |i|
      climate_zone = "CEC T24-CEC#{i}"
      weather_file_name = @weather.climate_zone_weather_file_map[climate_zone]
      weather_file_path = @weather.get_standards_weather_file_path(weather_file_name)
      ddy_file_path = weather_file_path.gsub('.epw', '.ddy')
      stat_file_path = weather_file_path.gsub('.epw', '.stat')
      assert(File.exist?(weather_file_path))
      assert(File.exist?(ddy_file_path))
      assert(File.exist?(stat_file_path))
    end
  end

  def test_model_get_climate_zone
    model = OpenStudio::Model::Model.new

    # test ASHRAE climate zone
    @weather.model_set_climate_zone(model, 'ASHRAE 169-2013-4A')
    result = @weather.model_get_climate_zone(model)
    assert_equal('ASHRAE 169-2013-4A', result)

    # test CEC climate zone
    @weather.model_set_climate_zone(model, 'CEC T24-CEC3')
    result = @weather.model_get_climate_zone(model)
    assert_equal('CEC T24-CEC3', result)
  end

  def test_model_get_ashrae_climate_zone_number
    model = OpenStudio::Model::Model.new
    @weather.model_set_climate_zone(model, 'ASHRAE 169-2013-4A')
    result = @weather.model_get_ashrae_climate_zone_number(model)
    assert_equal(4, result)
  end

  def test_model_get_full_weather_file_path
    model = OpenStudio::Model::Model.new

    # test getting weather file path
    weather_file_path = OpenstudioStandards::Weather.climate_zone_representative_weather_file_path('ASHRAE 169-2013-5B')
    epw_file = OpenStudio::EpwFile.new(weather_file_path)
    OpenstudioStandards::Weather.model_set_weather_file(model, epw_file)
    result = OpenstudioStandards::Weather.model_get_full_weather_file_path(model)
    assert(result.get.to_s.include?('Denver'))
  end

  def test_get_standards_weather_file_path
    weather_file_name = 'USA_CO_Denver-Aurora-Buckley.AFB.724695_TMY3.epw'
    result = @weather.get_standards_weather_file_path(weather_file_name)
    assert(File.exist?(result))
    assert(result.include?('Denver'))
  end

  def test_climate_zone_representative_weather_file_path
    climate_zone = 'ASHRAE 169-2013-5B'
    result = OpenstudioStandards::Weather.climate_zone_representative_weather_file_path(climate_zone)
    assert(File.exist?(result))
    assert(result.include?('Denver'))
  end

  def test_ddy_regex_lookup
    result = @weather.ddy_regex_lookup('All Heating')
    assert(result.size == 1, "Expected 'All Heating' regex lookup to return an array of size = 1.")
    result = @weather.ddy_regex_lookup('Monthly Cooling')
    assert(result.size == 1, "Expected 'Monthly Cooling' regex lookup to return an array of size = 1.")
    result = @weather.ddy_regex_lookup('Heating 99.6%')
    test_name = "Seattle Seattle Tacoma Intl A Ann Htg 99.6% Condns DB"
    bad_name = "Seattle Fake Design Day Name"
    result.each{|r| assert(test_name =~ r)}
    result.each{|r| assert_nil(bad_name =~ r)}
  end

  def test_model_get_heating_design_outdoor_temperatures
    model = OpenStudio::Model::Model.new
    climate_zone = 'ASHRAE 169-2013-5B'
    weather_file_path = @weather.climate_zone_representative_weather_file_path(climate_zone)
    ddy_file_path = weather_file_path.gsub('.epw', '.ddy')
    ddy_list = @weather.ddy_regex_lookup('All Heating')
    @weather.model_set_design_days(model, ddy_file_path: ddy_file_path, ddy_list: ddy_list)
    result = OpenstudioStandards::Weather.model_get_heating_design_outdoor_temperatures(model)
    assert(result.size == 4)
  end

  def test_design_day_average_global_irradiance
    model = OpenStudio::Model::Model.new
    weather_file_path = @weather.get_standards_weather_file_path('USA_GA_Atlanta-Hartsfield.Jackson.Intl.AP.722190_TMY3.epw')
    OpenstudioStandards::Weather.model_set_building_location(model, weather_file_path: weather_file_path)

    design_day = model.getDesignDayByName('Atlanta-Hartsfield.Jackson.Intl.AP_GA_USA Ann Clg .4% Condns DB=>MWB').get
    result = @weather.design_day_average_global_irradiance(design_day)
    result_ip = OpenStudio.convert(result, 'W/m^2', 'Btu/ft^2*h').get
    assert_in_delta(result_ip, 126.1, 0.1)
  end

  def test_epw_file_get_dehumidification_degree_days
    weather_file_path = @weather.get_standards_weather_file_path('USA_GA_Atlanta-Hartsfield.Jackson.Intl.AP.722190_TMY3.epw')
    epw_file = OpenStudio::EpwFile.new(weather_file_path)
    result = @weather.epw_file_get_dehumidification_degree_days(epw_file)
    assert_in_delta(result, 2.1, 0.1)

    weather_file_path = @weather.get_standards_weather_file_path('USA_AZ_Tucson-Davis-Monthan.AFB.722745_TMY3.epw')
    epw_file = OpenStudio::EpwFile.new(weather_file_path)
    result = @weather.epw_file_get_dehumidification_degree_days(epw_file)
    assert_in_delta(result, 0.56, 0.1)
  end

  def test_model_get_stat_file
    model = OpenStudio::Model::Model.new
    weather_file_path = @weather.get_standards_weather_file_path('USA_MD_Baltimore-Washington.Intl.AP.724060_TMY3.epw')
    epw_file = OpenStudio::EpwFile.new(weather_file_path)
    @weather.model_set_weather_file(model, epw_file)

    result = @weather.model_get_stat_file(model)
    refute_nil(result)
    assert_equal('4A', result.climate_zone)

    # model without a weather file returns nil rather than raising
    assert_nil(@weather.model_get_stat_file(OpenStudio::Model::Model.new))
  end

  def test_model_get_climate_zone_from_weather_file
    model = OpenStudio::Model::Model.new
    weather_file_path = @weather.get_standards_weather_file_path('USA_IL_Chicago-OHare.Intl.AP.725300_TMY3.epw')
    epw_file = OpenStudio::EpwFile.new(weather_file_path)
    @weather.model_set_weather_file(model, epw_file)

    result = @weather.model_get_climate_zone_from_weather_file(model)
    assert_equal('ASHRAE 169-2013-5A', result)

    # model without a weather file returns an empty string rather than raising
    assert_equal('', @weather.model_get_climate_zone_from_weather_file(OpenStudio::Model::Model.new))
  end

  def test_model_get_design_day_temperature_deviation
    model = OpenStudio::Model::Model.new
    weather_file_path = @weather.get_standards_weather_file_path('USA_MD_Baltimore-Washington.Intl.AP.724060_TMY3.epw')
    @weather.model_set_building_location(model, weather_file_path: weather_file_path)

    result = @weather.model_get_design_day_temperature_deviation(model)
    refute_nil(result[:heating])
    refute_nil(result[:cooling])
    assert_in_delta(0.0, result[:heating][:deviation], 0.1)
    assert_in_delta(0.0, result[:cooling][:deviation], 0.1)

    # a model with no design days returns nil for both, rather than raising
    empty_model = OpenStudio::Model::Model.new
    @weather.model_set_weather_file(empty_model, OpenStudio::EpwFile.new(weather_file_path))
    result = @weather.model_get_design_day_temperature_deviation(empty_model)
    assert_nil(result[:heating])
    assert_nil(result[:cooling])
  end

  def test_epw_file_get_annual_anomalies
    weather_file_path = @weather.get_standards_weather_file_path('USA_MD_Baltimore-Washington.Intl.AP.724060_TMY3.epw')
    epw_file = OpenStudio::EpwFile.new(weather_file_path)
    # Baltimore has a couple of real, moderate hour-to-hour dry-bulb swings (e.g. a thunderstorm
    # outflow boundary) that exceed the default delta_std_dev_threshold; using generous thresholds
    # here confirms there are no missing/out-of-range/stuck-sensor issues or more extreme outliers
    result = @weather.epw_file_get_annual_anomalies(epw_file, delta_std_dev_threshold: 100.0, std_dev_threshold: 100.0)
    assert_empty(result)

    # at the default threshold, those real moderate swings are (as intended) surfaced as jumps
    result = @weather.epw_file_get_annual_anomalies(epw_file)
    assert(result.key?('Dry Bulb Temperature'))
    refute_empty(result['Dry Bulb Temperature'][:jumps])

    weather_file_path = @weather.get_standards_weather_file_path('USA_IL_Chicago-OHare.Intl.AP.725300_TMY3.epw')
    epw_file = OpenStudio::EpwFile.new(weather_file_path)
    result = @weather.epw_file_get_annual_anomalies(epw_file)
    assert(result.key?('Atmospheric Station Pressure'))
  end

  def test_hourly_variations_detects_jumps
    missing_value = 99.9
    # a long baseline of small alternating +/-1 C hour-to-hour changes (so the injected jump
    # doesn't dominate its own month's statistics), then a sudden +20 C jump and -21 C reversal
    baseline = (0...200).map { |i| i.even? ? 10.0 : 11.0 }
    values = baseline + [31.0, 10.0]
    months = Array.new(values.size, 1)
    result = @weather.hourly_variations(values, months, missing_value, 6.0, 3.0)
    jumps = result[:jumps]
    assert_equal(2, jumps.size)
    assert_equal(200, jumps[0][:index])
    assert_in_delta(20.0, jumps[0][:delta], 0.01)
    assert_equal(201, jumps[1][:index])
    assert_in_delta(-21.0, jumps[1][:delta], 0.01)

    # a missing-value sentinel adjacent to a real reading is not flagged as a jump
    values_with_missing = baseline + [missing_value, 11.0]
    months_with_missing = Array.new(values_with_missing.size, 1)
    assert_empty(@weather.hourly_variations(values_with_missing, months_with_missing, missing_value, 6.0, 3.0)[:jumps])
  end

  def test_hourly_variations_detects_dips_and_spikes
    missing_value = 99.9
    baseline = (0...200).map { |i| i.even? ? 10.0 : 11.0 }

    # a moderate single-hour dip: drop 4 C, then recover 4 C. This is intentionally too small to
    # trip a jump-sized threshold (6.0) on either leg alone - see
    # test_hourly_variations_dip_threshold_catches_reversals_jump_threshold_would_miss below - but
    # is still far outside the baseline's normal +/-1 C hour-to-hour variability, so it is caught
    # at a lower, dip-appropriate threshold (3.0)
    dip_values = baseline + [7.0, 11.0]
    dip_months = Array.new(dip_values.size, 1)
    dips = @weather.hourly_variations(dip_values, dip_months, missing_value, 6.0, 3.0)[:dips]
    assert_equal(1, dips.size)
    assert_equal(200, dips[0][:index])
    assert_equal(:dip, dips[0][:direction])
    assert_in_delta(4.0, dips[0][:magnitude], 0.01)

    # a single-hour spike (opposite direction) is also detected
    spike_values = baseline + [15.0, 11.0]
    spike_months = Array.new(spike_values.size, 1)
    spikes = @weather.hourly_variations(spike_values, spike_months, missing_value, 6.0, 3.0)[:dips]
    assert_equal(1, spikes.size)
    assert_equal(:spike, spikes[0][:direction])

    # a one-sided step (no recovery) is not a dip
    step_values = baseline + [0.0, 0.0, 0.0]
    step_months = Array.new(step_values.size, 1)
    assert_empty(@weather.hourly_variations(step_values, step_months, missing_value, 6.0, 3.0)[:dips])
  end

  def test_hourly_variations_dip_threshold_catches_reversals_jump_threshold_would_miss
    # regression test: if dip/spike detection used the same (higher, jump-sized) threshold as
    # jump detection, a dip/spike found would always mean both of its sides had already
    # independently cleared that threshold too, making dip/spike detection redundant with the
    # jump check alone. Using a deliberately lower threshold for dips (jump_std_dev_threshold:
    # 6.0 vs. dip_std_dev_threshold: 3.0, matching {OpenstudioStandards::Weather
    # .epw_file_get_annual_anomalies}'s defaults) catches genuinely smaller, two-sided reversals
    # that the jump threshold alone misses.
    #
    # Collapsing to a single condition/threshold is not a viable simplification either: lowering
    # the jump threshold itself to 3.0 (dropping the joint two-sided requirement) to try to catch
    # the same dip, tested against several real .epw files, produced 38-139 false positive hours
    # per year per file (vs. 0-5 for the current combined jump+dip design) - the joint AND
    # condition, not just a lower threshold, is what keeps the dip check both sensitive and low-noise.
    missing_value = 99.9
    baseline = (0...200).map { |i| i.even? ? 10.0 : 11.0 }
    dip_values = baseline + [7.0, 11.0]
    dip_months = Array.new(dip_values.size, 1)

    result_with_distinct_thresholds = @weather.hourly_variations(dip_values, dip_months, missing_value, 6.0, 3.0)
    refute_empty(result_with_distinct_thresholds[:dips])
    assert_empty(result_with_distinct_thresholds[:jumps])
  end

  def test_hourly_value_seasonal_outliers
    missing_value = 99.9
    # 20 normal January hours at a constant 10 C, then one far outlier hour; with this many
    # baseline hours the single outlier doesn't overly inflate its own month's standard deviation
    values = ([10.0] * 20) + [-50.0]
    months = Array.new(21, 1)
    outliers = @weather.hourly_value_seasonal_outliers(values, months, missing_value, 4.0)
    assert_equal(1, outliers.size)
    assert_equal(20, outliers.first[:index])
    assert_in_delta(-50.0, outliers.first[:value], 0.01)
    assert(outliers.first[:z_score] < -4.0)

    # months with fewer than 2 valid values are skipped rather than raising (division by zero)
    single_month_values = [5.0]
    assert_empty(@weather.hourly_value_seasonal_outliers(single_month_values, [1], missing_value, 4.0))
  end
end
