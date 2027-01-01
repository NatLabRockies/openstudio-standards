module OpenstudioStandards
  module QAQC
    # @api private
    def self.operation_load_entries
      @model.getSpaces.sort.flat_map do |space|
        type = space.spaceType
        owners = [[space, false]]
        owners << [type.get, true] unless type.empty?
        # Space#multiplier already includes the zone multiplier.
        factor = space.multiplier
        owners.flat_map do |owner, inherited|
          { people: :people, lights: :lights, luminaires: :lights, electricEquipment: :equipment, gasEquipment: :equipment,
            electricEquipmentITEAirCooled: :equipment,
            otherEquipment: :equipment, hotWaterEquipment: :equipment, steamEquipment: :equipment,
            waterUseEquipment: :water }.flat_map do |getter, kind|
            next [] if inherited && getter == :waterUseEquipment

            owner.public_send(getter).map do |object|
              amount = case kind
                       when :people then object.getNumberOfPeople(space.floorArea)
                       when :lights
                         object.respond_to?(:getLightingPower) ? object.getLightingPower(space.floorArea, space.numberOfPeople) : object.lightingPower
                       when :water then object.waterUseEquipmentDefinition.peakFlowRate * object.multiplier
                       else
                         if getter == :electricEquipmentITEAirCooled
                           object.getDesignLevel(space.floorArea)
                         else
                           object.getDesignLevel(space.floorArea, space.numberOfPeople)
                         end
                       end
              { space: space, object: object, kind: kind, amount: amount, factor: factor, inherited: inherited }
            end
          end
        end
      end
    end
    private_class_method :operation_load_entries

    # @api private
    def self.operation_load_schedule(entry)
      optional = case entry[:kind]
                 when :people then entry[:object].numberofPeopleSchedule
                 when :water then entry[:object].flowRateFractionSchedule
                 else
                   entry[:object].respond_to?(:schedule) ? entry[:object].schedule : entry[:object].designPowerInputSchedule
                 end
      optional.empty? ? nil : optional.get
    end
    private_class_method :operation_load_schedule

    # @api private
    def self.operation_context(result)
      dates = simulation_run_dates
      timestep = @model.getOptionalTimestep
      steps = timestep.empty? ? 6 : timestep.get.numberOfTimestepsPerHour
      unless simulation_weather_run? && dates
        simulation_flag(result, :info, 'A valid weather-run period is unavailable; operating profiles were not assessed.',
                        fix: 'Review the intended simulation scope and run dates; retain intentional sizing-only simulations and assess operating profiles separately if needed.')
        dates = nil
      end
      period = @model.runPeriod
      if dates && period.is_initialized && period.get.getNumTimePeriodRepeats > 1
        simulation_flag(result, :info, 'Repeated weather-run periods are not supported by operating-profile screening; coincident profiles were not assessed.',
                        fix: 'Review each repeated simulation period with its actual calendar and schedule outputs rather than treating one calendar year as the complete repeated run.')
        dates = nil
      end
      if dates && !@model.weatherFile.empty? && (period.empty? || period.get.getUseWeatherFileHolidays)
        path = OpenstudioStandards::Weather.model_get_full_weather_file_path(@model)
        if path.is_initialized && File.file?(path.get.to_s) && !OpenStudio::EpwFile.new(path.get).holidays.empty?
          simulation_flag(result, :info, 'Weather-derived holidays are enabled; operating-profile screening does not resolve these overrides.',
                          fix: 'Review coincident simulation schedule outputs with the weather-file holidays, or explicitly model the intended special days before using static profile comparisons.')
          dates = nil
        end
      end
      specials = {}
      if dates && !@model.getRunPeriodControlSpecialDayss.empty?
        ((dates.first.year - 1)..dates.last.year).each do |year|
          calendar_model = @model.clone.to_Model
          calendar_model.getYearDescription.setCalendarYear(year)
          calendar_model.getRunPeriodControlSpecialDayss.each do |special|
            start = special.startDate
            start = Date.new(year, start.monthOfYear.value, start.dayOfMonth)
            special.duration.times { |offset| specials[start + offset] = special.specialDayType }
          end
        end
      end
      { result: result, dates: dates && (dates.first..dates.last).to_a, steps: steps, cache: {}, days: {},
        specials: specials, entries: operation_load_entries }
    end
    private_class_method :operation_context

    # @api private
    def self.operation_profile(schedule, context)
      return nil if context[:dates].nil?
      return nil if schedule.nil?

      key = schedule.handle.to_s
      return context[:cache][key] if context[:cache].key?(key)

      constant = schedule.to_ScheduleConstant
      ruleset = schedule.to_ScheduleRuleset
      compact = schedule.to_ScheduleCompact
      if constant.is_initialized || (compact.is_initialized && compact.get.isConstantValue)
        value = constant.is_initialized ? constant.get.value : compact.get.constantValue.get
        values = Array.new(context[:dates].size * 24 * context[:steps], value)
      elsif ruleset.is_initialized
        values = context[:dates].group_by(&:year).flat_map do |_year, dates|
          first, last = dates.values_at(0, -1).map { |date| OpenStudio::Date.new(OpenStudio::MonthOfYear.new(date.month), date.day, date.year) }
          ruleset.get.getDaySchedules(first, last).each_with_index.flat_map do |day, index|
            special = context[:specials][dates[index]]
            if special
              getter = "#{special[0].downcase}#{special[1..]}Schedule"
              defaulted = "is#{special}ScheduleDefaulted"
              day = ruleset.get.public_send(defaulted) ? ruleset.get.defaultDaySchedule : ruleset.get.public_send(getter)
            end
            context[:days][day.handle.to_s] ||= (0...(24 * context[:steps])).map do |index|
              day.getValue(OpenStudio::Time.new(0, 0, 0, ((index + 0.5) * 3600 / context[:steps]).round))
            end
          end
        end
      else
        controls_flag(context[:result], schedule, :info, 'Operating-profile screening supports constant, ruleset, and constant-compact schedules; this schedule was not assessed.',
                      fix: 'Review coincident values for this schedule representation separately or provide an equivalent supported representation without changing intended operation.')
        values = nil
      end
      if values&.any? { |value| !value.finite? || value < 0 }
        controls_flag(context[:result], schedule, :info, 'The schedule contains negative or nonfinite values; operating profiles were not assessed.',
                      fix: 'Correct invalid schedule values using the schedule-validity findings before interpreting coincident loads or occupancy. Do not treat invalid values as zero operation.')
        values = nil
      end
      context[:cache][key] = values
    end
    private_class_method :operation_profile

    # @api private
    def self.operation_sum_profiles(entries, context)
      return nil if context[:dates].nil?

      total = Array.new(context[:dates].size * 24 * context[:steps], 0.0)
      entries.each do |entry|
        next unless entry[:amount].positive?

        schedule = operation_load_schedule(entry)
        if schedule.nil? && entry[:kind] != :water
          controls_flag(context[:result], entry[:object], :info, "The effective load schedule is missing in #{entry[:space].name}; coincident totals were not assessed.",
                        fix: 'Resolve the missing effective schedule or document the load outside this profile comparison; do not treat an unknown profile as zero operation.')
          return nil
        end
        profile = schedule.nil? ? Array.new(total.size, 1.0) : operation_profile(schedule, context)
        return nil if profile.nil?

        weight = entry[:amount] * entry[:factor]
        total.each_index { |index| total[index] += profile[index] * weight }
      end
      total
    end
    private_class_method :operation_sum_profiles

    # @api private
    def self.operation_mismatch(result, object, count, context, minimum_hours, message, fix)
      hours = count.to_f / context[:steps]
      return unless hours > 0 && hours >= minimum_hours

      controls_flag(result, object, :warning, "#{message} Approximate modeled duration: #{hours.round(2)} hours.",
                    actual: hours, expected: minimum_hours, fix: fix)
    end
    private_class_method :operation_mismatch
  end
end
