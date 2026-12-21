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

  def test_split_load_checks_compare_space_type_values_and_identify_their_basis
    model = OpenStudio::Model::Model.new
    points = OpenStudio::Point3dVector.new
    [[0, 0], [0, 10], [10, 10], [10, 0]].each { |x, y| points << OpenStudio::Point3d.new(x, y, 0) }
    space = OpenStudio::Model::Space.fromFloorPrint(points, 3, model).get
    space_type = OpenStudio::Model::SpaceType.new(model)
    space_type.setName('Office')
    space.setSpaceType(space_type)
    lighting_definition = OpenStudio::Model::LightsDefinition.new(model)
    lighting_definition.setWattsperSpaceFloorArea(10.0)
    OpenStudio::Model::Lights.new(lighting_definition).setSpaceType(space_type)
    data = { 'lighting_per_area' => 0.0, 'electric_equipment_per_area' => 1.0,
             'gas_equipment_per_area' => 0.0, 'occupancy_per_area' => nil }
    reference = Object.new
    reference.define_singleton_method(:standards_data) { { 'space_types' => [] } }
    reference.define_singleton_method(:space_type_get_standards_data) { |_space_type| data }
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: model)

    Standard.stub(:build, reference) do
      lighting = runner.run_check(:check_interior_lighting, 'Interior Lighting')
      assert_equal(:findings, lighting.status)
      assert_equal(0.0, lighting.flags.first.expected_value)
      assert_includes(lighting.reference_basis, 'Typical building defaults (90.1-2019 dataset)')
      refute_nil(lighting.flags.first.suggested_fix)
      standard = runner.run_check(:check_interior_lighting, 'Interior Lighting', '90.1-2013', standard_comparison: true)
      assert_equal('Standard screening (90.1-2013)', standard.reference_basis)
      assert_equal('90.1-2013', standard.flags.first.standard)
      OpenStudio::Model::Lights.new(lighting_definition).setSpace(space)
      direct = runner.run_check(:check_interior_lighting, 'Interior Lighting')
      assert_in_delta(lighting.flags.first.actual_value * 2, direct.flags.first.actual_value, 0.0001)
      electric = runner.run_check(:check_electric_equipment, 'Electric Equipment')
      assert_equal(:findings, electric.status)
      gas = runner.run_check(:check_gas_equipment, 'Gas Equipment')
      assert_equal(:passed, gas.status)
      occupancy = runner.run_check(:check_occupancy, 'Occupancy')
      assert_equal(:info, occupancy.flags.first.severity)
      assert_includes(occupancy.flags.first.message, 'not assessed')
      second_space = OpenStudio::Model::Space.fromFloorPrint(points, 3, model).get
      second_space.setSpaceType(space_type)
      zone = OpenStudio::Model::ThermalZone.new(model)
      zone.setMultiplier(3)
      second_space.setThermalZone(zone)
      weighted = runner.run_check(:check_interior_lighting, 'Interior Lighting')
      assert_in_delta(lighting.flags.first.actual_value * 1.25, weighted.flags.first.actual_value, 0.0001)
    end
    bad = runner.run_check(:check_interior_lighting, 'Interior Lighting', '90.1-2019', min_pass_pct: -1)
    assert_equal(:execution_error, bad.status)
    invalid = runner.run_check(:check_interior_lighting, 'Interior Lighting', 'not-a-template')
    assert_equal(:execution_error, invalid.status)
  end

  def test_missing_icc_space_type_dataset_is_reported_as_unassessed
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    [:check_interior_lighting, :check_electric_equipment, :check_gas_equipment,
     :check_occupancy, :check_internal_loads_schedules].each do |method|
      result = runner.run_check(method, 'Loads', 'ICC IECC 2015')
      refute_equal(:execution_error, result.status, result.execution_error)
      assert(result.flags.any? { |flag| flag.severity == :info && flag.message.include?('not assessed') })
    end
  end

  def test_split_check_specs_and_report_reference_metadata
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    qa = runner.class.checklist_specs(:qa)
    lighting_spec = qa.find { |spec| spec[:method] == :check_interior_lighting }
    assert_equal(['90.1-2019'], lighting_spec[:args])
    refute(lighting_spec.fetch(:kwargs, {})[:standard_comparison])
    screening = runner.class.checklist_specs(:ashrae_90_1, target_standard: '90.1-2013')
    assert(screening.find { |spec| spec[:method] == :check_interior_lighting }[:kwargs][:standard_comparison])
    result = runner.run_checks([lighting_spec]).first
    assert_equal('Typical building defaults (90.1-2019 dataset)', result.reference_basis)
    assert_equal(result.reference_basis, JSON.parse(runner.export_json)['checks'].first['reference_basis'])
    assert_equal(result.reference_basis, CSV.parse(runner.export_csv, headers: true).first['reference_basis'])
    sections = OpenstudioStandards::QAQC.create_sections_from_check_results([result], model: @model)
    model_table = sections.first[:tables].first
    assert_equal('Reference Basis', sections.first[:title])
    assert_includes(model_table[:data], ['Model', 'Test Building'])
    assert_includes(model_table[:data].map(&:first), 'Floor area')
    assert_includes(sections[1][:tables].first[:header], 'Reference basis')
  end

  def test_cooling_capacity_low_capacity_thresholds
    model = OpenStudio::Model::Model.new
    air_loop = OpenStudio::Model::AirLoopHVAC.new(model)
    air_loop.setDesignSupplyAirFlowRate(1.0)
    coil = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(model)
    coil.addToNode(air_loop.supplyOutletNode)
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: model)
    floor_area = 100.0
    area_ft2 = OpenStudio.convert(floor_area, 'm^2', 'ft^2').get

    OpenstudioStandards::HVAC.stub(:air_loop_hvac_floor_area, floor_area) do
      { 1199.0 => nil, 1201.0 => :warning, 1999.0 => :warning, 2001.0 => :error }.each do |ratio, severity|
        capacity = OpenStudio.convert(area_ft2 / ratio * 12_000.0, 'Btu/h', 'W').get
        coil.setRatedTotalCoolingCapacity(capacity)
        result = runner.run_check(:check_hvac_capacity, 'HVAC', '90.1-2013', requires_sql: false)
        refute_equal(:execution_error, result.status, result.execution_error)
        flags = result.flags.select { |flag| flag.message.include?('Cooling Capacity') }
        if severity.nil?
          assert_empty(flags)
        else
          assert_equal(1, flags.size)
          assert_equal(severity, flags.first.severity)
          assert_equal(severity == :warning ? 1200.0 : 2000.0, flags.first.expected_value)
          assert_in_delta(ratio, flags.first.actual_value, 0.01)
        end
      end
    end
  end

  def test_efficiency_checks_report_missing_capacity_as_info
    coil = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(@model)
    coil.setName('Unsized DX Coil')
    fan = OpenStudio::Model::FanConstantVolume.new(@model)
    fan.setName('Unsized Fan')
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)

    [:check_hvac_efficiency, :check_hvac_part_load_efficiency].each do |method|
      result = runner.run_check(method, 'HVAC', '90.1-2019')
      refute_equal(:execution_error, result.status)
      flag = result.flags.find { |item| item.object_name == 'Unsized DX Coil' }
      refute_nil(flag)
      assert_equal(:info, flag.severity)
      assert_includes(flag.message, 'connect simulation SQL')
      if method == :check_hvac_efficiency
        fan_flag = result.flags.find { |item| item.object_name == 'Unsized Fan' }
        refute_nil(fan_flag)
        assert_equal(:info, fan_flag.severity)
      end
    end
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
    returned_result = runner.run_check(:check_eui, 'Energy Use Intensity', '90.1-2013')

    result = runner.check_results.last
    assert_equal(true, result.status == :skipped)
    assert_equal(1, runner.flags_by_check_method('check_eui').size)
    assert_equal(:info, runner.flags_by_check_method('check_eui').first.severity)

    assert_same(result, returned_result)
    assert_equal('check_eui', returned_result.name)
    assert_nil(returned_result.elapsed_seconds)
  end

  def test_runner_records_execution_time_for_passes_and_failures
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    times = [10.0, 11.25, 20.0, 20.5]
    Process.stub(:clock_gettime, ->(_clock) { times.shift }) do
      result = runner.run_check(:check_plenum_loads, 'General', '90.1-2013')
      assert_equal(1.25, result.elapsed_seconds)
      failed = runner.run_check(:nonexistent_check, 'General')
      assert_equal(:execution_error, failed.status)
      assert_equal(0.5, failed.elapsed_seconds)
    end
    skipped = runner.run_check(:check_eui, 'Energy Use Intensity', '90.1-2013')
    assert_nil(skipped.elapsed_seconds)

    sections = OpenstudioStandards::QAQC.create_sections_from_check_results(runner.check_results)
    summaries = sections.map { |section| section[:tables].first }
    assert(summaries.all? { |summary| summary[:header].include?('Time (s)') })
    times_by_name = summaries.flat_map { |summary| summary[:data] }.to_h { |row| [row[0], row[5]] }
    assert_equal('1.250', times_by_name['Plenum Loads'])
    assert_equal('0.500', times_by_name['nonexistent_check'])
    assert_equal('N/A', times_by_name['check_eui'])
    assert_equal([1.25, 0.5, nil], JSON.parse(runner.export_json)['checks'].map { |check| check['elapsed_seconds'] })
    assert_equal(['1.25', '0.5', nil], CSV.parse(runner.export_csv, headers: true).map { |row| row['elapsed_seconds'] })
  end

  def test_run_check_requires_sql_override_forces_the_real_check_to_run
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model, benchmark_sql: Struct.new(:connectionOpen).new(true))
    # check_eui is sql-required by default; forcing requires_sql: false makes it actually call
    # the check (which will itself rescue the missing sql file and raise its own :error flag,
    # rather than being skipped by QAQCRunner's prerequisite system)
    runner.run_check(:check_eui, 'Energy Use Intensity', '90.1-2013', requires_sql: false)

    result = runner.check_results.last
    assert_equal(false, result.status == :skipped)
  end

  def test_run_checks_batch_runs_each_spec_in_order
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    specs = [
      { method: :check_plenum_loads, category: 'General', args: ['90.1-2013'] },
      { method: :check_occupied_zones_conditioned, category: 'General', args: ['90.1-2013'] }
    ]
    results = runner.run_checks(specs)

    assert_equal(2, results.size)
    assert_equal(2, runner.check_results.size)
    assert_equal('check_plenum_loads', runner.check_results[0].check_method)
    assert_equal('check_occupied_zones_conditioned', runner.check_results[1].check_method)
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

  def test_check_results_supply_html_reporting
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2013')

    sections = OpenstudioStandards::QAQC.create_sections_from_check_results(runner.check_results)
    refute_empty(sections)
  end

  def test_report_groups_checks_by_phase_including_skips_and_custom_specs
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_checks([
                        { method: :check_plenum_loads, category: 'General' },
                        { method: :check_eui, category: 'Energy', args: ['90.1-2019'] },
                        { method: :check_internal_loads, category: 'Loads', args: ['ICC IECC 2015'], requires_standard: true,
                          prerequisites: [:simulation_sql], requires_sql: true },
                        { method: :custom_check, category: 'Custom', phase: :pre_simulation },
                        { method: :other_check, category: 'Custom' }
                      ])
    assert_equal([:pre_simulation, :post_simulation, :post_simulation, :pre_simulation, nil],
                 runner.check_results.map(&:phase))
    sections = OpenstudioStandards::QAQC.create_sections_from_check_results(runner.check_results)
    rows = sections.to_h { |section| [section[:title], section[:tables].first[:data].map(&:first)] }
    assert_equal(['Plenum Loads', 'custom_check'], rows.fetch('Pre-simulation checks'))
    assert_equal(['check_eui', 'check_internal_loads'], rows.fetch('Post-simulation checks'))
    assert_equal(['other_check'], rows.fetch('Checks with unspecified phase'))
    assert_raises(ArgumentError) { runner.run_checks([{ method: :custom_check, category: 'Custom', phase: :invalid }]) }
  end

  def test_runner_writes_selected_report_formats_and_escapes_markdown
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2019')
    runner.run_check(:check_eui, 'Energy', '90.1-2019')
    runner.check_results.first.flags.first.message.replace("Room | <script>bad</script>\nsecond line")
    Dir.mktmpdir('qaqc-report-') do |dir|
      path = File.join(dir, 'review.html')
      assert_equal({ html: path }, runner.create_report(output_path: path, reference_standard: '90.1-2019'))
      refute(File.exist?(File.join(dir, 'review.md')))
      markdown_path = File.join(dir, 'review.md')
      assert_equal({ markdown: markdown_path }, runner.create_report(output_path: path, output_format: :markdown))
      markdown = File.read(markdown_path)
      assert_includes(markdown, '**Reference standard:** Not specified')
      assert_includes(markdown, '## Pre-simulation checks')
      assert_includes(markdown, '## Post-simulation checks')
      assert_includes(markdown, 'Room \| &lt;script&gt;bad&lt;/script&gt;<br>second line')
      both = runner.create_report(output_path: File.join(dir, 'both'), output_format: 'both',
                                  reference_standard: '90.1-2019')
      assert_equal([:html, :markdown], both.keys)
      [both[:html], both[:markdown]].each do |report|
        text = File.read(report)
        assert_includes(text, '90.1-2019')
        assert_includes(text, 'Pre-simulation checks')
        assert_includes(text, 'Post-simulation checks')
        assert_includes(text, 'Plenum Loads')
      end
      assert_includes(File.read(both[:html]), 'check_eui')
      assert_includes(File.read(both[:markdown]), 'check\_eui')
      assert_raises(ArgumentError) { runner.create_report(output_path: path, output_format: :pdf) }
      assert_raises(ArgumentError) { runner.create_report(output_path: File.join(dir, 'bad.pdf')) }
    end
  end

  def test_results_retain_metadata_and_flag_objects_without_a_recording_registry
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_check(:check_plenum_loads, 'General', '90.1-2013')

    check = runner.check_results.first
    assert_equal('Plenum Loads', check.name)
    assert_equal(:findings, check.status)
    assert_same(check.flags.first, runner.all_flags.first)
    assert_equal('Plenum Zone', check.flags.first.object_name)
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

  def test_checklists_skip_standard_dependent_checks_without_a_target_standard
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    specs = runner_class.checklist_specs(:qa)
    runner = runner_class.new(model: @model)
    envelope_spec = specs.find { |spec| spec[:method] == :check_envelope_conductance }
    generic_specs = specs.select do |spec|
      [:check_plenum_loads, :check_schedule_coordination, :check_occupied_zones_conditioned].include?(spec[:method])
    end

    refute_nil(envelope_spec)
    assert(envelope_spec[:requires_standard])
    skipped = runner.run_checks([envelope_spec]).first
    assert_equal(:skipped, skipped.status)
    assert_equal(:info, skipped.flags.first.severity)
    assert_includes(skipped.skip_reason, 'no standard was provided')

    assert_equal(3, generic_specs.size)
    assert(generic_specs.none? { |spec| spec[:requires_standard] })
    generic_results = runner.run_checks(generic_specs)
    assert(generic_results.all? { |result| result.status != :skipped && result.status != :execution_error })
  end

  def test_checklists_partition_default_checks_and_identify_requirements
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    qa = runner_class.checklist_specs(:qa, target_standard: '90.1-2013')
    qc = runner_class.checklist_specs(:qc_basic, target_standard: '90.1-2013')
    benchmark = runner_class.checklist_specs(:qc_benchmark, target_standard: '90.1-2013')
    calibration = runner_class.checklist_specs(:calibration, target_standard: '90.1-2013')
    defaults = runner_class.default_check_specs('90.1-2013').map { |spec| spec[:method] }

    assert_empty(qa.map { |spec| spec[:method] } & qc.map { |spec| spec[:method] })
    assert_equal(defaults.sort, (qa + benchmark + calibration).map { |spec| spec[:method] }.sort)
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
    assert(runner.check_results.last.status == :skipped)
    assert_includes(runner.all_flags.last.message, 'completed annual simulation')
  end

  def test_qc_basic_reports_missing_simulation_without_running_checks
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    results = runner.run_checklist(:qc_basic, target_standard: '90.1-2013')

    refute_empty(results)
    assert(runner.check_results.all? { |result| (result.status == :skipped) })
    assert(runner.all_flags.all? { |flag| flag.message.include?('completed annual simulation') })
    assert_equal(results, runner.check_results)
  end

  def test_qa_runs_without_simulation_sql
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_checklist(:qa, target_standard: '90.1-2013')
    refute_empty(runner.check_results)
    refute(runner.check_results.any? { |result| (result.status == :skipped) })
    refute_includes(runner.check_results.map(&:check_method), 'check_eui')
  end

  def test_calibration_reports_missing_utility_bills
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    runner.run_checklist(:calibration, target_standard: '90.1-2013')
    assert(runner.check_results.last.status == :skipped)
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
    assert(eui_specs.all? { |spec| spec[:prerequisites].include?(:benchmark_sql) })
    peak_spec = benchmark.find { |spec| spec[:method] == :check_heating_cooling_peak_demand }
    refute_nil(peak_spec)
    assert_includes(peak_spec[:prerequisites], :benchmark_sql)
    refute_includes(basic.map { |spec| spec[:method] }, :check_heating_cooling_peak_demand)
    assert_includes(basic.map { |spec| spec[:method] }, :check_annual_lighting_use)
    assert_equal(basic.size + 3, benchmark.size)
    runner = runner_class.new(model: @model)
    runner.run_checks([benchmark.last])
    assert(runner.check_results.last.status == :skipped)
    assert_includes(runner.all_flags.last.message, 'benchmark sql file')
    assert_includes(runner.all_flags.last.message, 'simulation sql file')

    runner.benchmark_sql = Struct.new(:connectionOpen).new(false)
    runner.run_checks([benchmark.last])
    assert_includes(runner.all_flags.last.message, 'benchmark sql file')

    runner.benchmark_sql = Struct.new(:connectionOpen).new(true)
    runner.run_checks([benchmark.last])
    assert(runner.check_results.last.status == :skipped)
    assert_includes(runner.all_flags.last.message, 'completed annual simulation')
    refute_includes(runner.all_flags.last.message, 'benchmark sql file')
    assert_includes(runner.export_json, 'completed annual simulation')
  end

  def test_eui_checks_require_benchmark_sql
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    specs = runner_class.checklist_specs(:qc_benchmark, target_standard: '90.1-2013').select do |spec|
      [:check_eui, :check_eui_by_end_use].include?(spec[:method])
    end
    sql = Struct.new(:connectionOpen).new(true)
    runner = runner_class.new(model: @model, sql: sql)
    runner.run_checks(specs)
    assert(runner.check_results.all? { |result| result.status == :skipped })
    assert(runner.all_flags.all? { |flag| flag.message.include?('benchmark sql file') })
    runner = runner_class.new(model: @model, sql: sql, benchmark_sql: sql)
    check = OpenstudioStandards::QAQC::CheckResult.new(check_method: 'check_air_loop_temperatures')
    OpenstudioStandards::QAQC.stub(:check_eui, check) do
      OpenstudioStandards::QAQC.stub(:check_eui_by_end_use, check) do
        runner.run_checks(specs)
      end
    end
    assert_equal(2, runner.check_results.size)
    refute(runner.check_results.any? { |result| (result.status == :skipped) })
  end

  def test_efficiency_check_uses_numeric_cooling_coil_cops
    single_speed_coil = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(@model)
    single_speed_coil.setRatedTotalCoolingCapacity(10_000.0)
    two_speed_coil = OpenStudio::Model::CoilCoolingDXTwoSpeed.new(@model)
    two_speed_coil.setRatedHighSpeedTotalCoolingCapacity(10_000.0)
    standard = Object.new
    def standard.coil_cooling_dx_single_speed_standard_minimum_cop(_coil)
      3.0
    end
    def standard.coil_cooling_dx_two_speed_standard_minimum_cop(_coil)
      3.0
    end
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    Standard.stub(:build, standard) { runner.run_check(:check_hvac_efficiency, 'HVAC', '90.1-2013') }
    assert_equal(:passed, runner.check_results.last.status, runner.check_results.last.execution_error)
  end

  def test_part_load_check_reaches_qaqc_helpers
    boiler = OpenStudio::Model::BoilerHotWater.new(@model)
    optional = Struct.new(:get) do
      def empty?
        false
      end
      def is_initialized
        true
      end
    end
    sql = Object.new
    sql.define_singleton_method(:connectionOpen) { true }
    sql.define_singleton_method(:availableEnvPeriods) { ['Annual'] }
    sql.define_singleton_method(:environmentType) { |_| optional.new(OpenStudio::EnvironmentType.new('WeatherRunPeriod')) }
    sql.define_singleton_method(:timeSeries) { |*_| optional.new(Struct.new(:values).new([0.0, 0.0, 0.0])) }
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model, sql: sql)
    result = runner.run_check(:check_hvac_equipment_part_load_ratios, 'HVAC')
    assert_equal(:findings, result.status, result.execution_error)
    flag = result.flags.find { |item| item.object_name == boiler.name.to_s }
    refute_nil(flag)
    assert_includes(flag.message, 'equipment never runs')
    series = Struct.new(:samples) { alias_method :values, :samples }
    sql.define_singleton_method(:timeSeries) { |*_| optional.new(series.new([0.0, 0.2])) }
    result = runner.run_check(:check_hvac_equipment_part_load_ratios, 'HVAC')
    flag = result.flags.find { |item| item.object_name == boiler.name.to_s }
    assert_equal(:error, flag.severity)
    assert_includes(flag.message, 'including hours off')
    assert_includes(flag.message, 'may indicate')
  end

  def test_schedule_coordination_checks_generic_rulesets_and_constant_loads
    occupancy = OpenstudioStandards::Schedules.create_simple_schedule(@model,
                                                                     'name' => 'Occupancy',
                                                                     'default_time_value_pairs' => { 8.0 => 0.0, 18.0 => 1.0, 24.0 => 0.0 })
    people = @model.getPeoples.first
    people.setNumberofPeopleSchedule(occupancy)
    space = people.space.get
    lights = OpenStudio::Model::Lights.new(OpenStudio::Model::LightsDefinition.new(@model))
    lights.setSpace(space)
    lights.setSchedule(@model.alwaysOnDiscreteSchedule)
    runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
    result = runner.run_check(:check_schedule_coordination, 'Schedules', '90.1-2013')
    assert_equal(:findings, result.status, result.execution_error)
    assert_equal(2, result.flags.size)
    assert(result.flags.any? { |flag| flag.message.start_with?('The start time') })
    assert(result.flags.any? { |flag| flag.message.start_with?('The end time') })
    assert_equal(2, result.flags.map(&:report_group).uniq.size)
    assert(result.flags.all? { |flag| flag.report_group.include?('occupancy') })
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
    assert(runner.check_results.last.status == :skipped)
    assert_includes(runner.all_flags.last.message, 'connected to the model')

    other_sql = Struct.new(:connectionOpen, :path).new(true, 'different.sql')
    @model.stub(:sqlFile, optional_sql.new(other_sql)) do
      runner.run_checks([spec])
      assert(runner.check_results.last.status == :skipped)
      assert_includes(runner.all_flags.last.message, 'different simulation sql files')
    end

    @model.stub(:sqlFile, optional_sql.new(sql)) do
      inferred = runner_class.new(model: @model)
      check = OpenstudioStandards::QAQC::CheckResult.new(check_method: 'check_air_loop_temperatures')
      OpenstudioStandards::QAQC.stub(:check_air_loop_temperatures, check) do
        inferred.run_checks([spec])
      end
      assert_same(sql, inferred.sql)
      refute(inferred.check_results.last.status == :skipped)
    end
  end

  def test_ashrae_alignment_is_limited_and_validates_standard
    runner_class = OpenstudioStandards::QAQC::QAQCRunner
    specs = runner_class.checklist_specs(:ashrae_90_1, target_standard: '90.1-2013')
    assert_equal([:check_envelope_conductance, :check_interior_lighting, :check_hvac_efficiency], specs.map { |spec| spec[:method] })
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
    assert_equal('ThermalZone', parsed['checks'].first['flags'].first['object_type'])

    csv_text = runner.export_csv
    lines = csv_text.lines
    assert_includes(lines[0], 'check_name,category,reference_basis,status,description,skip_reason,execution_error,elapsed_seconds,severity')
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

class TestQAQCStructuredResults < Minitest::Test
  QAQC = OpenstudioStandards::QAQC

  def check(name, flags = [])
    QAQC::CheckResult.new(check_method: 'check_example', name: name, category: 'General',
                          description: 'Check description', flags: flags)
  end

  def flag(severity, message = 'Finding')
    QAQC::QAQCFlag.new(severity: severity, message: message, object_type: 'Space', object_name: 'Room')
  end

  def test_simulation_extraction_requires_connected_sql_and_required_data
    assert_raises(ArgumentError) { QAQC.extract_simulation_results }
    assert_raises(ArgumentError) { QAQC.extract_simulation_results(sql: Struct.new(:connectionOpen).new(false)) }
    sql = Minitest::Mock.new
    sql.expect(:nil?, false)
    sql.expect(:connectionOpen, true)
    sql.expect(:execAndReturnFirstDouble, OpenStudio::OptionalDouble.new, [String])
    assert_raises(RuntimeError) { QAQC.extract_simulation_results(sql: sql) }
    sql.verify
  end

  def test_repeated_check_in_different_categories_keeps_findings_separate
    runner = QAQC::QAQCRunner.new(model: OpenStudio::Model::Model.new)
    ['First', 'Second'].each do |category|
      result = QAQC::CheckResult.new(check_method: 'example', category: category, flags: [flag(:warning, category)])
      QAQC.stub(:check_site_location_matches_weather_file, result) do
        runner.run_check(:check_site_location_matches_weather_file, category)
      end
    end
    assert_equal(['First'], runner.flags_by_category('First').map(&:message))
    assert_equal(['Second'], runner.flags_by_category('Second').map(&:message))
  end

  def test_check_status_distinguishes_findings_skips_and_execution_errors
    result = check('Example')
    assert_equal(:passed, result.status)
    result.flags << flag(:error)
    assert_equal(:findings, result.status)
    result.fail!(ArgumentError.new('Invalid input'))
    assert_equal(:execution_error, result.status)
    assert_equal(2, result.flags.size)
    assert_equal('ArgumentError: Invalid input', result.execution_error)
    skipped = QAQC::CheckResult.new(check_method: 'check_example', skip_reason: 'Missing SQL')
    assert_equal(:skipped, skipped.status)
  end

  def test_direct_check_retains_structured_flags_and_exception_status
    model = OpenStudio::Model::Model.new
    QAQC::QAQCRunner.new(model: model)
    result = QAQC.check_site_location_matches_weather_file('Site', name_only: false)
    assert_kind_of(QAQC::CheckResult, result)
    assert_equal('check_site_location_matches_weather_file', result.check_method)
    assert(result.flags.all? { |item| item.is_a?(QAQC::QAQCFlag) })
    QAQC.stub(:check_site_location_matches_weather_file, ->(*) { raise 'Broken check' }) do
      runner = QAQC::QAQCRunner.new(model: model)
      failed = runner.run_check(:check_site_location_matches_weather_file, 'Site')
      assert_equal(:execution_error, failed.status)
      assert_includes(failed.execution_error, 'Broken check')
    end
  end

  def test_exports_preserve_all_check_statuses_and_full_flag_metadata
    passed = check('Pass')
    finding = check('Review', [flag(:warning)])
    skipped = QAQC::CheckResult.new(name: 'Skip', check_method: 'check_skip', skip_reason: 'Missing SQL')
    failed = check('Failure').fail!(RuntimeError.new('Broken'))
    results = [passed, finding, skipped, failed]
    parsed = JSON.parse(QAQC.create_json_from_check_results(results))
    assert_equal(['passed', 'findings', 'skipped', 'execution_error'], parsed['checks'].map { |item| item['status'] })
    assert_equal('Room', parsed['checks'][1]['flags'].first['object_name'])
    assert_equal(2, parsed['metadata']['total_flags'])
    rows = CSV.parse(QAQC.create_csv_from_check_results(results), headers: true)
    assert_equal(4, rows.size)
    assert_nil(rows.first['severity'])
    assert_equal('Missing SQL', rows[2]['skip_reason'])
    assert_equal('Room', rows[1]['object_name'])
    assert_equal('check_example', rows[1]['check_method'])
    assert_equal('RuntimeError: Broken', rows[3]['execution_error'])
    refute(JSON.parse(QAQC.create_json_from_check_results(results, include_metadata: false)).key?('metadata'))
  end

  def test_default_html_template_escapes_content_and_writes_requested_path
    sections = QAQC.create_sections_from_check_results([check('Check <zone>', [flag(:warning, '<script>bad</script>')])])
    Dir.mktmpdir('qaqc-html-') do |dir|
      path = File.join(dir, 'review.html')
      html_path = QAQC.create_qaqc_html(
        '',
        sections,
        'QAQC <review>',
        output_path: path,
        reference_standard: '90.1-2019'
      )
      assert_equal(path, html_path)
      html = File.read(path)
      assert_includes(html, '<title>QAQC &lt;review&gt; - Reference Standard: 90.1-2019</title>')
      assert_includes(html, '<p class="reference-standard">Reference standard: 90.1-2019</p>')
      assert_includes(html, 'Check &lt;zone&gt;')
      assert_includes(html, '&lt;script&gt;')
      refute_includes(html, '<script>')
      assert_includes(html, 'Room')
      assert_includes(html, 'background-color: khaki')
    end
  end

  def test_default_html_template_shows_when_reference_standard_is_not_specified
    Dir.mktmpdir('qaqc-html-') do |dir|
      path = File.join(dir, 'review.html')
      QAQC.create_qaqc_html('', [], 'QAQC', output_path: path)
      html = File.read(path)
      assert_includes(html, 'Reference Standard: Not specified')
      assert_includes(html, '<p class="reference-standard">Reference standard: Not specified</p>')
    end
  end

  def test_check_method_suggested_fix_is_exported
    flag = QAQC::QAQCFlag.new(
      severity: :warning,
      message: 'Weather file mismatch',
      check_method: 'check_site_location_matches_weather_file'
    )
    result = QAQC::CheckResult.new(
      check_method: 'check_site_location_matches_weather_file',
      name: 'Site Location',
      category: 'Site',
      flags: [flag]
    )
    sections = QAQC.create_sections_from_check_results([result])
    assert_includes(flag.suggested_fix, 'model_set_building_location')

    Dir.mktmpdir('qaqc-fix-') do |dir|
      html = File.join(dir, 'review.html')
      QAQC.create_qaqc_html('', sections, 'QAQC', output_path: html)
      assert_includes(File.read(html), 'model_set_building_location')

      md = File.join(dir, 'review.md')
      QAQC.create_qaqc_markdown(sections, 'QAQC', output_path: md)
      assert_includes(File.read(md), 'weather module')
    end
  end

  def test_custom_html_template_and_default_output_path_remain_supported
    Dir.mktmpdir('qaqc-html-') do |dir|
      template = File.join(dir, 'custom.erb')
      File.write(template, '<h1><%= ERB::Util.html_escape(@name) %></h1><p><%= @sections.size %></p>')
      Dir.chdir(dir) do
        path = QAQC.create_qaqc_html(template, [], 'Custom')
        assert_equal('./report.html', path)
        assert_equal('<h1>Custom</h1><p>0</p>', File.read(path))
      end
    end
  end
end
