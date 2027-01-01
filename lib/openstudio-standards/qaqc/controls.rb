module OpenstudioStandards
  module QAQC
    # Checks simultaneous heating/cooling setpoints over annual schedule profiles.
    # @note This is a consistency check, not a standards-compliance determination.
    #   Ruleset breakpoints are retained; summer/winter sizing schedules are not included.
    # @param category [String] reporting category
    # @param minimum_deadband [Numeric] minimum cooling minus heating setpoint, in C (default 2 C)
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_thermostat_setpoint_coordination(category, minimum_deadband: 2.0, name_only: false)
      controls_check(__method__, 'Thermostat Setpoint Coordination', category,
                     'Check simultaneous heating and cooling setpoints for overlap or insufficient deadband.', name_only) do |result|
        controls_validate_number!('minimum_deadband', minimum_deadband)
        @model.getThermalZones.sort.each do |zone|
          schedules = controls_thermostat_schedules(zone, result)
          next if schedules.nil?

          samples = controls_schedule_samples(schedules, result)
          next if samples.nil?

          gap = samples.map { |heating, cooling| cooling - heating }.min
          next if gap >= minimum_deadband

          controls_flag(result, zone, gap < 0 ? :error : :warning,
                        "Minimum simultaneous cooling-minus-heating setpoint gap is #{gap.round(3)} C; expected at least #{minimum_deadband} C.",
                        actual: gap, expected: minimum_deadband,
                        fix: 'Review the paired thermostat schedules at the same dates and times.')
        end
      end
    end

    # Checks whether thermostat schedules provide an unoccupied setback/setup.
    # @note This is a reasonableness check, not a standards requirement. It checks for the
    #   presence of a setback/setup, not compliance during every unoccupied hour.
    #   A zone is occupied when any assigned People schedule exceeds occupancy_threshold.
    # @param category [String] reporting category
    # @param minimum_delta [Numeric] minimum heating setback/cooling setup, in C
    # @param occupancy_threshold [Numeric] People schedule fraction above which the zone is occupied
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_thermostat_setbacks(category, minimum_delta: 1.0, occupancy_threshold: 0.1, name_only: false)
      controls_check(__method__, 'Thermostat Setbacks and Setups', category,
                     'Check for heating setback and cooling setup when occupancy schedules indicate unoccupied periods.', name_only) do |result|
        controls_validate_number!('minimum_delta', minimum_delta)
        controls_validate_number!('occupancy_threshold', occupancy_threshold, maximum: 1.0)
        @model.getThermalZones.sort.each do |zone|
          thermostats = controls_thermostat_schedules(zone, result)
          next if thermostats.nil?

          people = zone.spaces.flat_map do |space|
            space.people.to_a + (space.spaceType.is_initialized ? space.spaceType.get.people.to_a : [])
          end
          people.uniq! { |load| load.handle.to_s }
          if people.empty? || people.any? { |load| load.numberofPeopleSchedule.empty? }
            controls_flag(result, zone, :info, 'Occupancy schedules are missing; thermostat setback/setup was not assessed.')
            next
          end
          occupancy = people.map { |load| load.numberofPeopleSchedule.get }.uniq { |schedule| schedule.handle.to_s }
          samples = controls_schedule_samples(thermostats + occupancy, result)
          next if samples.nil?

          occupied, unoccupied = samples.partition { |values| values.drop(2).any? { |value| value > occupancy_threshold } }
          if occupied.empty? || unoccupied.empty?
            controls_flag(result, zone, :info, 'Occupancy schedules do not contain both occupied and unoccupied periods; setback/setup was not assessed.')
            next
          end
          deltas = [
            ['Heating setback', occupied.map(&:first).max - unoccupied.map(&:first).min],
            ['Cooling setup', unoccupied.map { |values| values[1] }.max - occupied.map { |values| values[1] }.min]
          ]
          deltas.each do |label, delta|
            next if delta >= minimum_delta

            controls_flag(result, zone, :warning, "#{label} is #{delta.round(3)} C; expected at least #{minimum_delta} C.",
                          actual: delta, expected: minimum_delta,
                          fix: 'Review operating hours and intentional continuous-operation or process-load exceptions.')
          end
        end
      end
    end

    # Reviews effective zone sizing factors, using global factors for blank or zero zone factors.
    # @note These are configurable reasonableness ranges, not Appendix G sizing requirements.
    # @param category [String] reporting category
    # @param heating_range [Array<Numeric>] inclusive acceptable heating sizing-factor range
    # @param cooling_range [Array<Numeric>] inclusive acceptable cooling sizing-factor range
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_zone_sizing_factors(category, heating_range: [1.0, 1.5], cooling_range: [1.0, 1.5], name_only: false)
      controls_check(__method__, 'Zone Sizing Factors', category,
                     'Review zone sizing-factor overrides and inherited global sizing factors.', name_only) do |result|
        [heating_range, cooling_range].each do |range|
          unless range.is_a?(Array) && range.size == 2 && range.all? { |value| value.is_a?(Numeric) && value.finite? && value > 0 } && range[0] <= range[1]
            raise ArgumentError, 'Sizing-factor ranges must contain two ordered positive finite numbers.'
          end
        end
        global = @model.sizingParameters
        @model.getThermalZones.sort.each do |zone|
          [['Heating', zone.sizingZone.zoneHeatingSizingFactor, :heatingSizingFactor, heating_range],
           ['Cooling', zone.sizingZone.zoneCoolingSizingFactor, :coolingSizingFactor, cooling_range]].each do |label, override, getter, range|
            overridden = override.is_initialized && !override.get.zero?
            if !overridden && global.empty?
              controls_flag(result, zone, :info, "#{label} sizing factor has no zone override or global SizingParameters object; inherited sizing was not assessed.")
              next
            end
            factor = overridden ? override.get : global.get.public_send(getter)
            next if factor.between?(range[0], range[1])

            source = overridden ? 'zone override' : 'global value'
            controls_flag(result, zone, :warning, "#{label} sizing factor #{factor} (#{source}) is outside #{range[0]} to #{range[1]}.",
                          actual: factor, expected: range,
                          fix: 'Review the sizing margin; zone overrides replace, rather than multiply, global factors.')
          end
        end
      end
    end

    # Reviews sizing-day schedules assigned to People, Lights, and equipment loads.
    # @note Full summer gains and zero winter gains are provisional sizing assumptions,
    #   not universal code requirements. Process loads and special occupancies need review.
    # @param category [String] reporting category
    # @param summer_value [Numeric] expected summer design-day fractional load
    # @param winter_value [Numeric] expected winter design-day fractional load
    # @param tolerance [Numeric] allowed absolute departure from the expected fraction
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_design_day_load_schedules(category, summer_value: 1.0, winter_value: 0.0, tolerance: 0.01, name_only: false)
      controls_check(__method__, 'Design Day Internal Load Schedules', category,
                     'Review summer and winter sizing-day values for assigned internal load schedules.', name_only) do |result|
        { 'summer_value' => summer_value, 'winter_value' => winter_value, 'tolerance' => tolerance }.each do |label, value|
          controls_validate_number!(label, value)
        end
        loads = @model.getPeoples.to_a + @model.getLightss.to_a + @model.getElectricEquipments.to_a +
                @model.getGasEquipments.to_a + @model.getOtherEquipments.to_a
        schedules = {}
        loads.sort.each do |load|
          next if load.space.empty? && load.spaceType.empty?

          optional = load.to_People.is_initialized ? load.to_People.get.numberofPeopleSchedule : load.schedule
          if optional.empty?
            controls_flag(result, load, :warning, 'Assigned internal load has no schedule; sizing-day gains could not be assessed.', fix: 'Assign an internal-load schedule with sizing-day profiles appropriate to the intended summer and winter design conditions.')
            next
          end
          schedules[optional.get.handle.to_s] = optional.get
        end
        schedules.each_value do |schedule|
          ruleset = schedule.to_ScheduleRuleset
          constant = schedule.to_ScheduleConstant
          if ruleset.empty? && constant.empty?
            controls_flag(result, schedule, :info, 'Sizing-day load check supports ScheduleRuleset and ScheduleConstant only; this schedule was not assessed.', fix: 'Review sizing-day values separately for this schedule type, or use a supported constant or ruleset schedule without changing intended gains.')
            next
          end
          [['Summer', summer_value], ['Winter', winter_value]].each do |season, expected|
            if ruleset.is_initialized
              sch = ruleset.get
              defaulted = season == 'Summer' ? sch.isSummerDesignDayScheduleDefaulted : sch.isWinterDesignDayScheduleDefaulted
              profile = if defaulted
                          sch.defaultDaySchedule
                        else
                          season == 'Summer' ? sch.summerDesignDaySchedule : sch.winterDesignDaySchedule
                        end
              values = profile.values.to_a
            else
              values = [constant.get.value]
            end
            if values.empty?
              controls_flag(result, schedule, :warning, "#{season} sizing-day profile is empty; internal gains could not be assessed.", fix: 'Populate the missing seasonal sizing-day profile with the intended design internal gains.')
            elsif values.any? { |value| (value - expected).abs > tolerance + 1.0e-9 }
              controls_flag(result, schedule, :warning,
                            "#{season} sizing-day load fractions range from #{values.min} to #{values.max}; expected #{expected} within #{tolerance}.",
                            actual: values.minmax, expected: expected,
                            fix: 'Review the affected seasonal sizing-day load fractions against the expected design gains, preserving documented process or occupancy exceptions.')
            end
          end
        end
      end
    end

    # Reviews normalization and input domains for supported DX and electric-EIR chiller modifier curves.
    # @note This is a reasonableness check, not a standards requirement. Default DX rating
    #   temperatures are 19.44/35 C cooling and 21.11/8.33 C heating; chiller references come
    #   from the equipment. Only known normalized modifier roles are checked, not arbitrary curves.
    # @param category [String] reporting category
    # @param tolerance [Numeric] allowed absolute departure of the rated modifier from 1.0
    # @param rated_points [Hash{String => Array<Numeric>}] curve handle/name overrides for rated inputs
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_equipment_curve_normalization(category, tolerance: 0.05, rated_points: {}, name_only: false)
      controls_check(__method__, 'Equipment Curve Normalization', category,
                     'Review supported equipment modifier curves at rated conditions and check their input domains.', name_only) do |result|
        controls_validate_number!('tolerance', tolerance)
        raise ArgumentError, 'rated_points must be a hash of curve handles/names to input arrays.' unless rated_points.is_a?(Hash)

        curves = controls_equipment_curves
        known_keys = curves.flat_map { |_, _, curve, _| [curve.handle.to_s, curve.name.to_s] }
        unknown_keys = rated_points.keys - known_keys
        raise ArgumentError, "Unknown rated-point curve keys: #{unknown_keys.inspect}." unless unknown_keys.empty?

        curves.each do |equipment, role, curve, default_point|
          typed = controls_polynomial_curve(curve)
          if typed.nil?
            controls_flag(result, curve, :info, "#{equipment.name} #{role}: curve type #{curve.iddObjectType.valueName} is not supported; normalization was not assessed.")
            next
          end
          point = rated_points.fetch(curve.handle.to_s) { rated_points.fetch(curve.name.to_s, default_point) }
          if role == 'heating temperature' && typed[1] == 1 && !rated_points.key?(curve.handle.to_s) && !rated_points.key?(curve.name.to_s)
            point = [8.33]
          end
          unless point.is_a?(Array) && point.size == typed[1] && point.all? { |number| number.is_a?(Numeric) && number.finite? }
            if rated_points.key?(curve.handle.to_s) || rated_points.key?(curve.name.to_s)
              raise ArgumentError, "#{curve.name} rated-point override must contain #{typed[1]} finite numbers."
            end

            controls_flag(result, curve, :info, "#{equipment.name} #{role}: a #{typed[1]}-input rated point is required; normalization was not assessed.")
            next
          end
          domains = [[typed[0].minimumValueofx, typed[0].maximumValueofx]]
          domains << [typed[0].minimumValueofy, typed[0].maximumValueofy] if typed[1] == 2
          unit_temperature_domain = role.include?('temperature') && domains.any? { |minimum, maximum| minimum >= 0 && maximum <= 1 }
          if unit_temperature_domain || point.each_with_index.any? { |value, index| value < domains[index][0] || value > domains[index][1] }
            problem = if unit_temperature_domain
                        "temperature input limits #{domains} include a range confined to 0-to-1"
                      else
                        "rated inputs #{point} fall outside curve domains #{domains}"
                      end
            controls_flag(result, curve, :warning,
                          "#{equipment.name} #{role}: #{problem}.",
                          actual: domains, expected: point, fix: 'Verify curve input units, rating conditions, and manufacturer validity limits before changing bounds.')
            next
          end
          value = curve.evaluate(*point)
          next if value.finite? && (value - 1.0).abs <= tolerance + 1.0e-9

          controls_flag(result, curve, :warning, "#{equipment.name} #{role}: modifier is #{value} at rated inputs #{point}; expected 1.0 within #{tolerance}.",
                        actual: value.finite? ? value : value.to_s, expected: 1.0,
                        fix: 'Verify equipment rating conditions and whether this modifier is intended to be normalized.')
        end
      end
    end

    # Screen supported equipment modifier curves across their declared input domains.
    # @note This is not a standards requirement or proof of behavior between sample points.
    #   Selected single/two-speed DX coil and electric-EIR chiller polynomial curves are
    #   sampled at nine points per axis. Cycling part-load-fraction curves are screened
    #   over the intersection with 0 to 1. Other equipment and curve roles are not exhaustive.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_equipment_curve_physical_behavior(category, name_only: false)
      controls_check(__method__, 'Equipment Curve Physical Behavior', category,
                     'Sample selected DX coil and electric-EIR chiller modifier curves across their declared domains; other equipment and curve roles are not fully assessed.', name_only) do |result|
        curves = controls_equipment_curves(deduplicate: false).uniq { |_, _, curve, _, kind| [curve.handle.to_s, kind] }
        curves.each do |equipment, role, curve, _point, kind|
          typed = controls_polynomial_curve(curve)
          if typed.nil?
            controls_flag(result, curve, :info, "#{equipment.name} #{role}: this curve type was not assessed for physical behavior.",
                          fix: 'Review the equipment-specific curve and its valid range separately using the manufacturer data and simulation documentation.')
            next
          end
          if kind == :cycling_part_load && typed[1] != 1
            controls_flag(result, curve, :error, "#{equipment.name} #{role}: the cycling part-load-fraction curve does not have one input.",
                          fix: 'Assign a supported one-input cycling part-load-fraction curve for the intended equipment.')
            next
          end
          domains = [[typed[0].minimumValueofx, typed[0].maximumValueofx]]
          domains << [typed[0].minimumValueofy, typed[0].maximumValueofy] if typed[1] == 2
          if domains.any? { |low, high| !low.finite? || !high.finite? || low > high }
            controls_flag(result, curve, :error, "#{equipment.name} #{role}: the declared curve input domain is nonfinite or reversed.",
                          fix: 'Correct the curve input limits using the manufacturer data and the units required by this equipment role.')
            next
          end
          if kind == :cycling_part_load
            domains[0] = [[domains[0][0], 0.0].max, [domains[0][1], 1.0].min]
            if domains[0][0] > domains[0][1]
              controls_flag(result, curve, :info, "#{equipment.name} #{role}: the declared domain does not include cycling part-load ratios from 0 to 1.",
                            fix: 'Review the part-load-fraction curve input domain against the intended equipment operating range.')
              next
            end
          end
          axes = domains.map { |low, high| (0..8).map { |index| low + ((high - low) * index / 8.0) }.uniq }
          points = axes.size == 1 ? axes.first.map { |x| [x] } : axes[0].product(axes[1])
          bad = points.find do |point|
            value = curve.evaluate(*point)
            (!value.finite? || value < -1.0e-6) ||
              (kind == :cycling_part_load && (value > 1.0 + 1.0e-6 || value + 1.0e-6 < point[0]))
          end
          next if bad.nil?

          value = curve.evaluate(*bad)
          if kind == :cycling_part_load
            controls_flag(result, curve, :warning, "#{equipment.name} #{role}: the cycling part-load fraction is physically inappropriate at sampled inputs #{bad}.",
                          actual: value.finite? ? value : value.to_s,
                          fix: 'Review the cycling part-load-fraction curve against manufacturer data; the fraction must be finite and between the part-load ratio and 1.')
          else
            controls_flag(result, curve, :warning, "#{equipment.name} #{role}: the modifier has a nonfinite or negative value at sampled inputs #{bad}.",
                          actual: value.finite? ? value : value.to_s,
                          fix: 'Review the modifier curve coefficients, output limits, valid input domain, and equipment role against manufacturer data.')
          end
        end
        @model.getHVACComponents.sort.each do |equipment|
          type = equipment.iddObjectType.valueName
          unsupported_dx = type.match?(/\AOS_Coil_(Cooling|Heating)_DX_(MultiSpeed|VariableSpeed)\z/)
          boiler = equipment.to_BoilerHotWater
          unsupported_boiler = boiler.is_initialized && boiler.get.normalizedBoilerEfficiencyCurve.is_initialized
          next unless unsupported_dx || unsupported_boiler

          controls_flag(result, equipment, :info, 'The performance curves on this equipment type were not assessed by the physical-behavior screen.',
                        fix: 'Review the equipment-specific performance curves and their operating domains separately against manufacturer data.')
        end
      end
    end

    # Reviews effective minimum airflow fractions for single-duct VAV reheat/no-reheat terminals.
    # @note The configurable upper review threshold is not a code limit. Ventilation,
    #   pressurization, and process requirements may justify larger minimum flows.
    # @param category [String] reporting category
    # @param maximum_fraction [Numeric] advisory upper minimum-flow fraction, between 0 and 1
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_vav_terminal_airflow(category, maximum_fraction: 0.5, name_only: false)
      controls_check(__method__, 'VAV Terminal Minimum Airflow', category,
                     'Review active VAV minimum-airflow inputs, including scheduled turndown.', name_only) do |result|
        controls_validate_number!('maximum_fraction', maximum_fraction, maximum: 1.0)
        terminals = @model.getAirTerminalSingleDuctVAVReheats.to_a + @model.getAirTerminalSingleDuctVAVNoReheats.to_a
        terminals.sort.each do |terminal|
          fraction = nil
          schedules = []
          mode = terminal.zoneMinimumAirFlowInputMethod
          # Unlike reheat terminals, no-reheat terminals expose an OptionalString.
          mode = mode.is_initialized ? mode.get : nil unless mode.is_a?(String)
          case mode
          when 'Constant'
            fraction = terminal.constantMinimumAirFlowFraction
            fraction = terminal.autosizedConstantMinimumAirFlowFraction if fraction.empty? && !@model.sqlFile.empty? && @model.sqlFile.get.connectionOpen
            fraction = fraction.is_initialized ? fraction.get : nil
          when 'FixedFlowRate'
            maximum = terminal.maximumAirFlowRate
            maximum = terminal.autosizedMaximumAirFlowRate if maximum.empty? && !@model.sqlFile.empty? && @model.sqlFile.get.connectionOpen
            minimum = terminal.fixedMinimumAirFlowRate
            minimum = terminal.autosizedFixedMinimumAirFlowRate if minimum.empty? && !@model.sqlFile.empty? && @model.sqlFile.get.connectionOpen
            if maximum.is_initialized && maximum.get <= 0
              controls_flag(result, terminal, :error, 'Design maximum airflow must be positive to assess a fixed minimum flow.',
                            actual: maximum.get, expected: 'positive design maximum airflow')
              next
            end
            fraction = minimum.get / maximum.get if minimum.is_initialized && maximum.is_initialized && maximum.get > 0
          when 'Scheduled'
            schedule = terminal.minimumAirFlowFractionSchedule
            schedules << schedule.get if schedule.is_initialized
          end
          if fraction.nil? && schedules.empty?
            controls_flag(result, terminal, :info, 'Active minimum airflow inputs or design maximum flow are unavailable; minimum-flow fraction was not assessed.')
            next
          end
          turndown = terminal.minimumAirFlowTurndownSchedule
          schedules << turndown.get if turndown.is_initialized
          samples = schedules.empty? ? [[]] : controls_schedule_samples(schedules, result)
          next if samples.nil?

          if samples.flatten.any? { |value| value < 0 || value > 1 }
            controls_flag(result, terminal, :error, 'Minimum-flow and turndown schedule fractions must each be between 0 and 1.')
            next
          end
          values = samples.map { |sample| sample.inject(fraction || 1.0) { |product, value| product * value } }
          if values.min < 0 || values.max > 1
            controls_flag(result, terminal, :error, "Effective minimum airflow fractions #{values.min} to #{values.max} fall outside 0 to 1.",
                          actual: values.minmax, expected: [0.0, 1.0])
          elsif values.max > maximum_fraction
            controls_flag(result, terminal, :warning, "Effective minimum airflow fraction reaches #{values.max.round(3)}; review values above #{maximum_fraction}.",
                          actual: values.max, expected: maximum_fraction,
                          fix: 'Confirm ventilation, controls, reheat, pressurization, and applicable exceptions to the standards.')
          end
        end
      end
    end

    # Advises reviewing combustion equipment ratings above the selected site elevation.
    # @note The default 500 m threshold is a user-proposed advisory, not a code requirement
    #   or a derating formula. No model capacities or efficiencies are changed.
    # @param category [String] reporting category
    # @param elevation_threshold [Numeric] site elevation threshold, in m above sea level
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_combustion_elevation(category, elevation_threshold: 500.0, name_only: false)
      controls_check(__method__, 'Combustion Equipment Elevation', category,
                     'Advise reviewing combustion equipment altitude ratings above the selected site elevation.', name_only) do |result|
        controls_validate_number!('elevation_threshold', elevation_threshold)
        equipment = controls_combustion_equipment
        next if equipment.empty?

        site = @model.getSite
        if site.isElevationDefaulted
          controls_flag(result, site, :info, 'Site elevation is defaulted; combustion altitude suitability was not assessed.', fix: 'Set and verify the model elevation.')
          next
        end
        next unless site.elevation > elevation_threshold

        equipment.sort.each do |object|
          controls_flag(result, object, :warning, "Site elevation #{site.elevation.round(1)} m exceeds #{elevation_threshold} m; combustion equipment may require manufacturer-specific altitude derating.",
                        actual: site.elevation, expected: elevation_threshold,
                        fix: 'Confirm manufacturer altitude ratings and any capacity/fuel-input derating already represented in the model.')
        end
      end
    end

    # @api private
    def self.controls_check(method, name, category, description, name_only)
      return [name, category, description] if name_only

      result = CheckResult.new(check_method: method.to_s, name: name, category: category, description: description)
      begin
        yield result
      rescue StandardError => e
        result.fail!(e)
        result.flags << QAQCFlag.new(severity: :info, message: e.backtrace.join("\n"), check_method: method.to_s) if @error_backtrace
      end
      result
    end

    # @api private
    def self.controls_flag(result, object, severity, message, actual: nil, expected: nil, fix: nil, standard: nil, suppress_fix: false)
      result.flags << QAQCFlag.new(severity: severity, message: message,
                                   object_type: object.iddObjectType.valueName.sub(/\AOS_/, '').delete('_'),
                                   object_name: object.name.to_s, check_method: result.check_method,
                                   actual_value: actual, expected_value: expected, fix: fix, standard: standard,
                                   suppress_fix: suppress_fix)
    end

    # @api private
    def self.controls_validate_number!(name, number, maximum: nil)
      return if number.is_a?(Numeric) && number.finite? && number >= 0 && (maximum.nil? || number <= maximum)

      limit = maximum.nil? ? 'a finite nonnegative number' : "a finite number between 0 and #{maximum}"
      raise ArgumentError, "#{name} must be #{limit}."
    end

    # @api private
    def self.controls_thermostat_schedules(zone, result)
      thermostat = zone.thermostatSetpointDualSetpoint
      if thermostat.empty?
        unless zone.thermostat.empty?
          controls_flag(result, zone, :info, 'Non-dual-setpoint thermostat was not assessed.',
                        fix: 'Review heating and cooling control coordination separately for this thermostat type; the paired-schedule check requires a dual-setpoint thermostat.')
        end
        return nil
      end
      heating = thermostat.get.heatingSetpointTemperatureSchedule
      cooling = thermostat.get.coolingSetpointTemperatureSchedule
      if heating.empty? || cooling.empty?
        controls_flag(result, zone, :info, 'A heating or cooling setpoint schedule is missing; paired thermostat schedules were not assessed.',
                      fix: 'Assign the intended heating and cooling setpoint schedules before assessing their overlap, deadband, or setbacks.')
        return nil
      end
      [heating.get, cooling.get]
    end

    # Returns coincident values at breakpoints and interval midpoints of unique annual day combinations.
    # @api private
    def self.controls_schedule_samples(schedules, result)
      year_description = @model.yearDescription
      year = year_description.is_initialized ? year_description.get.assumedYear : 2009
      first = OpenStudio::Date.new(OpenStudio::MonthOfYear.new('January'), 1, year)
      last = OpenStudio::Date.new(OpenStudio::MonthOfYear.new('December'), 31, year)
      days = schedules.map do |schedule|
        if schedule.to_ScheduleConstant.is_initialized
          Array.new(last.dayOfYear, schedule.to_ScheduleConstant.get.value)
        elsif schedule.to_ScheduleRuleset.is_initialized
          schedule.to_ScheduleRuleset.get.getDaySchedules(first, last).to_a
        else
          controls_flag(result, schedule, :info, 'Annual control checks support ScheduleRuleset and ScheduleConstant only; this schedule was not assessed.',
                        fix: 'Review annual values separately for this schedule type, or use a supported ruleset or constant representation without changing intended operation.')
          return nil
        end
      end
      combinations = days.transpose.uniq { |profiles| profiles.map { |profile| profile.is_a?(Numeric) ? profile : profile.handle.to_s } }
      combinations.flat_map do |profiles|
        seconds = ([0.0, 86_400.0] + profiles.reject { |profile| profile.is_a?(Numeric) }.flat_map { |profile| profile.times.map(&:totalSeconds) }).uniq.sort
        points = (seconds + seconds.each_cons(2).map { |start, finish| (start + finish) / 2.0 }).uniq
        points.map do |second|
          time = OpenStudio::Time.new(0, 0, 0, second.round)
          profiles.map { |profile| profile.is_a?(Numeric) ? profile : profile.getValue(time) }
        end
      end
    end

    # @api private
    def self.controls_polynomial_curve(curve)
      { CurveLinear: 1, CurveQuadratic: 1, CurveCubic: 1, CurveQuartic: 1, CurveExponent: 1,
        CurveBiquadratic: 2, CurveBicubic: 2 }.each do |type, dimensions|
        optional = curve.public_send("to_#{type}")
        return [optional.get, dimensions] if optional.is_initialized
      end
      nil
    end

    # @api private
    def self.controls_equipment_curves(deduplicate: true)
      curves = []
      cooling = @model.getCoilCoolingDXSingleSpeeds.to_a + @model.getCoilCoolingDXTwoSpeeds.to_a
      cooling.each do |coil|
        [:totalCoolingCapacityFunctionOfTemperatureCurve, :energyInputRatioFunctionOfTemperatureCurve].each do |getter|
          curves << [coil, 'cooling temperature', coil.public_send(getter), [19.44, 35.0], :temperature]
        end
        [:totalCoolingCapacityFunctionOfFlowFractionCurve, :energyInputRatioFunctionOfFlowFractionCurve, :partLoadFractionCorrelationCurve].each do |getter|
          kind = getter == :partLoadFractionCorrelationCurve ? :cycling_part_load : :flow
          curves << [coil, 'flow/part-load fraction', coil.public_send(getter), [1.0], kind]
        end
        next if coil.to_CoilCoolingDXTwoSpeed.empty?

        [:lowSpeedTotalCoolingCapacityFunctionOfTemperatureCurve, :lowSpeedEnergyInputRatioFunctionOfTemperatureCurve].each do |getter|
          curves << [coil, 'low-speed cooling temperature', coil.public_send(getter), [19.44, 35.0], :temperature]
        end
      end
      @model.getCoilHeatingDXSingleSpeeds.each do |coil|
        [:totalHeatingCapacityFunctionofTemperatureCurve, :energyInputRatioFunctionofTemperatureCurve].each do |getter|
          curves << [coil, 'heating temperature', coil.public_send(getter), [21.11, 8.33], :temperature]
        end
        [:totalHeatingCapacityFunctionofFlowFractionCurve, :energyInputRatioFunctionofFlowFractionCurve, :partLoadFractionCorrelationCurve].each do |getter|
          kind = getter == :partLoadFractionCorrelationCurve ? :cycling_part_load : :flow
          curves << [coil, 'flow/part-load fraction', coil.public_send(getter), [1.0], kind]
        end
      end
      @model.getChillerElectricEIRs.each do |chiller|
        point = [chiller.referenceLeavingChilledWaterTemperature, chiller.referenceEnteringCondenserFluidTemperature]
        [:coolingCapacityFunctionOfTemperature, :electricInputToCoolingOutputRatioFunctionOfTemperature].each do |getter|
          curves << [chiller, 'chiller temperature', chiller.public_send(getter), point, :temperature]
        end
        curves << [chiller, 'part-load fraction', chiller.electricInputToCoolingOutputRatioFunctionOfPLR, [1.0], :eir_part_load]
      end
      deduplicate ? curves.uniq { |_, _, curve, point| [curve.handle.to_s, point] } : curves
    end

    # @api private
    def self.controls_combustion_equipment
      candidates = @model.getBoilerHotWaters.to_a + @model.getBoilerSteams.to_a + @model.getCoilHeatingGass.to_a +
                   @model.getWaterHeaterMixeds.to_a + @model.getWaterHeaterStratifieds.to_a + @model.getOtherEquipments.to_a
      fuels = ['naturalgas', 'propane', 'propanegas', 'fueloilno1', 'fueloilno2', 'fueloil1', 'fueloil2', 'diesel', 'gasoline', 'coal']
      candidates.select! do |object|
        fuel = object.respond_to?(:heaterFuelType) ? object.heaterFuelType : object.fuelType
        fuels.include?(fuel.downcase.gsub(/[^a-z0-9]/, ''))
      end
      (candidates + @model.getCoilHeatingGasMultiStages.to_a + @model.getGasEquipments.to_a).uniq { |object| object.handle.to_s }
    end
  end
end
