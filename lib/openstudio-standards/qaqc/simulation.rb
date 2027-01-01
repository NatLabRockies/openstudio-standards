require 'csv'
require 'date'

module OpenstudioStandards
  module QAQC
    # Check simulation modes, sizing dependencies, and weather coverage.
    # @note General input consistency, not a standards or annual-simulation requirement.
    #   Short, wrapping, and sizing-only runs are permitted. Checks do not change the model.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_run_configuration(category, name_only: false)
      controls_check(__method__, 'Run Configuration Consistency', category,
                     'Review simulation modes, sizing dependencies, and requested weather dates.', name_only) do |result|
        control = @model.getOptionalSimulationControl
        weather_sizing_enabled = true
        unless control.empty?
          control = control.get
          sizing = control.doZoneSizingCalculation || control.doSystemSizingCalculation || control.doPlantSizingCalculation
          weather_sizing_enabled = control.runSimulationforSizingPeriods || sizing
          if !control.runSimulationforSizingPeriods && !control.runSimulationforWeatherFileRunPeriods && !sizing
            controls_flag(result, control, :error, 'Neither simulation periods nor sizing calculations are enabled.',
                          fix: 'Enable the simulation mode or sizing calculations intended for this model.')
          end
          if control.doSystemSizingCalculation && !control.doZoneSizingCalculation
            controls_flag(result, control, :error, 'System sizing is enabled, but zone sizing is disabled.',
                          fix: 'Enable zone sizing when requesting system sizing.')
          end
          if sizing && @model.getSizingPeriods.empty?
            controls_flag(result, control, :error, 'Sizing calculations are enabled, but no sizing periods are defined.',
                          fix: 'Provide the design days or weather-file sizing periods required for the requested sizing calculations.')
          end
        end
        weather_sizing = @model.getSizingPeriods.any? { |period| period.to_DesignDay.empty? } &&
                         weather_sizing_enabled
        next unless simulation_weather_run? || weather_sizing

        path = OpenstudioStandards::Weather.model_get_full_weather_file_path(@model)
        if path.empty? || !File.file?(path.get.to_s)
          simulation_flag(result, :error, 'Weather-file simulation or sizing is enabled, but the assigned weather file is unavailable.',
                          fix: 'Assign an accessible EPW file before running the weather-file simulation.')
          next
        end
        next unless simulation_weather_run?

        epw = OpenStudio::EpwFile.new(path.get)
        dates = simulation_run_dates
        if dates.nil?
          simulation_flag(result, :error, 'The run-period dates are invalid for the model calendar.',
                          fix: 'Correct the run-period dates or the model calendar.')
          next
        end
        first = (epw.startDate.monthOfYear.value * 100) + epw.startDate.dayOfMonth
        last = (epw.endDate.monthOfYear.value * 100) + epw.endDate.dayOfMonth
        actual_dates = nil
        if epw.isActual && epw.startDateActualYear.is_initialized && epw.endDateActualYear.is_initialized
          actual_dates = [Date.new(epw.startDateActualYear.get, epw.startDate.monthOfYear.value, epw.startDate.dayOfMonth),
                          Date.new(epw.endDateActualYear.get, epw.endDate.monthOfYear.value, epw.endDate.dayOfMonth)]
        end
        full_year = actual_dates && (actual_dates.last - actual_dates.first >= 365)
        covered = full_year || (dates[0]..dates[1]).all? do |date|
          month_day = (date.month * 100) + date.day
          first <= last ? month_day.between?(first, last) : month_day >= first || month_day <= last
        end
        unless covered
          simulation_flag(result, :error, 'The requested run period extends outside the weather file date coverage.',
                          fix: 'Use weather data covering the requested dates or change the run period.')
        end
        calendar = @model.yearDescription
        if actual_dates && calendar.is_initialized && calendar.get.calendarYear.is_initialized &&
           (dates.first < actual_dates.first || dates.last > actual_dates.last)
          simulation_flag(result, :warning, 'The explicit model calendar dates extend outside the actual-year weather coverage.',
                          fix: 'Confirm that the weather year and modeled calendar intentionally represent the same period.')
        end
      end
    end

    # Check external schedule files and their calendar/interval coverage.
    # @note General input consistency; noncoincident schedule and simulation intervals are
    #   advisory because EnergyPlus supports interpolation and sampling.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_calendar_schedule_coverage(category, name_only: false)
      controls_check(__method__, 'Calendar and Schedule Coverage', category,
                     'Review external schedule files, record coverage, leap days, and sampling intervals.', name_only) do |result|
        dates = simulation_run_dates
        if dates.nil?
          simulation_flag(result, :info, 'Invalid run-period dates prevent schedule coverage assessment.', fix: 'Correct the invalid run-period dates before assessing schedule coverage; preserve an intentional short or wrapping simulation period.')
          next
        end
        @model.getScheduleFiles.sort.each { |schedule| simulation_schedule_file_coverage(schedule, dates, result) }
        @model.getScheduleIntervals.sort.each do |schedule|
          next if schedule.to_ScheduleFile.is_initialized

          series = schedule.timeSeries
          next unless simulation_weather_run?

          start = series.startDateTime
          finish = series.dateTimes.to_a.last
          if finish.nil?
            controls_flag(result, schedule, :info, 'The interval schedule has no timestamps; coverage was not assessed.',
                          fix: 'Populate the interval schedule with valid timestamps covering the intended simulation period before rerunning coverage checks.')
            next
          end
          year = dates.first.year
          begin
            first = Date.new(year, start.date.monthOfYear.value, start.date.dayOfMonth).to_datetime + start.time.totalDays
            end_year = year + finish.date.year - start.date.year
            last = Date.new(end_year, finish.date.monthOfYear.value, finish.date.dayOfMonth).to_datetime + finish.time.totalDays
            last = last.next_year if last < first
          rescue Date::Error
            controls_flag(result, schedule, :warning, 'Interval schedule dates are incompatible with the model calendar.',
                          fix: 'Align the interval schedule calendar and leap-day handling with the model calendar.')
            next
          end
          next if first <= dates.first.to_datetime && last >= (dates.last + 1).to_datetime

          controls_flag(result, schedule, :warning, 'Interval schedule timestamps do not cover the requested run dates; out-of-range values may be used.',
                        fix: 'Review the interval schedule timestamps and the schedule\'s intended out-of-range behavior.')
        end
      end
    end

    # @api private
    def self.simulation_weather_run?
      control = @model.getOptionalSimulationControl
      control.empty? || control.get.runSimulationforWeatherFileRunPeriods
    end
    private_class_method :simulation_weather_run?

    # @api private
    def self.simulation_run_dates
      description = @model.yearDescription
      year = description.is_initialized ? description.get.assumedYear : 2009
      period = @model.runPeriod
      return [Date.new(year, 1, 1), Date.new(year, 12, 31)] if period.empty?

      period = period.get
      first = Date.new(year, period.getBeginMonth, period.getBeginDayOfMonth)
      wrapping = ([period.getEndMonth, period.getEndDayOfMonth] <=> [first.month, first.day]) == -1
      last = Date.new(wrapping ? year + 1 : year, period.getEndMonth, period.getEndDayOfMonth)
      [first, last]
    rescue Date::Error
      nil
    end
    private_class_method :simulation_run_dates

    # @api private
    def self.simulation_flag(result, severity, message, fix: nil, unassessed: false, actual: nil, expected: nil)
      result.flags << QAQCFlag.new(severity: severity, message: message, object_type: 'Model',
                                   check_method: result.check_method, fix: fix, actual_value: actual, expected_value: expected,
                                   suppress_fix: unassessed)
    end
    private_class_method :simulation_flag

    # @api private
    def self.simulation_schedule_file_coverage(schedule, dates, result)
      path = schedule.externalFile.filePath.to_s
      unless File.file?(path)
        reference = path.empty? ? schedule.externalFile.fileName : path
        controls_flag(result, schedule, :error, "External schedule file is unavailable: #{reference}.",
                      fix: 'Restore the referenced file or update the ExternalFile path.')
        return
      end
      hours = schedule.numberofHoursofData
      hours = hours.is_initialized ? hours.get : 8760
      minutes = schedule.minutesperItem
      minutes = minutes.is_initialized ? Integer(minutes.get) : 60
      timestep = @model.getOptionalTimestep
      step = timestep.empty? ? 10 : 60 / timestep.get.numberOfTimestepsPerHour
      if minutes > 0 && step % minutes != 0 && minutes % step != 0
        controls_flag(result, schedule, :warning, "Schedule interval #{minutes} minutes does not align with the #{step}-minute simulation timestep.",
                      fix: 'Review sampling/interpolation; differing intervals are allowed but may shift short-duration events.')
      end
      if simulation_weather_run? && [8760, 8784].include?(hours)
        leap = dates.any?(&:leap?)
        if hours == 8784 && !leap
          controls_flag(result, schedule, :warning, 'The schedule declares 8784 hours, but the model calendar is non-leap; EnergyPlus does not skip the extra February 29 data.',
                        fix: 'Align the file data and declared hours with the simulation calendar.')
        elsif hours == 8760 && (dates.first..dates.last).any? { |date| date.month == 2 && date.day == 29 }
          controls_flag(result, schedule, :warning, 'The run includes February 29, but the schedule declares only 8760 hours.',
                        fix: 'Confirm and align leap-day handling in the schedule file and model calendar.')
        end
      end
      separator = { 'Comma' => ',', 'Tab' => "\t", 'Semicolon' => ';' }[schedule.columnSeparator]
      if separator.nil? || minutes <= 0
        controls_flag(result, schedule, :info, 'Schedule file record coverage was not assessed for this separator or interval.',
                      fix: 'Verify file record coverage separately for this separator or interval, or supply a supported delimited file with a valid positive sampling interval.')
        return
      end
      count = 0
      missing = 0
      File.open(path, 'r:bom|utf-8') do |file|
        schedule.rowstoSkipatTop.times { file.gets }
        CSV.new(file, col_sep: separator).each do |row|
          count += 1
          missing += 1 if row[schedule.columnNumber - 1].nil? || row[schedule.columnNumber - 1].strip.empty?
        end
      end
      expected = hours * 60 / minutes
      if count < expected
        controls_flag(result, schedule, :error, "External schedule has #{count} data records; #{expected} are required by its declared #{hours} hours and #{minutes}-minute interval.",
                      fix: 'Supply the declared records, accounting for header rows and the sampling interval.')
      end
      if missing > 0
        controls_flag(result, schedule, :warning, "#{missing} schedule records have no value in column #{schedule.columnNumber}; EnergyPlus may substitute zero.",
                      fix: 'Correct the schedule column selection or missing records.')
      end
    rescue CSV::MalformedCSVError, Encoding::InvalidByteSequenceError, Encoding::UndefinedConversionError => e
      controls_flag(result, schedule, :error, "Cannot read external schedule records: #{e.message}.",
                    fix: 'Correct the file encoding or delimited-data format.')
    end
    private_class_method :simulation_schedule_file_coverage
  end
end
