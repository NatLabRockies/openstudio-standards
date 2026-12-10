require_relative '../../helpers/minitest_helper'

class TestQAQCRunner < Minitest::Test
  def setup
    @model = OpenStudio::Model::Model.new
    @model.getBuilding.setName('Test Building')

    # a plenum zone with people in it, to produce a real structured :error flag from
    # check_plenum_loads (a check that needs only the model, not a completed simulation)
    @plenum_zone = OpenStudio::Model::ThermalZone.new(@model)
    @plenum_zone.setName('Plenum Zone')
    points = OpenStudio::Point3dVector.new
    points << OpenStudio::Point3d.new(0, 0, 0)
    points << OpenStudio::Point3d.new(0, 10, 0)
    points << OpenStudio::Point3d.new(10, 10, 0)
    points << OpenStudio::Point3d.new(10, 0, 0)
    space = OpenStudio::Model::Space.fromFloorPrint(points, 3, @model).get
    space.setThermalZone(@plenum_zone)
    space.setPartofTotalFloorArea(false)
    people_def = OpenStudio::Model::PeopleDefinition.new(@model)
    people_def.setNumberofPeople(5)
    people = OpenStudio::Model::People.new(people_def)
    people.setSpace(space)
  end

  def test_initialize_requires_model
    assert_raises(ArgumentError) { OpenstudioStandards::QAQC::QAQCRunner.new(model: nil) }
  end

  def test_initialize_syncs_context_onto_qaqc_module
    OpenstudioStandards::QAQC::QAQCRunner.new(model: @model, error_backtrace: true, utility_name: 'Test Utility')
    assert_same(@model, OpenstudioStandards::QAQC.instance_variable_get(:@model))
    assert_equal(true, OpenstudioStandards::QAQC.instance_variable_get(:@error_backtrace))
    assert_equal('Test Utility', OpenstudioStandards::QAQC.instance_variable_get(:@utility_name))
  end

  def test_sql_available_is_false_without_sql
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    refute(runner.sql_available?)
  end

  def test_run_check_captures_structured_flag_fields
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2013')

    flags = runner.all_flags
    assert_equal(1, flags.size)
    flag = flags.first
    assert_equal(:error, flag.severity)
    assert_equal('ThermalZone', flag.object_type)
    assert_equal('Plenum Zone', flag.object_name)
    assert_equal('check_plenum_loads', flag.check_method)
    refute_nil(flag.suggested_fix)
  end

  def test_run_check_skips_sql_required_check_when_sql_missing
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    attribute = runner.run_check(:check_eui, 'Energy Use Intensity', '90.1-2013')

    result = runner.check_results.last
    assert_equal(true, result[:skipped])
    assert_equal(1, runner.flags_by_check_method('check_eui').size)
    assert_equal(:info, runner.flags_by_check_method('check_eui').first.severity)

    # the skip is still visible in the raw attribute, not silently dropped
    check_name = attribute.valueAsAttributeVector.first.valueAsString
    assert_equal('check_eui', check_name)
  end

  def test_run_check_requires_sql_override_forces_the_real_check_to_run
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    # check_eui is sql-required by default; forcing requires_sql: false makes it actually call
    # the check (which will itself rescue the missing sql file and raise its own :error flag,
    # rather than being skipped by QAQCRunner's prerequisite system)
    runner.run_check(:check_eui, 'Energy Use Intensity', '90.1-2013', requires_sql: false)

    result = runner.check_results.last
    assert_equal(false, result[:skipped])
  end

  def test_run_checks_batch_runs_each_spec_in_order
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    specs = [
      { method: :check_plenum_loads, category: 'General', args: ['90.1-2013'] },
      { method: :check_occupied_zones_conditioned, category: 'General', args: ['90.1-2013'] }
    ]
    attributes = runner.run_checks(specs)

    assert_equal(2, attributes.size)
    assert_equal(2, runner.check_results.size)
    assert_equal('check_plenum_loads', runner.check_results[0][:method])
    assert_equal('check_occupied_zones_conditioned', runner.check_results[1][:method])
  end

  def test_flag_filtering_methods
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2013')
    runner.run_check(:check_eui, 'Energy Use Intensity', '90.1-2013')

    assert_equal(1, runner.flags_by_severity(:error).size)
    assert_equal(1, runner.flags_by_severity('info').size)
    assert_equal(1, runner.flags_by_object('ThermalZone', 'Plenum Zone').size)
    assert_equal(0, runner.flags_by_object('ThermalZone', 'Nonexistent Zone').size)
    assert_equal(1, runner.flags_by_category('General').size)
    assert_equal(0, runner.flags_by_category('Nonexistent Category').size)
    assert_equal(1, runner.flags_by_check_method(:check_plenum_loads).size)
  end

  def test_all_check_attributes_are_backward_compatible_with_existing_html_reporting
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2013')

    # the existing HTML reporting method (unchanged by this work) must still accept a runner's
    # aggregated check attributes exactly as it accepts a manually built check_elems vector
    sections = OpenstudioStandards::QAQC.create_sections_from_check_attributes(runner.check_attribute_vector)
    refute_empty(sections)
  end

  def test_to_report_attribute_matches_manual_summary_report_structure
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2013')

    report_attribute = runner.to_report_attribute
    assert_equal('summary_report', report_attribute.name)
    checks = report_attribute.valueAsAttributeVector.first.valueAsAttributeVector.first.valueAsAttributeVector
    assert_equal(1, checks.size)
  end

  def test_default_check_specs_includes_site_checks
    specs = OpenstudioStandards::QAQC::QAQCRunner.default_check_specs('90.1-2013')
    methods = specs.map { |spec| spec[:method] }
    assert_includes(methods, :check_site_location_matches_weather_file)
    assert_includes(methods, :check_design_day_weather_file_alignment)
    assert_includes(methods, :check_climate_zone_matches_weather_file)
    assert_includes(methods, :check_weather_file_anomalies)
    assert_includes(methods, :check_water_mains_temperature)
    assert_includes(methods, :check_ground_temperatures_set)
    assert_includes(methods, :check_hvac_efficiency)
    refute_includes(methods, :check_weather_files)
  end

  def test_checklists_partition_default_checks_and_identify_requirements
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    qa = runner_class.checklist_specs(:qa, target_standard: '90.1-2013')
    qc = runner_class.checklist_specs(:qc_basic, target_standard: '90.1-2013')
    benchmark = runner_class.checklist_specs(:qc_benchmark, target_standard: '90.1-2013')
    calibration = runner_class.checklist_specs(:calibration, target_standard: '90.1-2013')
    defaults = runner_class.default_check_specs('90.1-2013').map { |spec| spec[:method] }

    assert_empty(qa.map { |spec| spec[:method] } & qc.map { |spec| spec[:method] })
    assert_equal(defaults.sort, (qa + benchmark[0...-1] + calibration).map { |spec| spec[:method] }.sort)
    assert(qa.all? { |spec| spec[:phase] == :pre_simulation && !spec[:requires_sql] })
    assert(qc.all? { |spec| spec[:phase] == :post_simulation && spec[:prerequisites].include?(:simulation_sql) })
    assert_includes(qa.map { |spec| spec[:method] }, :check_air_loop_fan_power)
    assert_includes(qc.map { |spec| spec[:method] }, :check_air_loop_temperatures)
    assert_includes(calibration.first[:prerequisites], :utility_bills)
    assert_equal(qc, runner_class.checklist_specs('qc', target_standard: '90.1-2013'))
  end

  def test_icc_internal_loads_move_to_qc_and_require_sql
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    qa = runner_class.checklist_specs(:qa, target_standard: 'ICC IECC 2015')
    qc = runner_class.checklist_specs(:qc_basic, target_standard: 'ICC IECC 2015')
    refute_includes(qa.map { |spec| spec[:method] }, :check_internal_loads)
    spec = qc.find { |item| item[:method] == :check_internal_loads }
    refute_nil(spec)
    assert(spec[:requires_sql])
    runner = runner_class.new(model: @model)
    runner.run_checks([spec])
    assert(runner.check_results.last[:skipped])
    assert_includes(runner.all_flags.last.message, 'completed annual simulation')
  end

  def test_qc_basic_reports_missing_simulation_without_running_checks
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    attributes = runner.run_checklist(:qc_basic, target_standard: '90.1-2013')

    refute_empty(attributes)
    assert(runner.check_results.all? { |result| result[:skipped] })
    assert(runner.all_flags.all? { |flag| flag.message.include?('completed annual simulation') })
    assert_equal(attributes.size, runner.to_report_attribute.valueAsAttributeVector.first.valueAsAttributeVector.first.valueAsAttributeVector.size)
  end

  def test_qa_runs_without_simulation_sql
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_checklist(:qa, target_standard: '90.1-2013')
    refute_empty(runner.check_results)
    refute(runner.check_results.any? { |result| result[:skipped] })
    refute_includes(runner.check_results.map { |result| result[:method] }, 'check_eui')
  end

  def test_calibration_reports_missing_utility_bills
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_checklist(:calibration, target_standard: '90.1-2013')
    assert(runner.check_results.last[:skipped])
    assert_includes(runner.all_flags.last.message, 'requires utility bills')
    assert_includes(runner.all_flags.last.message, 'completed annual simulation')
  end

  def test_benchmark_checklist_extends_basic_and_reports_missing_sql
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    basic = runner_class.checklist_specs(:qc_basic, target_standard: '90.1-2013')
    benchmark = runner_class.checklist_specs(:qc_benchmark, target_standard: '90.1-2013')
    assert_equal(basic, benchmark.select { |spec| basic.include?(spec) })
    eui_specs = benchmark.select { |spec| [:check_eui, :check_eui_by_end_use].include?(spec[:method]) }
    assert_equal([:check_eui, :check_eui_by_end_use], eui_specs.map { |spec| spec[:method] })
    assert_empty(basic.map { |spec| spec[:method] } & eui_specs.map { |spec| spec[:method] })
    assert(eui_specs.all? { |spec| spec[:purposes].include?(:benchmark_comparison) })
    assert(eui_specs.all? { |spec| spec[:prerequisites].include?(:prototype_targets) && !spec[:prerequisites].include?(:benchmark_sql) })
    runner = runner_class.new(model: @model)
    runner.run_checks([benchmark.last])
    assert(runner.check_results.last[:skipped])
    assert_includes(runner.all_flags.last.message, 'benchmark sql file')
    assert_includes(runner.all_flags.last.message, 'simulation sql file')

    runner.benchmark_sql = Struct.new(:connectionOpen).new(false)
    runner.run_checks([benchmark.last])
    assert_includes(runner.all_flags.last.message, 'benchmark sql file')

    runner.benchmark_sql = Struct.new(:connectionOpen).new(true)
    runner.run_checks([benchmark.last])
    assert(runner.check_results.last[:skipped])
    assert_includes(runner.all_flags.last.message, 'completed annual simulation')
    refute_includes(runner.all_flags.last.message, 'benchmark sql file')
    assert_includes(runner.export_json, 'completed annual simulation')
  end

  def test_prototype_eui_checks_do_not_require_benchmark_sql
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    specs = runner_class.checklist_specs(:qc_benchmark, target_standard: '90.1-2013').select do |spec|
      [:check_eui, :check_eui_by_end_use].include?(spec[:method])
    end
    sql = Struct.new(:connectionOpen).new(true)
    runner = runner_class.new(model: @model, sql: sql)
    check = OpenStudio::Attribute.new('check', OpenStudio::AttributeVector.new)
    OpenstudioStandards::QAQC.stub(:check_eui, check) do
      OpenstudioStandards::QAQC.stub(:check_eui_by_end_use, check) do
        runner.run_checks(specs)
      end
    end
    assert_equal(2, runner.check_results.size)
    refute(runner.check_results.any? { |result| result[:skipped] })
  end

  def test_checklists_respect_model_sql_connection
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    spec = runner_class.checklist_specs(:qc_basic, target_standard: '90.1-2013').find do |item|
      item[:method] == :check_air_loop_temperatures
    end
    sql = Struct.new(:connectionOpen, :path).new(true, 'simulation.sql')
    optional_sql = Struct.new(:get) do
      def empty?
        false
      end
    end
    runner = runner_class.new(model: @model, sql: sql)
    runner.run_checks([spec])
    assert(runner.check_results.last[:skipped])
    assert_includes(runner.all_flags.last.message, 'connected to the model')

    other_sql = Struct.new(:connectionOpen, :path).new(true, 'different.sql')
    @model.stub(:sqlFile, optional_sql.new(other_sql)) do
      runner.run_checks([spec])
      assert(runner.check_results.last[:skipped])
      assert_includes(runner.all_flags.last.message, 'different simulation sql files')
    end

    @model.stub(:sqlFile, optional_sql.new(sql)) do
      inferred = runner_class.new(model: @model)
      check = OpenStudio::Attribute.new('check', OpenStudio::AttributeVector.new)
      OpenstudioStandards::QAQC.stub(:check_air_loop_temperatures, check) do
        inferred.run_checks([spec])
      end
      assert_same(sql, inferred.sql)
      refute(inferred.check_results.last[:skipped])
    end
  end

  def test_ashrae_alignment_is_limited_and_validates_standard
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    specs = runner_class.checklist_specs(:ashrae_90_1, target_standard: '90.1-2013')
    assert_equal(%i[check_envelope_conductance check_hvac_efficiency], specs.map { |spec| spec[:method] })
    assert(specs.all? { |spec| spec[:purposes].include?(:standards_alignment) })
    assert_raises(ArgumentError) { runner_class.checklist_specs(:ashrae_90_1, target_standard: 'NECB2011') }
    assert_raises(ArgumentError) { runner_class.checklist_specs(:qa, target_standard: 'not-a-standard') }
    assert_raises(ArgumentError) { runner_class.checklist_specs(:not_a_checklist, target_standard: '90.1-2013') }
  end

  def test_export_json_and_csv_include_structured_fields
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2013')

    json_text = runner.export_json
    parsed = JSON.parse(json_text)
    assert_equal(1, parsed['metadata']['total_flags'])
    assert_equal('ThermalZone', parsed['flags'].first['object_type'])

    csv_text = runner.export_csv
    lines = csv_text.lines
    assert_equal("severity,message,object_type,object_name,check_method,standard,actual_value,expected_value,suggested_fix\n", lines[0])
    assert_includes(lines[1], 'ThermalZone')
  end

  def test_export_json_and_csv_write_to_file_when_path_given
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2013')

    json_path = File.join(Dir.tmpdir, "qaqc_runner_test_#{Process.pid}.json")
    csv_path = File.join(Dir.tmpdir, "qaqc_runner_test_#{Process.pid}.csv")
    begin
      runner.export_json(json_path: json_path)
      runner.export_csv(csv_path: csv_path)
      assert(File.exist?(json_path))
      assert(File.exist?(csv_path))
    ensure
      File.delete(json_path) if File.exist?(json_path)
      File.delete(csv_path) if File.exist?(csv_path)
    end
  end
end

class TestQAQCFlagRecordingRegistry < Minitest::Test
  Flag = OpenstudioStandards::QAQC::QAQCFlag

  def teardown
    Flag.stop_recording!
  end

  def test_recording_defaults_to_off_and_does_not_grow_the_registry
    Flag.stop_recording!
    before = Flag.recorded_flags.size
    Flag.new(severity: :warning, message: 'not recorded')
    assert_equal(before, Flag.recorded_flags.size)
  end

  def test_start_recording_clears_and_captures_new_flags
    Flag.start_recording!
    Flag.new(severity: :error, message: 'flag one')
    Flag.new(severity: :warning, message: 'flag two')
    assert_equal(2, Flag.recorded_flags.size)
  end

  def test_start_recording_again_clears_previous_registry_contents
    Flag.start_recording!
    Flag.new(severity: :error, message: 'flag one')
    Flag.start_recording!
    assert_equal(0, Flag.recorded_flags.size)
  end

  def test_stop_recording_stops_capturing_but_keeps_existing_registry_contents
    Flag.start_recording!
    Flag.new(severity: :error, message: 'flag one')
    Flag.stop_recording!
    assert_equal(1, Flag.recorded_flags.size)
    Flag.new(severity: :error, message: 'flag two')
    assert_equal(1, Flag.recorded_flags.size)
  end
end

class TestQAQCReportingExport < Minitest::Test
  def build_check_attribute(name, category, description, flag_texts)
    check_elems = OpenStudio::AttributeVector.new
    check_elems << OpenStudio::Attribute.new('name', name)
    check_elems << OpenStudio::Attribute.new('category', category)
    check_elems << OpenStudio::Attribute.new('description', description)
    flag_texts.each { |text| check_elems << OpenStudio::Attribute.new('flag', text) }
    OpenStudio::Attribute.new('check', check_elems)
  end

  def test_create_csv_from_check_attributes_works_without_a_qaqc_runner
    check_elems = OpenStudio::AttributeVector.new
    check_elems << build_check_attribute('Envelope R-Value', 'Envelope', 'Check envelope.', ['[ERROR] Wall U-value too high.'])
    check_elems << build_check_attribute('EUI', 'Energy Use Intensity', 'Check EUI.', [])

    csv_text = OpenstudioStandards::QAQC.create_csv_from_check_attributes(check_elems)
    lines = csv_text.lines
    assert_equal("check_name,category,description,severity,message\n", lines[0])
    assert_includes(lines[1], 'error')
    assert_includes(lines[1], 'Wall U-value too high')
    assert_includes(lines[2], 'EUI')
  end

  def test_create_json_from_check_attributes_works_without_a_qaqc_runner
    check_elems = OpenStudio::AttributeVector.new
    check_elems << build_check_attribute('Envelope R-Value', 'Envelope', 'Check envelope.', ['[WARNING] Wall U-value high.'])

    json_text = OpenstudioStandards::QAQC.create_json_from_check_attributes(check_elems)
    parsed = JSON.parse(json_text)
    assert_equal(1, parsed['metadata']['total_checks'])
    assert_equal(1, parsed['metadata']['total_flags'])
    assert_equal('warning', parsed['checks'].first['flags'].first['severity'])
  end

  def test_html_sections_log_and_color_flags_by_severity
    checks = [
      build_check_attribute('Errors', 'General', 'Error check', ['[ERROR] Failed']),
      build_check_attribute('Warnings', 'General', 'Warning check', ['[WARNING] Review']),
      build_check_attribute('Info', 'General', 'Info check', ['[INFO] Skipped']),
      build_check_attribute('Legacy', 'General', 'Legacy check', ['Review this']),
      build_check_attribute('Passed', 'General', 'Passing check', [])
    ]
    messages = []
    logger = ->(level, _channel, message) { messages << [level, message] }
    sections = nil
    OpenStudio.stub(:logFree, logger) do
      sections = OpenstudioStandards::QAQC.create_sections_from_check_attributes(checks)
    end
    assert_includes(messages, [OpenStudio::Error, 'Errors - [ERROR] Failed'])
    assert_includes(messages, [OpenStudio::Warn, 'Warnings - [WARNING] Review'])
    assert_includes(messages, [OpenStudio::Info, 'Info - [INFO] Skipped'])
    assert_includes(messages, [OpenStudio::Warn, 'Legacy - Review this'])
    colors = sections.first[:tables].first[:data_color].map { |row| row[2] }
    assert_equal(['indianred', 'khaki', 'lightblue', 'khaki', 'lightgreen'], colors)
    assert_equal(['INFO', '[INFO] Skipped'], sections[3][:tables].first[:data].first)
  end

  def test_default_html_template_escapes_content_and_writes_requested_path
    checks = [build_check_attribute('Check <zone>', 'A&B', 'Description <tag>', ['[WARNING] <script>alert("flag")</script>'])]
    sections = OpenstudioStandards::QAQC.create_sections_from_check_attributes(checks)
    Dir.mktmpdir('qaqc-html-') do |dir|
      path = File.join(dir, 'review.html')
      result = OpenstudioStandards::QAQC.create_qaqc_html('', sections, 'QAQC <review>', output_path: path)
      assert_equal(path, result)
      html = File.read(path)
      assert_includes(html, '<title>QAQC &lt;review&gt;</title>')
      assert_includes(html, 'Check &lt;zone&gt;')
      assert_includes(html, 'A&amp;B')
      assert_includes(html, '&lt;script&gt;')
      refute_includes(html, '<script>')
      assert_includes(html, 'background-color: khaki')
    end
  end

  def test_custom_html_template_and_default_output_path_remain_supported
    Dir.mktmpdir('qaqc-html-') do |dir|
      template = File.join(dir, 'custom.erb')
      File.write(template, '<h1><%= ERB::Util.html_escape(@name) %></h1><p><%= @sections.size %></p>')
      Dir.chdir(dir) do
        path = OpenstudioStandards::QAQC.create_qaqc_html(template, [], 'Custom')
        assert_equal('./report.html', path)
        assert_equal('<h1>Custom</h1><p>0</p>', File.read(path))
      end
    end
  end
end
