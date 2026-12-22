require_relative '../../helpers/minitest_helper'

class TestQAQCBenchmark < Minitest::Test
  Optional = Struct.new(:value) do
    def empty?
      value.nil?
    end

    def get
      value
    end

    def is_initialized
      !empty?
    end
  end

  EndUses = Struct.new(:values) do
    def getEndUse(fuel, category)
      return 1000.0 if fuel.valueName == 'Water'
      return 0.0 unless fuel.valueName == 'Electricity'

      values.fetch(category.valueDescription, 0.0)
    end
  end

  Sql = Struct.new(:area, :total, :values, :hours) do
    def connectionOpen
      true
    end

    def execAndReturnFirstDouble(_query)
      Optional.new(area)
    end

    def totalSiteEnergy
      Optional.new(total)
    end

    def endUses
      Optional.new(values.nil? ? nil : EndUses.new(values))
    end

    def hoursSimulated
      Optional.new(hours)
    end
  end

  Duration = Struct.new(:hours) do
    alias_method :totalHours, :hours
  end

  Hour = Struct.new(:index) do
    def -(other)
      Duration.new(index - other.index)
    end
  end

  Series = Struct.new(:samples, :dates, :units, :interval) do
    alias_method :values, :samples
    alias_method :dateTimes, :dates
    alias_method :intervalLength, :interval
  end

  class DiagnosticSql
    attr_reader :meters, :annual, :dates
    attr_accessor :hours

    def initialize(meters = {}, annual = {})
      @meters = meters
      @annual = annual
      @hours = 8760.0
      @dates = Array.new(8760) { |index| Hour.new(index) }
    end

    def connectionOpen
      true
    end

    def hoursSimulated
      Optional.new(hours)
    end

    def endUses
      Optional.new(self)
    end

    def getEndUse(fuel, category)
      annual.fetch([category.valueName, fuel.valueName], 0.0)
    end

    def availableEnvPeriods
      ['Annual']
    end

    def environmentType(_period)
      Optional.new(OpenStudio::EnvironmentType.new('WeatherRunPeriod'))
    end

    def availableVariableNames(_period, _frequency)
      meters.keys
    end

    def timeSeries(_period, _frequency, name, _key)
      Optional.new(meters[name])
    end
  end

  def diagnostic_sql(meter_peaks, lighting_gj: 0.0)
    meters = {}
    annual = { ['InteriorLights', 'Electricity'] => lighting_gj }
    meter_peaks.each do |name, hourly_kw|
      values = Array.new(8760, 0.0)
      hourly_kw.each_with_index { |kw, index| values[index] = kw * 3_600_000.0 }
      resource = name.end_with?('NaturalGas') ? 'Gas' : 'Electricity'
      annual[[name.split(':').first, resource]] = values.sum / 1.0e9
      interval = Optional.new(Duration.new(1.0))
      meters[name] = Series.new(values, nil, 'J', interval)
    end
    sql = DiagnosticSql.new(meters, annual)
    meters.each_value { |series| series.dates = sql.dates }
    sql
  end

  def test_peak_demand_sums_coincident_fuels_and_compares_independent_peaks
    benchmark = diagnostic_sql({ 'Heating:Electricity' => [100.0], 'Cooling:Electricity' => [40.0] })
    actual = diagnostic_sql({ 'Heating:Electricity' => [90.0, 0.0], 'Heating:NaturalGas' => [0.0, 90.0],
                              'Cooling:Electricity' => [40.0] })
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: OpenStudio::Model::Model.new, sql: actual, benchmark_sql: benchmark)
    result = runner.run_check(:check_heating_cooling_peak_demand, 'HVAC')
    assert_equal(:passed, result.status, result.execution_error)

    actual = diagnostic_sql({ 'Heating:Electricity' => [130.0], 'Cooling:Electricity' => [28.0] })
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: OpenStudio::Model::Model.new, sql: actual, benchmark_sql: benchmark)
    result = runner.run_check(:check_heating_cooling_peak_demand, 'HVAC')
    assert_equal(:passed, result.status, result.execution_error)

    actual = diagnostic_sql({ 'Heating:Electricity' => [90.0], 'Heating:NaturalGas' => [50.0],
                              'Cooling:Electricity' => [20.0] })
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: OpenStudio::Model::Model.new, sql: actual, benchmark_sql: benchmark)
    result = runner.run_check(:check_heating_cooling_peak_demand, 'HVAC')
    assert_equal(:findings, result.status, result.execution_error)
    flag = result.flags.fetch(0)
    assert_equal(:warning, flag.severity)
    assert_equal('Heating', flag.object_name)
    assert_in_delta(140.0, flag.actual_value, 0.001)
    assert_in_delta(100.0, flag.expected_value, 0.001)
    assert_includes(flag.message, 'not delivered loads or area-normalized values')
    assert_equal('Cooling', result.flags.fetch(1).object_name)
    assert_in_delta(20.0, result.flags.fetch(1).actual_value, 0.001)
  end

  def test_peak_demand_reports_missing_and_inconsistent_hourly_data
    benchmark = diagnostic_sql({ 'Heating:Electricity' => [100.0], 'Cooling:Electricity' => [40.0] })
    actual = diagnostic_sql({ 'Heating:Electricity' => [100.0], 'Cooling:Electricity' => [40.0] })
    actual.annual[['Heating', 'Gas']] = 1.0
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: OpenStudio::Model::Model.new, sql: actual, benchmark_sql: benchmark)
    result = runner.run_check(:check_heating_cooling_peak_demand, 'HVAC')
    assert(result.flags.any? { |flag| flag.severity == :info && flag.message.include?('Heating:NaturalGas') })
    refute(result.flags.any? { |flag| flag.severity == :warning })

    actual.annual[['Heating', 'Gas']] = 0.0
    actual.meters['Heating:Electricity'].values.pop
    result = runner.run_check(:check_heating_cooling_peak_demand, 'HVAC')
    assert(result.flags.any? { |flag| flag.severity == :info && flag.message.include?('incomplete or inconsistent') })
  end

  def test_annual_lighting_use_accounts_for_zone_multiplier_and_rounding
    model = OpenStudio::Model::Model.new
    zone = OpenStudio::Model::ThermalZone.new(model)
    zone.setMultiplier(3)
    space = OpenStudio::Model::Space.new(model)
    space.setThermalZone(zone)
    definition = OpenStudio::Model::LightsDefinition.new(model)
    definition.setLightingLevel(100.0)
    OpenStudio::Model::Lights.new(definition).setSpace(space)
    sql = diagnostic_sql({}, lighting_gj: 0.5)
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: model, sql: sql)
    result = runner.run_check(:check_annual_lighting_use, 'Internal Loads')
    assert_equal(:findings, result.status, result.execution_error)
    assert_equal(:warning, result.flags.first.severity)
    assert_in_delta(0.5 / (300.0 * 8760 * 3600 / 1.0e9), result.flags.first.actual_value, 0.0001)

    sql.annual[['InteriorLights', 'Electricity']] = 1.2
    assert_equal(:passed, runner.run_check(:check_annual_lighting_use, 'Internal Loads').status)
    sql.annual[['InteriorLights', 'Electricity']] = 0.95
    result = runner.run_check(:check_annual_lighting_use, 'Internal Loads')
    assert_equal(:info, result.flags.first.severity)
    assert_includes(result.flags.first.message, 'rounded')
    sql.annual[['InteriorLights', 'Electricity']] = 0.0
    result = runner.run_check(:check_annual_lighting_use, 'Internal Loads', minimum_fraction: 0.0)
    assert_equal(:passed, result.status, result.execution_error)
    sql.hours = 24.0
    result = runner.run_check(:check_annual_lighting_use, 'Internal Loads')
    assert_equal(:info, result.flags.first.severity)
    assert_includes(result.flags.first.message, 'complete annual run')
  end

  def test_eui_comparison_thresholds_and_zero_benchmark
    benchmark = Sql.new(100.0, 100.0, { 'Heating' => 10.0, 'Cooling' => 20.0, 'Interior Lighting' => 2.0, 'Pumps' => 20.0 }, 8760.0)
    model_sql = Sql.new(100.0, 125.0, { 'Heating' => 14.0, 'Cooling' => 24.0, 'Interior Lighting' => 5.0, 'Fans' => 4.0, 'Pumps' => 10.0 }, 8760.0)
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: OpenStudio::Model::Model.new, sql: model_sql, benchmark_sql: benchmark)
    runner.run_check(:check_benchmark_eui_comparison, 'Energy Use Intensity')

    result = runner.check_results.last
    refute(result.status == :skipped)
    assert_equal(['Total', 'Heating', 'Fans', 'Pumps'], result.flags.map(&:object_name))
    assert(result.flags.all? { |flag| flag.severity == :warning })
    assert_in_delta(0.1 * OpenStudio.convert(1.0, 'GJ/m^2', 'kBtu/ft^2').get, result.flags[1].expected_value, 0.001)
    assert_includes(result.flags[2].message, 'benchmark 0.0')
    assert_includes(result.flags.last.message, 'below')
  end

  def test_report_includes_all_eui_comparisons_and_handles_zero_benchmark
    actual = Sql.new(100.0, 120.0, { 'Heating' => 10.0, 'Fans' => 5.0 }, 8760.0)
    benchmark = Sql.new(100.0, 100.0, { 'Heating' => 10.0 }, 8760.0)
    qaqc = OpenstudioStandards::QAQC
    sections = qaqc.create_sections_from_check_results([], model_sql: actual, benchmark_sql: benchmark)
    table = sections.find { |section| section[:title] == 'Typical Building EUI Comparison' }[:tables][1]
    assert_equal(OpenStudio::EndUseCategoryType.getValues.size + 1, table[:data].size)
    factor = OpenStudio.convert(1.0, 'GJ/m^2', 'kBtu/ft^2').get
    assert_equal(['Total', format('%.2f', 1.2 * factor), format('%.2f', factor),
                  format('%+.2f', 0.2 * factor), '20.0%'], table[:data].first)
    assert_equal('0.0%', table[:data].find { |row| row.first == 'Heating' }.last)
    assert_equal('N/A', table[:data].find { |row| row.first == 'Fans' }.last)
    no_benchmark = qaqc.create_sections_from_check_results([]).find { |section| section[:title] == 'Typical Building EUI Comparison' }
    no_benchmark_rows = no_benchmark[:tables].first[:data].to_h
    assert_equal('Not available', no_benchmark_rows['Heating energy sources (simulation)'])
    assert_equal('Not available', no_benchmark_rows['Cooling energy sources (simulation)'])
    assert_raises(ArgumentError) { qaqc.create_sections_from_check_results([], model_sql: actual) }
    assert_raises(RuntimeError) do
      qaqc.create_sections_from_check_results([], model_sql: Sql.new(100.0, 100.0, {}, 24.0), benchmark_sql: benchmark)
    end
    assert_raises(RuntimeError) do
      qaqc.create_sections_from_check_results([], model_sql: actual, benchmark_sql: Sql.new(100.0, 100.0, nil, 8760.0))
    end
  end

  def test_runner_reports_include_benchmark_comparison_in_both_formats
    actual = Sql.new(100.0, 120.0, { 'Heating' => 10.0 }, 8760.0)
    benchmark = Sql.new(100.0, 100.0, { 'Heating' => 5.0 }, 8760.0)
    model = OpenStudio::Model::Model.new
    model.getBuilding.setStandardsBuildingType('Hospital')
    benchmark_model = OpenStudio::Model::Model.new
    benchmark_model.getBuilding.setStandardsBuildingType('Office')
    benchmark_model.getClimateZones.setClimateZone('ASHRAE', '4A')
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(
      model: model, sql: actual, benchmark_sql: benchmark, benchmark_model: benchmark_model,
      benchmark_metadata: { building_type: 'SmallOffice', template: '90.1-2013', heating_fuel: 'NaturalGas' }
    )
    actual_calls = 0
    benchmark_calls = 0
    actual_end_uses = actual.method(:endUses)
    benchmark_end_uses = benchmark.method(:endUses)
    read_actual = lambda do
      actual_calls += 1
      actual_end_uses.call
    end
    read_benchmark = lambda do
      benchmark_calls += 1
      benchmark_end_uses.call
    end
    Dir.mktmpdir('qaqc-benchmark-report-') do |dir|
      reports = actual.stub(:endUses, read_actual) do
        benchmark.stub(:endUses, read_benchmark) do
          runner.create_report(output_path: File.join(dir, 'report'), output_format: :both,
                               reference_standard: '90.1-2019')
        end
      end
      assert_equal(1, actual_calls)
      assert_equal(2, benchmark_calls)
      reports.each_value do |path|
        text = File.read(path)
        assert_includes(text, 'Typical Building EUI Comparison')
        assert_includes(text, 'Heating')
        assert_includes(text, '20.0%')
        assert_includes(text, 'SmallOffice')
        assert_includes(text, '100.00 m2')
        assert_includes(text, 'ASHRAE: 4A')
        assert_includes(text, '90.1-2013')
        assert_includes(text, 'NaturalGas')
        assert_includes(text, 'Not available')
        assert_includes(text, 'Heating energy sources (simulation)')
        assert_includes(text, 'Cooling energy sources (simulation)')
        assert_includes(text, 'None reported (or rounded to zero)')
      end
      section = OpenstudioStandards::QAQC.create_sections_from_check_results(
        [], model_sql: actual, benchmark_sql: benchmark
      ).find { |item| item[:title] == 'Typical Building EUI Comparison' }
      rows = section[:tables].first[:data].to_h
      assert_equal('100.00 m2', rows['Total building area (simulation)'])
      assert_equal('Not available', rows['Building type'])
      assert_equal('Not available', rows['Standard / template (benchmark input)'])
      assert_equal('Electricity', rows['Heating energy sources (simulation)'])
      assert_equal('None reported (or rounded to zero)', rows['Cooling energy sources (simulation)'])
    end
  end

  def test_missing_and_partial_annual_data_report_errors
    valid = Sql.new(100.0, 100.0, {}, 8760.0)
    [Sql.new(nil, 100.0, {}, 8760.0), Sql.new(0.0, 100.0, {}, 8760.0), Sql.new(100.0, 100.0, {}, 24.0)].each do |bad_sql|
      runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: OpenStudio::Model::Model.new, sql: bad_sql, benchmark_sql: valid)
      runner.run_check(:check_benchmark_eui_comparison, 'Energy Use Intensity')
      assert_equal(:error, runner.all_flags.last.severity)
      assert_includes(runner.all_flags.last.message, 'Error prevented QAQC check')
    end
  end

  def test_separate_eui_checks_use_benchmark_data_and_retain_tolerances
    benchmark = Sql.new(100.0, 100.0, { 'Heating' => 10.0, 'Cooling' => 20.0, 'Pumps' => 20.0 }, 8760.0)
    actual = Sql.new(100.0, 125.0, { 'Heating' => 14.0, 'Cooling' => 24.0, 'Fans' => 4.0, 'Pumps' => 10.0 }, 8760.0)
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: OpenStudio::Model::Model.new, sql: actual, benchmark_sql: benchmark)
    total = runner.run_check(:check_eui, 'EUI', '90.1-2013')
    assert_equal(:findings, total.status, total.execution_error)
    assert_equal(['Total'], total.flags.map(&:object_name))
    assert_equal('check_eui', total.flags.first.check_method)
    end_uses = runner.run_check(:check_eui_by_end_use, 'EUI', '90.1-2013')
    assert_equal(:findings, end_uses.status, end_uses.execution_error)
    assert_equal(['Heating', 'Fans', 'Pumps'], end_uses.flags.map(&:object_name))
    assert(end_uses.flags.all? { |flag| flag.check_method == 'check_eui_by_end_use' && flag.standard == '90.1-2013' })
    relaxed = runner.run_check(:check_eui, 'EUI', '90.1-2013', min_pass_pct: 0.1, max_pass_pct: 0.3)
    assert_equal(:passed, relaxed.status)
    invalid = runner.run_check(:check_eui_by_end_use, 'EUI', '90.1-2013', end_use_minimum: -1)
    assert_equal(:execution_error, invalid.status)
    assert_includes(invalid.execution_error, 'tolerances')
  end

  def test_benchmark_validation_and_failed_build_clears_previous_sql
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: OpenStudio::Model::Model.new, benchmark_sql: Sql.new(100, 100, {}, 8760))
    assert_raises(ArgumentError) { runner.run_benchmark(building_type: 'NotABuilding', template: '90.1-2013') }
    assert_nil(runner.benchmark_sql)
    assert_raises(ArgumentError) { runner.run_benchmark(building_type: 'SmallOffice', template: '90.1-2013') }
  end

  def test_benchmark_rejects_non_90_1_and_unknown_templates
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: OpenStudio::Model::Model.new)
    ['ComStock 90.1-2013', 'DOE Ref 1980-2004', '90.1-9999'].each do |template|
      error = assert_raises(ArgumentError) { runner.run_benchmark(building_type: 'SmallOffice', template: template) }
      assert_includes(error.message, 'registered 90.1 vintage')
    end
  end

  def test_replacing_model_clears_weather_specific_benchmark
    model = OpenStudio::Model::Model.new
    sql = Sql.new(100, 100, {}, 8760)
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: model, benchmark_sql: sql)
    runner.model = model
    assert_same(sql, runner.benchmark_sql)
    runner.model = OpenStudio::Model::Model.new
    assert_nil(runner.benchmark_sql)
  end

  def test_benchmark_uses_prototype_weather_and_selected_options
    source = OpenStudio::Model::Model.new
    OpenstudioStandards::Weather.model_set_building_location(source, climate_zone: 'ASHRAE 169-2013-4A')
    invalid_runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: source)
    assert_raises(ArgumentError) do
      invalid_runner.run_benchmark(building_type: 'SmallOffice', template: '90.1-2013',
                                   hvac_system_type: 'PTHP', heating_fuel: 'NaturalGas')
    end
    prototype = Standard.build('90.1-2013_SmallOffice')
    sql = Sql.new(100.0, 100.0, {}, 8760.0)
    standard = Object.new
    def standard.model_run_simulation_and_log_errors(_model, _dir)
      true
    end
    captured = {}
    create_typical = lambda do |model, template, **options|
      captured[:model] = model
      captured[:template] = template
      captured[:options] = options
      model.define_singleton_method(:sqlFile) { Optional.new(sql) }
      true
    end
    build = lambda do |name|
      name == '90.1-2013_SmallOffice' ? prototype : standard
    end

    Dir.mktmpdir('qaqc-benchmark-test-') do |parent|
      runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: source)
      result = nil
      Standard.stub(:build, build) do
        OpenstudioStandards::CreateTypical.stub(:create_typical_building_from_model, create_typical) do
          result = runner.run_benchmark(building_type: 'SmallOffice', template: '90.1-2013',
                                        run_parent: parent, heating_fuel: 'Electricity')
        end
      end
      assert_same(sql, runner.benchmark_sql)
      assert_same(captured[:model], result[:model])
      assert_same(result[:model], runner.benchmark_model)
      assert_equal('SmallOffice', runner.benchmark_metadata[:building_type])
      assert_equal('90.1-2013', runner.benchmark_metadata[:template])
      assert_equal('Electricity', runner.benchmark_metadata[:heating_fuel])
      assert_equal('Not explicitly selected', runner.benchmark_metadata[:cooling_fuel])
      assert_equal('90.1-2013', captured[:template])
      assert_equal('Electricity', captured[:options][:heating_fuel])
      refute(captured[:options].key?(:cooling_fuel))
      assert_equal(result[:run_dir], captured[:options][:sizing_run_directory])
      refute_empty(result[:model].getSpaces)
      assert_equal(OpenstudioStandards::Weather.model_get_full_weather_file_path(source).get.to_s,
                   OpenstudioStandards::Weather.model_get_full_weather_file_path(result[:model]).get.to_s)
      assert_equal('ASHRAE 169-2013-4A', captured[:options][:climate_zone])
      assert(source.sqlFile.empty?)
      runner.benchmark_sql = Sql.new(100, 100, {}, 8760)
      assert_nil(runner.benchmark_model)
      assert_empty(runner.benchmark_metadata)
    end
  end
end
