# Module to apply QAQC checks to a model
module OpenstudioStandards
  module QAQC
    # @!group Site

    # Check that the model Site object (latitude, longitude, elevation, time zone) is consistent
    # with the assigned .epw weather file's header information.
    #
    # @note This is a data-consistency check, not a standards-compliance check: it flags when the
    #   .epw weather file was changed without re-syncing the Site object (or vice versa), which
    #   can happen if {OpenstudioStandards::Weather.model_set_weather_file} and
    #   {OpenstudioStandards::Weather.model_set_site_information} are not called together.
    # @param category [String] category to bin this check into
    # @param lat_lon_tolerance [Double] allowed deviation in degrees latitude/longitude
    # @param elevation_tolerance [Double] allowed deviation in meters elevation
    # @param time_zone_tolerance [Double] allowed deviation in hours time zone offset
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_site_location_matches_weather_file(category, lat_lon_tolerance: 0.1, elevation_tolerance: 50.0, time_zone_tolerance: 0.01, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Site Location vs. Weather File'
      result.category = category
      result.description = "Check that the model's Site object latitude, longitude, elevation, and time zone are consistent with the assigned .epw weather file."

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      check_method = 'check_site_location_matches_weather_file'

      begin
        full_epw_path = OpenstudioStandards::Weather.model_get_full_weather_file_path(@model)
        if full_epw_path.is_initialized
          epw_file = OpenStudio::EpwFile.new(full_epw_path.get)
          site = @model.getSite

          if (site.latitude - epw_file.latitude).abs > lat_lon_tolerance
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Site latitude #{site.latitude.round(2)} does not match weather file latitude #{epw_file.latitude.round(2)}.",
              object_type: 'Site',
              object_name: site.name.to_s,
              check_method: check_method,
              actual_value: site.latitude,
              expected_value: epw_file.latitude,
              fix: 'Verify the intended site latitude and weather station; use model_set_building_location to align them when the selected weather file is appropriate.'
            )
          end

          if (site.longitude - epw_file.longitude).abs > lat_lon_tolerance
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Site longitude #{site.longitude.round(2)} does not match weather file longitude #{epw_file.longitude.round(2)}.",
              object_type: 'Site',
              object_name: site.name.to_s,
              check_method: check_method,
              actual_value: site.longitude,
              expected_value: epw_file.longitude,
              fix: 'Verify the intended site longitude and weather station; use model_set_building_location to align them when the selected weather file is appropriate.'
            )
          end

          if (site.elevation - epw_file.elevation).abs > elevation_tolerance
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Site elevation #{site.elevation.round(1)} m does not match weather file elevation #{epw_file.elevation.round(1)} m.",
              object_type: 'Site',
              object_name: site.name.to_s,
              check_method: check_method,
              actual_value: site.elevation,
              expected_value: epw_file.elevation,
              fix: 'Verify site elevation and the weather station\'s elevation; correct the site or choose appropriate weather data without compromising required temporal matching.'
            )
          end

          if (site.timeZone - epw_file.timeZone).abs > time_zone_tolerance
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Site time zone #{site.timeZone} does not match weather file time zone #{epw_file.timeZone}.",
              object_type: 'Site',
              object_name: site.name.to_s,
              check_method: check_method,
              actual_value: site.timeZone,
              expected_value: epw_file.timeZone,
              fix: 'Verify the site\'s time-zone offset and weather-file time convention; correct the site time zone or select appropriate weather data.'
            )
          end
        else
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :warning,
            message: 'The model does not have an assigned weather file; cannot validate Site location against it.',
            object_type: 'Site',
            object_name: @model.getSite.name.to_s,
            check_method: check_method,
            fix: 'Assign weather data appropriate to the site and simulation period using model_set_building_location in the weather module.'
          )
        end
      rescue StandardError => e
        result.fail!(e)

        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end

    # Check that the model's heating and cooling design day dry-bulb temperatures are consistent
    # with the ASHRAE design temperatures parsed from the weather file's own .stat file.
    #
    # @note This is a data-consistency check, not a standards-compliance check: the ASHRAE design
    #   values it compares against originate from ANSI/ASHRAE Standard 169, but the check validates
    #   that the model's design days were derived from the same station/climate as the assigned
    #   .epw file, not that the design values meet a particular standard's requirements.
    # @param category [String] category to bin this check into
    # @param max_temp_deviation [Double] allowed deviation in degrees Celsius between the model's
    #   design day dry-bulb temperature and the .stat file's ASHRAE design temperature
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_design_day_weather_file_alignment(category, max_temp_deviation: 2.0, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Design Day Weather File Alignment'
      result.category = category
      result.description = "Check that the model's heating and cooling design day dry-bulb temperatures are consistent with the ASHRAE design temperatures in the weather file's .stat file."

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      check_method = 'check_design_day_weather_file_alignment'

      begin
        if @model.getDesignDays.empty?
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :error,
            message: 'The model does not have any design days.',
            object_type: 'Model',
            object_name: @model.getBuilding.name.to_s,
            check_method: check_method,
            fix: 'Import the heating and cooling design days associated with the selected weather file using model_set_design_days in the weather module.'
          )
        else
          stat_file = OpenstudioStandards::Weather.model_get_stat_file(@model)
          if stat_file.nil?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :info,
              message: "Could not find the .stat file associated with the model's weather file; skipping design day alignment check.",
              object_type: 'Model',
              object_name: @model.getBuilding.name.to_s,
              check_method: check_method,
              fix: 'Restore or generate the .stat file associated with the selected weather file before checking design-day alignment.'
            )
          else
            deviations = OpenstudioStandards::Weather.model_get_design_day_temperature_deviation(@model, stat_file: stat_file)

            if deviations[:heating].nil?
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: 'The model does not have a winter design day to compare against the weather file.',
                object_type: 'Model',
                object_name: @model.getBuilding.name.to_s,
                check_method: check_method,
                fix: 'Import an appropriate winter heating design day from the weather file\'s associated .ddy file using model_set_design_days.'
              )
            elsif deviations[:heating][:deviation].abs > max_temp_deviation
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Winter design day dry-bulb temperature of #{deviations[:heating][:model_db].round(1)} C deviates from the weather file's 99.6% heating design temperature of #{deviations[:heating][:stat_file_db].round(1)} C by #{deviations[:heating][:deviation].round(1)} C, more than the #{max_temp_deviation} C tolerance. This may indicate the design day was imported from a different station or climate than the assigned weather file.",
                object_type: 'DesignDay',
                object_name: deviations[:heating][:object_name],
                check_method: check_method,
                actual_value: deviations[:heating][:model_db],
                expected_value: deviations[:heating][:stat_file_db],
                fix: 'Verify the winter design-day station and heating design percentile; replace an incorrectly sourced winter design day with one matching the selected weather data.'
              )
            end

            if deviations[:cooling].nil?
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: 'The model does not have a summer design day to compare against the weather file.',
                object_type: 'Model',
                object_name: @model.getBuilding.name.to_s,
                check_method: check_method,
                fix: 'Import an appropriate summer cooling design day from the weather file\'s associated .ddy file using model_set_design_days.'
              )
            elsif deviations[:cooling][:deviation].abs > max_temp_deviation
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Summer design day dry-bulb temperature of #{deviations[:cooling][:model_db].round(1)} C deviates from the weather file's 0.4% cooling design temperature of #{deviations[:cooling][:stat_file_db].round(1)} C by #{deviations[:cooling][:deviation].round(1)} C, more than the #{max_temp_deviation} C tolerance. This may indicate the design day was imported from a different station or climate than the assigned weather file.",
                object_type: 'DesignDay',
                object_name: deviations[:cooling][:object_name],
                check_method: check_method,
                actual_value: deviations[:cooling][:model_db],
                expected_value: deviations[:cooling][:stat_file_db],
                fix: 'Verify the summer design-day station and cooling design percentile; replace an incorrectly sourced summer design day with one matching the selected weather data.'
              )
            end
          end
        end
      rescue StandardError => e
        result.fail!(e)

        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end

    # Check that the model's assigned ASHRAE climate zone matches the climate zone expected for
    # its weather file, determined directly from the weather data itself.
    #
    # @standards_reference Climate zone definitions and criteria (heating/cooling degree-day
    #   thresholds) are defined in ANSI/ASHRAE Standard 169 and reproduced in ASHRAE 90.1-2013,
    #   Normative Appendix B (e.g. Table B1-4 "International Climate Zone Definitions"); this check
    #   derives the expected climate zone from the weather file's own data (instead of a
    #   user-supplied list of allowed weather files and climate zones) and validates the model's
    #   assigned climate zone string against that same table of definitions.
    # @note A confirmed mismatch is an error. An unassigned model climate zone is a warning;
    #   an unavailable weather-derived climate zone is informational.
    # @param category [String] category to bin this check into
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_climate_zone_matches_weather_file(category, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Climate Zone vs. Weather File'
      result.category = category
      result.description = "Check that the model's assigned ASHRAE climate zone matches the climate zone expected for its weather file."

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      check_method = 'check_climate_zone_matches_weather_file'

      begin
        model_climate_zone = OpenstudioStandards::Weather.model_get_climate_zone(@model)
        expected_climate_zone = OpenstudioStandards::Weather.model_get_climate_zone_from_weather_file(@model)

        if expected_climate_zone.empty?
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: "Could not determine the expected climate zone from the model's weather file; skipping climate zone comparison.",
            object_type: 'ClimateZone',
            object_name: @model.getBuilding.name.to_s,
            check_method: check_method,
            fix: 'Assign a valid weather file and obtain its ASHRAE climate-zone information before comparing it with the model climate zone.'
          )
        elsif model_climate_zone.empty?
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :warning,
            message: "The model's ASHRAE climate zone has not been defined. Based on the weather file, the expected climate zone is #{expected_climate_zone}.",
            object_type: 'ClimateZone',
            object_name: @model.getBuilding.name.to_s,
            check_method: check_method,
            expected_value: expected_climate_zone,
            fix: 'Determine the site\'s ASHRAE climate zone using Standard 169, then set it with model_set_climate_zone in the weather module.'
          )
        elsif model_climate_zone != expected_climate_zone
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :error,
            message: "The model's ASHRAE climate zone is #{model_climate_zone}, but the weather file indicates a climate zone of #{expected_climate_zone}.",
            object_type: 'ClimateZone',
            object_name: @model.getBuilding.name.to_s,
            check_method: check_method,
            actual_value: model_climate_zone,
            expected_value: expected_climate_zone,
            fix: 'Verify the site\'s Standard 169 climate zone and the assigned weather station; correct the weather file or set the appropriate model climate zone with model_set_climate_zone.'
          )
        end
      rescue StandardError => e
        result.fail!(e)

        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end

    # Check the model's assigned .epw weather file for data-quality anomalies: missing-value
    # sentinels, physically implausible values, suspiciously long runs of an unchanging value
    # ("stuck sensor"), and (Dry Bulb Temperature only) sudden hour-to-hour jumps, single-hour
    # dips/spikes, or statistical outliers relative to the month they occur in.
    #
    # @note This is a weather data quality check, not a standards-compliance check; anomalies in
    #   the weather file don't necessarily invalidate the model, but should be reviewed since they
    #   can skew annual simulation results.
    # @param category [String] category to bin this check into
    # @param stuck_value_hours [Integer] minimum run length (hours) of an unchanging value for it
    #   to be flagged as a possible stuck sensor
    # @param delta_std_dev_threshold [Double] Dry Bulb Temperature only: minimum number of
    #   standard deviations from its own month's mean hour-to-hour change (both computed directly
    #   from the .epw file's own data) for a single hour-to-hour change to be flagged as a sudden
    #   jump
    # @param dip_std_dev_threshold [Double] Dry Bulb Temperature only: minimum number of standard
    #   deviations from its own month's mean hour-to-hour change required on both sides of a
    #   single hour for it to be flagged as a dip or spike; intentionally lower than
    #   delta_std_dev_threshold so it catches smaller, two-sided reversals that the jump check
    #   alone would miss
    # @param std_dev_threshold [Double] Dry Bulb Temperature only: minimum number of standard
    #   deviations from its own month's mean (both computed directly from the .epw file's own
    #   data) for an hour to be flagged as a seasonal outlier
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_weather_file_anomalies(category, stuck_value_hours: 24, delta_std_dev_threshold: 6.0, dip_std_dev_threshold: 3.0, std_dev_threshold: 4.0, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Weather File Anomalies'
      result.category = category
      result.description = "Check the model's assigned .epw weather file for missing, out-of-range, stuck-sensor, sudden hour-to-hour jump/dip, or seasonal outlier values."

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      check_method = 'check_weather_file_anomalies'

      begin
        full_epw_path = OpenstudioStandards::Weather.model_get_full_weather_file_path(@model)
        if full_epw_path.is_initialized
          epw_file = OpenStudio::EpwFile.new(full_epw_path.get)
          model_epw_name = File.basename(full_epw_path.get.to_s)
          anomalies = OpenstudioStandards::Weather.epw_file_get_annual_anomalies(
            epw_file,
            stuck_value_hours: stuck_value_hours,
            delta_std_dev_threshold: delta_std_dev_threshold,
            dip_std_dev_threshold: dip_std_dev_threshold,
            std_dev_threshold: std_dev_threshold
          )

          anomalies.each do |field_name, anomaly|
            messages = []
            messages << "#{anomaly[:missing_count]} missing values" if anomaly[:missing_count].positive?
            messages << "#{anomaly[:out_of_range_count]} out-of-range values (e.g. hour indices #{anomaly[:out_of_range_samples].join(', ')})" if anomaly[:out_of_range_count].positive?
            unless anomaly[:stuck_runs].empty?
              stuck_descriptions = anomaly[:stuck_runs].map { |run| "#{run[:length]} consecutive hours of #{run[:value]} starting at hour #{run[:start_index]}" }
              messages << "unchanging values for #{stuck_descriptions.join('; ')}"
            end
            unless anomaly[:jumps].nil? || anomaly[:jumps].empty?
              jump_descriptions = anomaly[:jumps].map { |jump| "#{jump[:delta].round(1)} C at hour #{jump[:index]} (#{jump[:value_before].round(1)} to #{jump[:value_after].round(1)}, z-score #{jump[:z_score].round(1)})" }
              messages << "sudden hour-to-hour jumps of #{jump_descriptions.join('; ')}"
            end
            unless anomaly[:dips].nil? || anomaly[:dips].empty?
              dip_descriptions = anomaly[:dips].map { |dip| "a #{dip[:magnitude].round(1)} C #{dip[:direction]} at hour #{dip[:index]} (#{dip[:neighbor_before].round(1)}, #{dip[:value].round(1)}, #{dip[:neighbor_after].round(1)}, z-score #{dip[:z_score].round(1)})" }
              messages << "single-hour dips/spikes: #{dip_descriptions.join('; ')}"
            end
            unless anomaly[:seasonal_outliers].nil? || anomaly[:seasonal_outliers].empty?
              outlier_descriptions = OpenstudioStandards::QAQC.seasonal_outlier_run_descriptions(anomaly[:seasonal_outliers])
              messages << "statistical outliers for the time of year: #{outlier_descriptions.join('; ')}"
            end

            next if messages.empty?

            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "#{field_name} in #{model_epw_name} has #{messages.join('; ')}.",
              object_type: 'WeatherFile',
              object_name: model_epw_name,
              check_method: check_method,
              fix: 'Review the reported weather field and anomalous records in a weather visualization tool such as epwvis; correct isolated records using defensible interpolation or replace extensively corrupted weather data.'
            )
          end
        else
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :warning,
            message: 'The model does not have an assigned weather file; cannot check it for anomalies.',
            object_type: 'WeatherFile',
            object_name: @model.getBuilding.name.to_s,
            check_method: check_method,
            fix: 'Assign an accessible weather file appropriate to the site and simulation period before checking weather-record anomalies.'
          )
        end
      rescue StandardError => e
        result.fail!(e)

        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end

    # Groups consecutive-hour seasonal outliers (as returned in the :seasonal_outliers array from
    # {OpenstudioStandards::Weather.epw_file_get_annual_anomalies}) into contiguous runs and
    # builds one human-readable description per run, so a single multi-hour excursion produces one
    # summary line instead of one line per flagged hour. Excluded from method counts as an internal
    # utility.
    #
    # @param seasonal_outliers [Array<Hash>] :seasonal_outliers array, sorted by :index, with
    #   :index, :value, and :z_score keys
    # @return [Array<String>] one description per contiguous run, e.g.
    #   "-6.2 C at hours 6340-6346 (z-score -5.3)"
    def self.seasonal_outlier_run_descriptions(seasonal_outliers)
      runs = []
      seasonal_outliers.each do |outlier|
        if runs.empty? || outlier[:index] != runs.last[:end_index] + 1
          runs << { start_index: outlier[:index], end_index: outlier[:index], peak_value: outlier[:value], peak_z_score: outlier[:z_score] }
        else
          run = runs.last
          run[:end_index] = outlier[:index]
          if outlier[:z_score].abs > run[:peak_z_score].abs
            run[:peak_value] = outlier[:value]
            run[:peak_z_score] = outlier[:z_score]
          end
        end
      end

      return runs.map do |run|
        hour_range = run[:start_index] == run[:end_index] ? "hour #{run[:start_index]}" : "hours #{run[:start_index]}-#{run[:end_index]}"
        "#{run[:peak_value].round(1)} C at #{hour_range} (z-score #{run[:peak_z_score].round(1)})"
      end
    end

    # Check that the model's SiteWaterMainsTemperature object is set and, when using the
    # Correlation calculation method, consistent with the mean and seasonal variation in outdoor
    # dry-bulb temperature from the weather file's .stat file.
    #
    # @note This is a modeling best-practice check, not a standards-compliance check: there is no
    #   specific standard provision requiring a particular water mains temperature calculation
    #   method, but an unset or inconsistent water mains temperature is a common modeling error.
    # @param category [String] category to bin this check into
    # @param max_temp_deviation [Double] allowed deviation in degrees Celsius between the model's
    #   water mains temperature correlation inputs and the .stat file's derived values
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_water_mains_temperature(category, max_temp_deviation: 2.0, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Water Mains Temperature'
      result.category = category
      result.description = "Check that the model's site water mains temperature is set and consistent with the weather file."

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      check_method = 'check_water_mains_temperature'

      begin
        water_mains = @model.getSiteWaterMainsTemperature
        case water_mains.calculationMethod
        when 'Schedule'
          unless water_mains.temperatureSchedule.is_initialized
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :error,
              message: "Site water mains temperature calculation method is 'Schedule', but no schedule has been assigned.",
              object_type: 'SiteWaterMainsTemperature',
              object_name: 'Site Water Mains Temperature',
              check_method: check_method,
              fix: 'Assign a valid water-mains temperature schedule, or intentionally switch to the correlation method and populate its required inputs.'
            )
          end
        when 'Correlation'
          if !water_mains.annualAverageOutdoorAirTemperature.is_initialized || !water_mains.maximumDifferenceInMonthlyAverageOutdoorAirTemperatures.is_initialized
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :error,
              message: "Site water mains temperature calculation method is 'Correlation', but the annual average or maximum monthly difference outdoor air temperature has not been set.",
              object_type: 'SiteWaterMainsTemperature',
              object_name: 'Site Water Mains Temperature',
              check_method: check_method,
              fix: 'Populate both annual-average outdoor temperature and maximum monthly-average temperature difference for the water-mains correlation using model_set_site_water_mains_temperature.'
            )
          else
            stat_file = OpenstudioStandards::Weather.model_get_stat_file(@model)
            if !stat_file.nil?
              model_avg = water_mains.annualAverageOutdoorAirTemperature.get
              model_delta = water_mains.maximumDifferenceInMonthlyAverageOutdoorAirTemperatures.get
              if (model_avg - stat_file.mean_dry_bulb).abs > max_temp_deviation
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :warning,
                  message: "Site water mains annual average outdoor air temperature of #{model_avg.round(1)} C deviates from the weather file's mean dry bulb temperature of #{stat_file.mean_dry_bulb.round(1)} C by more than #{max_temp_deviation} C.",
                  object_type: 'SiteWaterMainsTemperature',
                  object_name: 'Site Water Mains Temperature',
                  check_method: check_method,
                  actual_value: model_avg,
                  expected_value: stat_file.mean_dry_bulb,
                  fix: 'Verify the water-mains correlation\'s annual-average outdoor temperature against the selected weather file and update it using model_set_site_water_mains_temperature when appropriate.'
                )
              end
              if (model_delta - stat_file.delta_dry_bulb).abs > max_temp_deviation
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :warning,
                  message: "Site water mains maximum difference in monthly average outdoor air temperature of #{model_delta.round(1)} C deviates from the weather file's value of #{stat_file.delta_dry_bulb.round(1)} C by more than #{max_temp_deviation} C.",
                  object_type: 'SiteWaterMainsTemperature',
                  object_name: 'Site Water Mains Temperature',
                  check_method: check_method,
                  actual_value: model_delta,
                  expected_value: stat_file.delta_dry_bulb,
                  fix: 'Verify the water-mains correlation\'s monthly temperature difference against the selected weather file and update it using model_set_site_water_mains_temperature when appropriate.'
                )
              end
            end
          end
        when 'CorrelationFromWeatherFile'
          # EnergyPlus calculates water mains temperature directly from the weather file at
          # runtime; no model inputs to validate against the .stat file.
        end
      rescue StandardError => e
        result.fail!(e)

        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end

    # Check that the model's ground temperature objects have been set from the weather file or
    # climate zone, rather than left at raw EnergyPlus default values for all 12 months.
    #
    # @note This is a modeling best-practice check, not a standards-compliance check: ground
    #   temperatures left at generic defaults are a common source of unrealistic slab/basement
    #   heat transfer and ground-coupled HVAC equipment performance.
    # @param category [String] category to bin this check into
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_ground_temperatures_set(category, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Ground Temperatures Set'
      result.category = category
      result.description = "Check that the model's ground temperature objects have been set from the weather file or climate zone."

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      check_method = 'check_ground_temperatures_set'

      begin
        months = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December']

        building_surface = @model.getSiteGroundTemperatureBuildingSurface
        fc_factor_method = @model.getSiteGroundTemperatureFCfactorMethod
        shallow = @model.getSiteGroundTemperatureShallow
        deep = @model.getSiteGroundTemperatureDeep

        building_surface_defaulted = months.all? { |month| building_surface.public_send("is#{month}GroundTemperatureDefaulted") }
        fc_factor_method_defaulted = months.all? { |month| fc_factor_method.public_send("is#{month}GroundTemperatureDefaulted") }
        shallow_defaulted = months.all? { |month| shallow.public_send("is#{month}SurfaceGroundTemperatureDefaulted") }
        deep_defaulted = months.all? { |month| deep.public_send("is#{month}DeepGroundTemperatureDefaulted") }

        if building_surface_defaulted && fc_factor_method_defaulted && shallow_defaulted && deep_defaulted
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :warning,
            message: 'No ground temperature object (SiteGroundTemperatureBuildingSurface, SiteGroundTemperatureFCfactorMethod, SiteGroundTemperatureShallow, or SiteGroundTemperatureDeep) has been set; all are left at raw EnergyPlus default values. Consider using OpenstudioStandards::Weather.model_set_ground_temperatures to set values derived from the weather file or climate zone.',
            object_type: 'Site',
            object_name: 'Site Ground Temperatures',
            check_method: check_method,
            fix: 'Use model_set_ground_temperatures in the weather module to populate the ground-temperature objects required by the modeled ground boundary conditions.'
          )
        end
      rescue StandardError => e
        result.fail!(e)

        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end
  end
end
