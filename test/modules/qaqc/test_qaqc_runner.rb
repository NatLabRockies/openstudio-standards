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

  def test_default_check_specs_omits_weather_checks_without_options
    specs = OpenstudioStandards::QAQC::QAQCRunner.default_check_specs('90.1-2013')
    methods = specs.map { |spec| spec[:method] }
    refute_includes(methods, :check_weather_files)
    refute_includes(methods, :check_la_weather_files)
    assert_includes(methods, :check_hvac_efficiency)
  end

  def test_default_check_specs_includes_weather_checks_when_options_given
    specs = OpenstudioStandards::QAQC::QAQCRunner.default_check_specs('90.1-2013', weather_file_options: {}, la_zip_code: '90001')
    methods = specs.map { |spec| spec[:method] }
    assert_includes(methods, :check_weather_files)
    assert_includes(methods, :check_la_weather_files)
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
end
