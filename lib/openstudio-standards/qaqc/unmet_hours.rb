module OpenstudioStandards
  module QAQC
    # Investigate zones with high occupied unmet heating or cooling time.
    # @note No standard applies. Coincidence with low occupancy or availability
    #   schedules is a diagnostic indicator, not proof of cause. EnergyPlus
    #   occupied unmet-time outputs use the simulation's reporting tolerances.
    # @param category [String] reporting category
    # @param zone_hours [Numeric] minimum occupied unmet hours for a zone and mode
    # @param low_occupancy_fraction [Numeric] maximum fraction of design occupancy considered low
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_unmet_hours_diagnostics(category, zone_hours: 24.0, low_occupancy_fraction: 0.05, name_only: false)
      controls_check(__method__, 'Unmet Hours Zone Diagnostics', category,
                     'Investigate high zone-level occupied unmet hours using timestamped occupancy, thermostat, and mapped equipment availability results.', name_only) do |result|
        controls_validate_number!('zone_hours', zone_hours)
        controls_validate_number!('low_occupancy_fraction', low_occupancy_fraction, maximum: 1.0)
        result.details = { zone_threshold_hours: zone_hours, low_occupancy_fraction: low_occupancy_fraction, intervals: [] }
        unless unmet_sql_matches_model?
          simulation_flag(result, :info, 'The model and runner do not share a connected simulation SQL file; zone unmet-hour diagnostics were not assessed.',
                          fix: 'Attach the same completed simulation SQL file to both the model and the QAQC runner, then rerun the check.')
          next
        end
        periods = @sql.availableEnvPeriods.select do |period|
          type = @sql.environmentType(period)
          type.is_initialized && type.get == OpenStudio::EnvironmentType.new('WeatherRunPeriod')
        end
        if periods.empty?
          simulation_flag(result, :info, 'Weather-run results are unavailable; zone unmet-hour diagnostics were not assessed.',
                          fix: 'Connect results for the intended weather-run period or assess an intentional sizing-only simulation separately.')
          next
        end
        targets = operation_availability_targets
        cache = {}
        @model.getThermalZones.sort.each do |zone|
          next unless zone.numberOfPeople > 0

          ['Heating', 'Cooling'].each do |mode|
            method = mode == 'Heating' ? :thermal_zone_get_annual_occupied_unmet_heating_hours : :thermal_zone_get_annual_occupied_unmet_cooling_hours
            hours = OpenstudioStandards::SqlFile.public_send(method, zone)
            unless hours.is_a?(Numeric) && hours.finite? && hours >= 0
              controls_flag(result, zone, :info, "#{mode} occupied unmet-hour summary is unavailable; this zone and mode were not assessed.",
                            fix: 'Include the EnergyPlus SystemSummary report, rerun the model, and connect the matching simulation SQL before evaluating zone unmet hours.')
              next
            end
            next unless hours > 0 && hours >= zone_hours

            periods.each do |period|
              data = OpenstudioStandards::SqlFile.thermal_zone_get_unmet_temperature_series(zone, mode: mode, period: period)
              if data[:error] || !data.fetch(:missing, []).empty?
                reason = data[:error] || "Missing outputs: #{data[:missing].join(', ')}."
                controls_flag(result, zone, :info, "#{mode} has #{hours.round(2)} occupied unmet hours, but its time-specific results were not assessed in #{period}: #{reason}",
                              actual: hours, expected: zone_hours,
                              fix: 'Call prepare_simulation_outputs before simulation, rerun the model, and connect matching zone timestep temperature, setpoint, occupancy, and occupied unmet-time outputs.')
                next
              end
              profiles = unmet_availability_profiles(zone, targets, cache, period, data)
              if profiles.nil?
                controls_flag(result, zone, :info, "#{mode} equipment availability schedules could not be assessed in #{period}; low-occupancy indicators do not establish HVAC availability.",
                              fix: 'Review serving equipment and availability controls, including unsupported or external controls. Call prepare_simulation_outputs before simulation and connect matching schedule results when applicable.')
              end
              intervals = unmet_hour_intervals(zone, mode, period, data, profiles, low_occupancy_fraction)
              if intervals.empty?
                controls_flag(result, zone, :info, "#{mode} has #{hours.round(2)} occupied unmet hours in the summary, but no occupied unmet-time intervals were found in #{period}.",
                              actual: hours, expected: zone_hours,
                              fix: 'Compare the summary and timestep outputs from the same simulation and weather-run period; investigate any reporting or period mismatch.')
                next
              end
              result.details[:intervals].concat(intervals)
              intervals.group_by { |item| item[:indicator] }.each do |indicator, group|
                duration = group.sum { |item| item[:hours] }
                examples = group.first(3).map { |item| item[:first] }.join(', ')
                controls_flag(result, zone, :warning,
                              "The zone summary reports #{hours.round(2)} occupied unmet #{mode.downcase} hours. In #{period}, #{duration.round(2)} hours occur in timesteps with #{indicator.downcase}; first interval end times: #{examples}.",
                              actual: duration, fix: unmet_indicator_fix(indicator))
              end
            end
          end
        end
      end
    end

    # @api private
    def self.unmet_sql_matches_model?
      model_sql = @model.sqlFile
      return false if @sql.nil? || !@sql.connectionOpen || model_sql.empty? || !model_sql.get.connectionOpen

      model_sql.get.path.to_s == @sql.path.to_s
    end
    private_class_method :unmet_sql_matches_model?

    # @api private
    def self.unmet_availability_profiles(zone, targets, cache, period, data)
      matching = targets.select { |target| target[:zones].any? { |served| served.handle == zone.handle } }
      schedules = matching.flat_map { |target| target[:schedules] }.uniq { |schedule, mode| [schedule.handle.to_s, mode] }
      return nil if schedules.empty?

      schedules.map do |schedule, mode|
        key = [period, schedule.handle.to_s]
        cache[key] = operation_sql_series(period, 'Schedule Value', schedule.nameString) unless cache.key?(key)
        item = cache[key]
        return nil if item.nil? || item[:times] != data[:times] || item[:durations] != data[:durations] ||
                      item[:values].size != data[:times].size || item[:values].any? { |value| !value.finite? }

        [item[:values], mode]
      end
    end
    private_class_method :unmet_availability_profiles

    # @api private
    def self.unmet_hour_intervals(zone, mode, period, data, profiles, low_fraction)
      intervals = []
      current = nil
      data[:times].each_index do |index|
        hours = data[:unmet][index]
        if hours <= 0
          current = nil
          next
        end
        occupancy = data[:occupancy][index]
        low = occupancy > 0 && occupancy <= low_fraction * zone.numberOfPeople
        off = !profiles.nil? && profiles.any? do |values, control|
          control == :off ? values[index] > 0 : values[index] <= 0
        end
        indicator = if low && off
                      'Low occupancy and a mapped unavailable schedule'
                    elsif low
                      'Low occupancy'
                    elsif profiles.nil?
                      'Availability not assessed'
                    elsif off
                      'A mapped unavailable schedule'
                    else
                      'No mapped schedule conflict identified'
                    end
        difference = data[:temperature][index] - data[:setpoint][index]
        if current.nil? || current[:indicator] != indicator
          current = { zone: zone.nameString, mode: mode, period: period, first: data[:times][index],
                      last: data[:times][index], hours: 0.0, indicator: indicator,
                      min_occupants: occupancy, max_occupants: occupancy, min_difference: difference, max_difference: difference }
          intervals << current
        end
        current[:last] = data[:times][index]
        current[:hours] += hours
        current[:min_occupants] = [current[:min_occupants], occupancy].min
        current[:max_occupants] = [current[:max_occupants], occupancy].max
        current[:min_difference] = [current[:min_difference], difference].min
        current[:max_difference] = [current[:max_difference], difference].max
      end
      intervals
    end
    private_class_method :unmet_hour_intervals

    # @api private
    def self.unmet_indicator_fix(indicator)
      case indicator
      when 'Low occupancy and a mapped unavailable schedule'
        'Review residual occupancy and the coincident availability schedules, manager overrides, and alternate equipment. Correct unintended schedule conflicts before changing HVAC sizing.'
      when 'Low occupancy'
        'Review residual occupancy and intended operating hours at the reported times. Correct unintended occupancy tails or adjust service schedules only when appropriate.'
      when 'A mapped unavailable schedule'
        'Review the affected equipment availability schedules, manager overrides, and alternate serving systems at the reported times. Correct unintended shutdowns before changing HVAC sizing.'
      when 'Availability not assessed'
        'Review occupancy, serving-system availability and controls, and alternate systems at the reported times; obtain matching schedule outputs before attributing the unmet hours.'
      else
        'Review zone loads, HVAC capacity and sizing, supply temperatures, controls, and actual equipment operation at the reported times.'
      end
    end
    private_class_method :unmet_indicator_fix
  end
end
