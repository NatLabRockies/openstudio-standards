require_relative '../../helpers/minitest_helper'
require 'tmpdir'

class TestQAQCSimulation < Minitest::Test
  QAQC = OpenstudioStandards::QAQC
  METHODS = [:check_run_configuration, :check_calendar_schedule_coverage,
             :check_schedule_validity].freeze

  def setup
    @model = OpenStudio::Model::Model.new
    @runner = QAQC::QAQCRunner.new(model: @model, error_backtrace: true)
  end

  def check(method, **)
    result = @runner.run_check(method, 'Configuration', **)
    refute_equal(:execution_error, result.status, result.flags.map(&:message).join("\n"))
    result
  end

  def schedule_file(dir, rows: 8760, minutes: 60, hours: 8760, separator: 'Comma')
    path = File.join(dir, 'coverage.csv')
    File.write(path, "value\n#{"1\n" * rows}")
    external = OpenStudio::Model::ExternalFile.getExternalFile(@model, path, false).get
    schedule = OpenStudio::Model::ScheduleFile.new(external)
    schedule.setRowstoSkipatTop(1)
    assert(schedule.setMinutesperItem(minutes))
    assert(schedule.setNumberofHoursofData(hours))
    assert(schedule.setColumnSeparator(separator))
    [schedule, path]
  end

  def test_checks_are_standard_independent_pre_simulation_and_metadata_is_nonmutating
    qa = QAQC::QAQCRunner.checklist_specs(:qa)
    METHODS.each do |method|
      spec = qa.find { |item| item[:method] == method }
      refute_nil(spec)
      refute(spec[:requires_sql])
      refute(spec[:requires_standard])
      assert_equal('General model validation', QAQC::QAQCRunner.reference_basis(method))
      before = @model.to_s
      assert_equal(3, QAQC.public_send(method, 'Configuration', name_only: true).size)
      assert_equal(before, @model.to_s)
    end
  end

  def test_sizing_only_runs_are_valid_and_disabled_runs_are_flagged
    control = @model.getSimulationControl
    control.setRunSimulationforWeatherFileRunPeriods(false)
    assert_empty(check(:check_run_configuration).flags)
    control.setRunSimulationforSizingPeriods(false)
    result = check(:check_run_configuration)
    assert_equal(:error, result.flags.first.severity)
    assert_includes(result.flags.first.message, 'Neither simulation periods')
    assert_includes(result.flags.first.fix, 'Enable the simulation mode')
    control.setDoZoneSizingCalculation(true)
    result = check(:check_run_configuration)
    assert(result.flags.any? { |flag| flag.message.include?('no sizing periods') })
    OpenStudio::Model::DesignDay.new(@model)
    assert_empty(check(:check_run_configuration).flags)
  end

  def test_system_sizing_requires_zone_sizing
    control = @model.getSimulationControl
    control.setRunSimulationforWeatherFileRunPeriods(false)
    control.setDoSystemSizingCalculation(true)
    OpenStudio::Model::DesignDay.new(@model)
    result = check(:check_run_configuration)
    assert_equal(:error, result.flags.first.severity)
    assert_includes(result.flags.first.message, 'zone sizing is disabled')
    control.setDoZoneSizingCalculation(true)
    assert_empty(check(:check_run_configuration).flags)
  end

  def test_weather_file_sizing_periods_still_require_weather_in_sizing_only_runs
    @model.getSimulationControl.setRunSimulationforWeatherFileRunPeriods(false)
    OpenStudio::Model::WeatherFileDays.new(@model)
    assert(check(:check_run_configuration).flags.any? { |flag| flag.message.include?('weather file is unavailable') })
    @model.getSimulationControl.setRunSimulationforSizingPeriods(false)
    @model.getSimulationControl.setDoZoneSizingCalculation(true)
    assert(check(:check_run_configuration).flags.any? { |flag| flag.message.include?('weather file is unavailable') })
  end

  def test_weather_required_only_for_weather_runs_and_short_wrapping_runs_are_allowed
    assert(check(:check_run_configuration).flags.any? { |flag| flag.message.include?('weather file is unavailable') })
    path = OpenstudioStandards::Weather.get_standards_weather_file_path('USA_MD_Baltimore-Washington.Intl.AP.724060_TMY3.epw')
    epw = OpenStudio::EpwFile.new(OpenStudio::Path.new(path))
    OpenStudio::Model::WeatherFile.setWeatherFile(@model, epw)
    @model.getYearDescription.setCalendarYear(2023)
    period = @model.getRunPeriod
    period.setBeginMonth(7)
    period.setEndMonth(7)
    assert_empty(check(:check_run_configuration).flags)
    period.setBeginMonth(12)
    period.setEndMonth(1)
    assert_empty(check(:check_run_configuration).flags)
    period.setBeginMonth(1)
    period.setEndMonth(12)
    early_end = OpenStudio::Date.new(OpenStudio::MonthOfYear.new('June'), 30)
    epw.stub(:endDate, early_end) do
      OpenStudio::EpwFile.stub(:new, epw) do
        assert(check(:check_run_configuration).flags.any? { |flag| flag.message.include?('outside the weather file date coverage') })
      end
    end
    actual = Struct.new(:isActual, :startDateActualYear, :endDateActualYear, :startDate, :endDate).new( # rubocop:disable Naming/MethodName
      true, OpenStudio::OptionalInt.new(2023), OpenStudio::OptionalInt.new(2024),
      OpenStudio::Date.new(OpenStudio::MonthOfYear.new('June'), 1),
      OpenStudio::Date.new(OpenStudio::MonthOfYear.new('July'), 1)
    )
    OpenStudio::EpwFile.stub(:new, actual) do
      flag = check(:check_run_configuration).flags.first
      assert_equal(:warning, flag.severity)
      assert_includes(flag.message, 'actual-year weather coverage')
      @model.getYearDescription.setCalendarYear(2024)
      period.setEndMonth(7)
      period.setEndDayOfMonth(1)
      assert_empty(check(:check_run_configuration).flags)
    end
  end

  def test_schedule_file_headers_records_and_missing_files
    Dir.mktmpdir('qaqc-schedule-') do |dir|
      schedule, path = schedule_file(dir)
      before = @model.to_s
      assert_empty(check(:check_calendar_schedule_coverage).flags)
      assert_equal(before, @model.to_s)
      File.write(path, "value\n1\n")
      result = check(:check_calendar_schedule_coverage)
      assert(result.flags.any? { |flag| flag.severity == :error && flag.message.include?('1 data records; 8760') })
      File.delete(path)
      result = check(:check_calendar_schedule_coverage)
      assert_equal(schedule.nameString, result.flags.first.object_name)
      assert_equal(:error, result.flags.first.severity)
      assert_includes(result.flags.first.message, 'file is unavailable')
      assert_includes(result.flags.first.fix, 'ExternalFile path')
    end
  end

  def test_schedule_file_subhourly_counts_leap_alignment_and_missing_column
    @model.getYearDescription.setCalendarYear(2024)
    @model.getTimestep.setNumberOfTimestepsPerHour(6)
    Dir.mktmpdir('qaqc-schedule-') do |dir|
      schedule, = schedule_file(dir, minutes: 15, rows: 35_040)
      result = check(:check_calendar_schedule_coverage)
      assert(result.flags.any? { |flag| flag.message.include?('February 29') })
      assert(result.flags.any? { |flag| flag.message.include?('does not align') })
      refute(result.flags.any? { |flag| flag.message.include?('data records;') })
      schedule.setMinutesperItem(60)
      schedule.setNumberofHoursofData(8784)
      @model.getYearDescription.setCalendarYear(2023)
      schedule.setColumnNumber(2)
      result = check(:check_calendar_schedule_coverage)
      assert(result.flags.any? { |flag| flag.message.include?('does not skip') })
      assert(result.flags.any? { |flag| flag.message.include?('no value in column 2') })
    end
  end

  def test_fixed_width_schedule_coverage_is_explicitly_unassessed
    Dir.mktmpdir('qaqc-schedule-') do |dir|
      schedule_file(dir, separator: 'Fixed')
      flag = check(:check_calendar_schedule_coverage).flags.first
      assert_equal(:info, flag.severity)
      assert_includes(flag.message, 'not assessed')
      assert_includes(flag.fix, 'Verify file record coverage separately')
    end
  end

  def test_interval_coverage_accounts_for_partial_days
    @model.getYearDescription.setCalendarYear(2023)
    @model.getRunPeriod.setEndMonth(1)
    @model.getRunPeriod.setEndDayOfMonth(1)
    [24, 23].each do |hours|
      series = OpenStudio::TimeSeries.new(OpenStudio::Date.new(OpenStudio::MonthOfYear.new('Jan'), 1, 2023),
                                          OpenStudio::Time.new(0, 1, 0, 0), OpenStudio::Vector.new(hours, 1), '')
      schedule = OpenStudio::Model::ScheduleInterval.fromTimeSeries(series, @model).get
      result = check(:check_calendar_schedule_coverage)
      if hours == 24
        assert_empty(result.flags)
      else
        assert(result.flags.any? { |flag| flag.message.include?('timestamps do not cover') })
      end
      schedule.remove
    end
  end

  def test_malformed_schedule_file_does_not_prevent_other_file_findings
    Dir.mktmpdir('qaqc-schedule-') do |dir|
      schedule, path = schedule_file(dir)
      other = OpenStudio::Model::ScheduleFile.new(schedule.externalFile)
      other.setName('Missing column')
      File.write(path, "value\n\"unterminated\n")
      result = check(:check_calendar_schedule_coverage)
      assert_equal(2, result.flags.size)
      assert(result.flags.all? { |flag| flag.severity == :error && flag.message.include?('Cannot read external schedule records') })
    end
  end

  def test_full_year_interval_keeps_its_next_january_endpoint
    @model.getYearDescription.setCalendarYear(2023)
    series = OpenStudio::TimeSeries.new(OpenStudio::Date.new(OpenStudio::MonthOfYear.new('Jan'), 1, 2023),
                                        OpenStudio::Time.new(0, 1, 0, 0), OpenStudio::Vector.new(8760, 1), '')
    OpenStudio::Model::ScheduleInterval.fromTimeSeries(series, @model).get
    assert_empty(check(:check_calendar_schedule_coverage).flags)
  end

  def test_wrapping_run_can_end_on_february_29_in_the_following_year
    @model.getYearDescription.setCalendarYear(2023)
    period = @model.getRunPeriod
    period.setBeginMonth(12)
    period.setEndMonth(2)
    period.setEndDayOfMonth(29)
    assert_empty(check(:check_calendar_schedule_coverage).flags)
  end

  def test_schedule_range_and_discrete_violations_are_flagged
    schedule = OpenStudio::Model::ScheduleConstant.new(@model)
    limits = OpenStudio::Model::ScheduleTypeLimits.new(@model)
    limits.setLowerLimitValue(0)
    limits.setUpperLimitValue(1)
    limits.setNumericType('Discrete')
    assert(schedule.setScheduleTypeLimits(limits))
    assert(schedule.setValue(2))
    assert_equal(:error, check(:check_schedule_validity).flags.first.severity)
    assert(schedule.setValue(0.5))
    assert_includes(check(:check_schedule_validity).flags.first.message, 'noninteger')
    schedule.setValue(1)
    assert_empty(check(:check_schedule_validity).flags)
  end

  def test_ruleset_ranges_and_in_use_limit_edits_are_validated
    schedule = OpenStudio::Model::ScheduleRuleset.new(@model)
    day = schedule.defaultDaySchedule
    assert(day.addValue(OpenStudio::Time.new(0, 24, 0, 0), 1.5))
    light = OpenStudio::Model::Lights.new(OpenStudio::Model::LightsDefinition.new(@model))
    assert(light.setSchedule(schedule))
    limits = schedule.scheduleTypeLimits.get
    assert(limits.setUpperLimitValue(2))
    assert(limits.setUnitType('Temperature'))
    before = @model.to_s
    result = check(:check_schedule_validity)
    assert(result.flags.any? { |flag| flag.message.include?('incompatible with assigned uses') })
    assert(result.flags.any? { |flag| flag.message.include?('violate applicable limits') })
    assert_includes(result.flags.first.fix, 'assigned components')
    assert_equal(before, @model.to_s)
    limits.setUnitType('Dimensionless')
    limits.setUpperLimitValue(1)
    day.clearValues
    day.addValue(OpenStudio::Time.new(0, 24, 0, 0), 0.5)
    assert_empty(check(:check_schedule_validity).flags)
  end

  def test_sdk_compatible_availability_units_are_not_reported_as_dimensionless_mismatches
    schedule = @model.alwaysOnDiscreteSchedule
    light = OpenStudio::Model::Lights.new(OpenStudio::Model::LightsDefinition.new(@model))
    assert(light.setSchedule(schedule))
    assert_equal('Availability', schedule.scheduleTypeLimits.get.unitType)
    assert_empty(check(:check_schedule_validity).flags)
  end

  def test_unsupported_schedule_validation_is_not_a_silent_pass
    schedule = OpenStudio::Model::ScheduleCompact.new(@model)
    limits = OpenStudio::Model::ScheduleTypeLimits.new(@model)
    schedule.setScheduleTypeLimits(limits)
    flag = check(:check_schedule_validity).flags.first
    assert_equal(:info, flag.severity)
    assert_includes(flag.message, 'not assessed')
    assert_includes(flag.fix, 'validate this schedule')
  end
end
