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
    specs = runner_class.default_check_specs(target_standard).reject { |spec| spec[:method] == :check_calibration }
    runner.run_checks(specs)
    assert_equal(specs.size, runner.check_results.size)
    refute(runner.check_results.any? { |result| result[:skipped] })

    runner.to_report_attribute.saveToXml(OpenStudio::Path.new(File.join(@output_dir, 'report.xml')))
    sections = @qaqc.create_sections_from_check_attributes(runner.check_attribute_vector)
    html_path = @qaqc.create_qaqc_html('', sections, 'Primary School QAQC', output_path: File.join(@output_dir, 'report.html'))
    csv_path = File.join(@output_dir, 'qaqc_flags.csv')
    json_path = File.join(@output_dir, 'qaqc_flags.json')
    runner.export_csv(csv_path: csv_path)
    runner.export_json(json_path: json_path)

    html = File.read(html_path)
    assert_includes(html, '<html lang="en">')
    runner.check_results.each do |result|
      check_name = result[:attribute].valueAsAttributeVector.first.valueAsString
      assert_includes(html, ERB::Util.html_escape(check_name))
    end
    rows = CSV.read(csv_path, headers: true)
    data = JSON.parse(File.read(json_path))
    assert_equal(runner.all_flags.size, rows.size)
    assert_equal(runner.all_flags.size, data['metadata']['total_flags'])
    assert_equal(runner.all_flags.map { |flag| flag.severity.to_s }, rows.map { |row| row['severity'] })
    assert_equal(runner.all_flags.map(&:message), data['flags'].map { |flag| flag['message'] })
    puts "QAQC review outputs: #{@output_dir}"
  end
end
