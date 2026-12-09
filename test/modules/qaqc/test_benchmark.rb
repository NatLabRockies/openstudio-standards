require_relative '../../helpers/minitest_helper'

class TestQAQCBenchmark < Minitest::Test
  Optional = Struct.new(:value) do
    def empty?
      value.nil?
    end

    def get
      value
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

  def test_eui_comparison_thresholds_and_zero_benchmark
    benchmark = Sql.new(100.0, 100.0, { 'Heating' => 10.0, 'Cooling' => 20.0, 'Interior Lighting' => 2.0, 'Pumps' => 20.0 }, 8760.0)
    model_sql = Sql.new(100.0, 125.0, { 'Heating' => 14.0, 'Cooling' => 24.0, 'Interior Lighting' => 5.0, 'Fans' => 4.0, 'Pumps' => 10.0 }, 8760.0)
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: OpenStudio::Model::Model.new, sql: model_sql, benchmark_sql: benchmark)
    spec = OpenstudioStandards::QAQC::QAQCRunner.checklist_specs(:qc_benchmark, target_standard: '90.1-2013').last
    runner.run_checks([spec])

    result = runner.check_results.last
    refute(result[:skipped])
    assert_equal(['Total', 'Heating', 'Fans', 'Pumps'], result[:flags].map(&:object_name))
    assert(result[:flags].all? { |flag| flag.severity == :warning })
    assert_in_delta(0.1 * OpenStudio.convert(1.0, 'GJ/m^2', 'kBtu/ft^2').get, result[:flags][1].expected_value, 0.001)
    assert_includes(result[:flags][2].message, 'benchmark 0.0')
    assert_includes(result[:flags].last.message, 'below')
  end

  def test_missing_and_partial_annual_data_report_errors
    valid = Sql.new(100.0, 100.0, {}, 8760.0)
    [Sql.new(nil, 100.0, {}, 8760.0), Sql.new(0.0, 100.0, {}, 8760.0), Sql.new(100.0, 100.0, {}, 24.0)].each do |bad_sql|
      runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: OpenStudio::Model::Model.new, sql: bad_sql, benchmark_sql: valid)
      spec = OpenstudioStandards::QAQC::QAQCRunner.checklist_specs(:qc_benchmark, target_standard: '90.1-2013').last
      runner.run_checks([spec])
      assert_equal(:error, runner.all_flags.last.severity)
      assert_includes(runner.all_flags.last.message, 'Error prevented QAQC check')
    end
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
      assert_equal('90.1-2013', captured[:template])
      assert_equal('Electricity', captured[:options][:heating_fuel])
      refute(captured[:options].key?(:cooling_fuel))
      assert_equal(result[:run_dir], captured[:options][:sizing_run_directory])
      refute_empty(result[:model].getSpaces)
      assert_equal(OpenstudioStandards::Weather.model_get_full_weather_file_path(source).get.to_s,
                   OpenstudioStandards::Weather.model_get_full_weather_file_path(result[:model]).get.to_s)
      assert_equal('ASHRAE 169-2013-4A', captured[:options][:climate_zone])
      assert(source.sqlFile.empty?)
    end
  end
end
