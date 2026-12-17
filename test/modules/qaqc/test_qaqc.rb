require_relative '../../helpers/minitest_helper'

class TestQAQC < Minitest::Test
  def setup
    @qaqc = OpenstudioStandards::QAQC
    @create = OpenstudioStandards::CreateTypical
    @output_dir = File.join(__dir__, 'output')
    FileUtils.mkdir_p(@output_dir)

    # load model and set up weather file
    template = '90.1-2013'
    climate_zone = 'ASHRAE 169-2013-4A'
    std = Standard.build(template)
    model = std.safe_load_model("#{File.dirname(__FILE__)}/../../../data/geometry/ASHRAEPrimarySchool.osm")
    OpenstudioStandards::Weather.model_set_building_location(model, climate_zone: climate_zone)

    # request additional output variables for QAQC
    vars = []

    # Request output variables for air loop and plant loop supply outlet nodes
    # request all because loops aren't built yet
    vars << ['System Node Temperature', 'Timestep']
    vars << ['System Node Standard Density Volume Flow Rate', 'Timestep']

    # Request equipment part load ratios
    vars << ['Boiler Part Load Ratio', 'Hourly']
    vars << ['Chiller Part Load Ratio', 'Hourly']
    vars << ['Cooling Tower Fan Electric Power', 'Hourly']
    vars << ['Cooling Coil Total Cooling Rate', 'Hourly']
    vars << ['Heating Coil Heating Rate', 'Hourly']
    vars << ['Heating Coil Air Heating Rate', 'Hourly']

    # Zone Air Terminal Sensible Heating Rate
    vars << ['Zone Air Terminal Sensible Cooling Rate', 'Hourly']

    # Ventilation flow rates
    vars << ['Zone Mechanical Ventilation Standard Density Volume Flow Rate', 'Hourly']

    # Request the day type to use in the peak demand window checks
    vars << ['Site Day Type Index', 'Timestep']

    vars.each do |var, freq|
      output_var = OpenStudio::Model::OutputVariable.new(var, model)
      output_var.setReportingFrequency(freq)
    end

    assert(@create.create_typical_building_from_model(model, template, climate_zone: climate_zone,
                                                                       sizing_run_directory: @output_dir))
    assert(std.model_run_simulation_and_log_errors(model, File.join(@output_dir, 'annual_run')))
  end

  def teardown
    @sql.close if @sql&.connectionOpen
  end

  def test_qaqc_checks
    target_standard = '90.1-2013'
    std = Standard.build(target_standard)
    @model = std.safe_load_model(File.join(@output_dir, 'annual_run', 'run', 'in.osm'))
    sql_path = OpenStudio::Path.new(File.join(@output_dir, 'annual_run', 'run', 'eplusout.sql'))
    @sql = OpenStudio::SqlFile.new(sql_path)
    assert(@sql.connectionOpen)
    @model.setSqlFile(@sql)

    # check that the annual run completed and is accessible
    ann_env_pd = nil
    @sql = @model.sqlFile.get
    @sql.availableEnvPeriods.each do |env_pd|
      env_type = @sql.environmentType(env_pd)
      if env_type.is_initialized
        if env_type.get == OpenStudio::EnvironmentType.new('WeatherRunPeriod')
          ann_env_pd = env_pd
          break
        end
      end
    end
    assert(ann_env_pd)

    runner_class = @qaqc::QAQCRunner
    runner = runner_class.new(model: @model, sql: @sql)
    benchmark = runner.run_benchmark(building_type: 'PrimarySchool', template: target_standard, run_parent: @output_dir)
    specs = runner_class.default_check_specs(target_standard).reject { |spec| spec[:method] == :check_calibration }
    runner.run_checks(specs)
    assert_equal(specs.size, runner.check_results.size)
    refute(runner.check_results.any? { |result| (result.status == :skipped) })
    assert(runner.check_results.all? { |result| result.elapsed_seconds && result.elapsed_seconds >= 0 })
    failures = runner.check_results.select { |result| result.status == :execution_error }
    assert_empty(failures, failures.map { |result| "#{result.name}: #{result.execution_error}" }.join("\n"))

    reports = runner.create_report(name: 'Primary School QAQC', output_path: File.join(@output_dir, 'report.html'),
                                   output_format: :both, reference_standard: target_standard)
    html_path = reports[:html]
    csv_path = File.join(@output_dir, 'qaqc_flags.csv')
    json_path = File.join(@output_dir, 'qaqc_flags.json')
    runner.export_csv(csv_path: csv_path)
    runner.export_json(json_path: json_path)

    html = File.read(html_path)
    assert_includes(html, '<html lang="en">')
    assert_includes(html, "Reference standard: #{target_standard}")
    assert_includes(html, 'Time (s)')
    assert_includes(html, 'Annual Site EUI Benchmark Comparison')
    markdown = File.read(reports[:markdown])
    assert_includes(markdown, 'Pre-simulation checks')
    assert_includes(markdown, 'Post-simulation checks')
    assert_includes(markdown, 'Annual Site EUI Benchmark Comparison')
    runner.check_results.each do |result|
      check_name = result.name
      assert_includes(html, ERB::Util.html_escape(check_name))
    end
    rows = CSV.read(csv_path, headers: true)
    data = JSON.parse(File.read(json_path))
    assert_equal(runner.check_results.sum { |result| [result.flags.size, 1].max }, rows.size)
    assert_equal(runner.all_flags.size, data['metadata']['total_flags'])
    assert_equal(runner.all_flags.map { |flag| flag.severity.to_s }, rows.filter_map { |row| row['severity'] })
    assert_equal(runner.all_flags.map(&:message), data['checks'].flat_map { |check| check['flags'].map { |flag| flag['message'] } })
    assert_equal(runner.check_results.map { |result| result.status.to_s }, data['checks'].map { |check| check['status'] })

    metrics = @qaqc.extract_simulation_results(sql: @sql)
    metrics_path = File.join(@output_dir, 'simulation_results.json')
    File.write(metrics_path, JSON.pretty_generate(metrics))
    assert_equal(['floor_area', 'cash_flows', 'annual', 'monthly'], metrics.keys)
    assert_equal('m^2', metrics['floor_area'][:units])
    assert(metrics['floor_area'][:value] > 0)
    cash_flows = metrics.fetch('cash_flows')
    assert_equal(5, cash_flows.size)
    years = cash_flows.first.fetch('years').map { |year| year[:year] }
    assert(years.size > 1)
    assert_equal((years.first..years.last).to_a, years)
    assert(cash_flows.all? { |flow| flow['years'].size == years.size })
    consumption = metrics.fetch('monthly').fetch('consumption')
    water = consumption.fetch('water_systems').fetch('water')
    assert_equal((1..12).to_a, water.fetch('months').map { |month| month[:month] })
    assert_equal('m^3', water.fetch('year')[:units])
    assert_in_delta(water['months'].sum { |month| month[:value] }, water['year'][:value], 0.001)
    electricity = consumption.fetch('lighting_interior').fetch('electricity')
    assert_equal('GJ', electricity.fetch('year')[:units])
    assert_in_delta(electricity['months'].sum { |month| month[:value] }, electricity['year'][:value], 0.001)
    assert_equal(metrics['floor_area'][:value], JSON.parse(File.read(metrics_path)).fetch('floor_area').fetch('value'))
    puts "QAQC review outputs: #{@output_dir}"
  ensure
    benchmark[:sql].close if benchmark && benchmark[:sql].connectionOpen
  end
end
