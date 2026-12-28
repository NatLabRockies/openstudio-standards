require_relative '../../helpers/minitest_helper'
require 'minitest/mock'

class TestQAQCUnmetHours < Minitest::Test
  QAQC = OpenstudioStandards::QAQC
  SQL = OpenstudioStandards::SqlFile

  def setup
    @model = OpenStudio::Model::Model.new
    @zone = OpenStudio::Model::ThermalZone.new(@model)
    space = OpenStudio::Model::Space.new(@model)
    space.setThermalZone(@zone)
    definition = OpenStudio::Model::PeopleDefinition.new(@model)
    definition.setNumberofPeople(10)
    OpenStudio::Model::People.new(definition).setSpace(space)
    @schedule = OpenStudio::Model::ScheduleConstant.new(@model)
    type = OpenStudio::OptionalEnvironmentType.new(OpenStudio::EnvironmentType.new('WeatherRunPeriod'))
    @sql = Object.new
    # These methods implement the OpenStudio SqlFile API.
    # rubocop:disable Naming/MethodName
    @sql.define_singleton_method(:availableEnvPeriods) { ['Annual'] }
    @sql.define_singleton_method(:environmentType) { |_period| type }
    # rubocop:enable Naming/MethodName
    QAQC.instance_variable_set(:@model, @model)
    QAQC.instance_variable_set(:@sql, @sql)
    QAQC.instance_variable_set(:@error_backtrace, false)
    @data = { period: 'Annual', times: ['a', 'b', 'c', 'd'], durations: [0.25] * 4,
              temperature: [19.0, 20.0, 18.0, 17.0], setpoint: [21.0] * 4,
              occupancy: [0.2, 0.0, 5.0, 8.0], unmet: [0.25, 0.0, 0.1, 0.25], missing: [] }
  end

  def run_diagnostics(data: @data, heating: 60.0, cooling: 0.0, profile: [0.0, 0.0, 0.0, 1.0])
    target = [{ object: @zone, zones: [@zone], schedules: [[@schedule, :on]] }]
    values = profile && { times: @data[:times], durations: @data[:durations], values: profile }
    SQL.stub(:thermal_zone_get_annual_occupied_unmet_heating_hours, heating) do
      SQL.stub(:thermal_zone_get_annual_occupied_unmet_cooling_hours, cooling) do
        SQL.stub(:thermal_zone_get_unmet_temperature_series, data) do
          QAQC.stub(:unmet_sql_matches_model?, true) do
            QAQC.stub(:operation_availability_targets, target) do
              QAQC.stub(:operation_sql_series, values) do
                result = QAQC.check_unmet_hours_diagnostics('Unmet Hours')
                refute_equal(:execution_error, result.status, result.execution_error)
                result
              end
            end
          end
        end
      end
    end
  end

  def test_zone_intervals_distinguish_occupancy_and_availability_indicators
    result = run_diagnostics
    assert_equal(3, result.flags.size)
    assert(result.flags.all? { |flag| flag.object_name == @zone.nameString && flag.message.include?('does not establish cause') })
    intervals = result.details[:intervals]
    assert_equal(['Low occupancy and a mapped unavailable schedule', 'A mapped unavailable schedule',
                  'No mapped schedule conflict identified'], intervals.map { |item| item[:indicator] })
    assert_equal(['a', 'c', 'd'], intervals.map { |item| item[:first] })
    assert_in_delta(0.6, intervals.sum { |item| item[:hours] }, 1.0e-9)
    assert_equal(3, result.flags.map(&:fix).uniq.size)
    sections = QAQC.create_sections_from_check_results([result])
    unmet = sections.find { |section| section[:id] == 'unmet-hours' }
    assert_equal(3, unmet[:tables].find { |table| table[:title] == 'Zone unmet-hour intervals' }[:data].size)
    refute(sections.find { |section| section[:id] == 'post-simulation-checks' }[:tables].first[:data].any? { |row| row.first == result.name })
    Dir.mktmpdir('unmet-hours-') do |dir|
      html = File.join(dir, 'report.html')
      QAQC.create_qaqc_html('', sections, 'Unmet hours test', output_path: html)
      text = File.read(html)
      assert_includes(text, 'Zone unmet-hour intervals')
      assert_includes(text, 'Low occupancy and a mapped unavailable schedule')
      assert_includes(text, @zone.nameString)
    end
  end

  def test_missing_data_or_availability_are_explicit
    missing = run_diagnostics(data: { missing: ['Zone Air Temperature'] })
    assert(missing.flags.any? { |flag| flag.severity == :info && flag.message.include?('not assessed') })
    unknown = run_diagnostics(profile: nil)
    assert(unknown.flags.any? { |flag| flag.message.include?('availability not assessed') })
    assert(unknown.flags.any? { |flag| flag.fix.include?('obtain matching schedule outputs') })
    assert(unknown.flags.any? { |flag| flag.severity == :info && flag.message.include?('availability schedules could not be assessed') })
  end

  def test_adjacent_matching_timesteps_are_grouped_without_filling_gaps
    @data[:unmet] = [0.25, 0.1, 0.0, 0.25]
    @data[:occupancy] = [4.0, 5.0, 5.0, 6.0]
    result = run_diagnostics(profile: [1.0, 1.0, 1.0, 1.0])
    intervals = result.details[:intervals]
    assert_equal(2, intervals.size)
    assert_equal(['a', 'b'], intervals.first.values_at(:first, :last))
    assert_in_delta(0.35, intervals.first[:hours], 1.0e-9)
    assert_equal(['d', 'd'], intervals.last.values_at(:first, :last))
  end

  def test_threshold_uses_zone_summary_and_missing_summary_is_not_a_pass
    assert_equal(24.0, run_diagnostics(heating: 23.99).details[:zone_threshold_hours])
    assert_empty(run_diagnostics(heating: 23.99).flags)
    assert(run_diagnostics(heating: 24.0).flags.any?)
    missing = run_diagnostics(heating: false)
    assert(missing.flags.any? { |flag| flag.severity == :info && flag.message.include?('summary is unavailable') })
  end

  def test_registration_and_sql_prerequisites
    runner = QAQC::QAQCRunner.new(model: @model)
    assert_equal(:skipped, runner.run_check(:check_unmet_hours_diagnostics, 'Unmet Hours').status)
    specs = QAQC::QAQCRunner.checklist_specs(:qc_basic)
    assert_includes(specs.map { |spec| spec[:method] }, :check_unmet_hours_diagnostics)
    assert_equal(:post_simulation, QAQC::QAQCRunner.check_phase(:check_unmet_hours_diagnostics))
  end

  def test_direct_check_reports_unattached_model_sql
    @sql.define_singleton_method(:connectionOpen) { true } # rubocop:disable Naming/MethodName
    result = QAQC.check_unmet_hours_diagnostics('Unmet Hours')
    assert_equal(:findings, result.status)
    assert(result.flags.any? { |flag| flag.message.include?('do not share a connected simulation SQL') })
  end
end
