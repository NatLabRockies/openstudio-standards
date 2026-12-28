require 'csv'
require 'erb'
require 'json'
require 'time'

module OpenstudioStandards
  module QAQC
    DEFAULT_CSV_FIELDS = [:severity, :message, :object_type, :object_name, :check_method, :standard, :actual_value, :expected_value, :fix].freeze
    CHECK_RESULT_COLORS = { error: 'indianred', warning: 'khaki', info: 'lightblue', skipped: 'lightgray', passed: 'lightgreen' }.freeze
    REPORT_DESCRIPTION = 'This QAQCreport details potential issues in model inputs and simulations results. It is not intended to check code compliance or check against ASHRAE 90.1 Appendix G. As issue severity depends in part on the model use case, it is up to the user to interpret results for model acceptance.'.freeze

    # Renders QAQC sections using a custom template or the bundled standalone template.
    # @param html_in_path [String] custom template path, or an empty string for the default
    # @param sections [Array<Hash>] sections from {.create_sections_from_check_results}
    # @param name [String] display title
    # @param output_path [String] destination; its parent directory must exist
    # @param reference_standard [String, nil] standard used as a reference, or nil when none was specified
    # @return [String] destination path
    # @note The bundled template displays the reference standard prominently. Custom templates can use
    #   `@reference_standard`, which is set to 'Not specified' when no standard is provided.
    def self.create_qaqc_html(html_in_path, sections, name, output_path: './report.html', reference_standard: nil)
      template = File.exist?(html_in_path) ? html_in_path : File.join(__dir__, 'report.html.erb')
      @sections = sections
      @name = name
      @reference_standard = reference_standard || 'Not specified'
      File.write(output_path, ERB.new(File.read(template)).result(binding))
      output_path
    end

    # Builds report sections grouped by simulation phase and logs findings at their recorded severity.
    # @param results [Array<CheckResult>] executed or skipped checks
    # @param model_sql [OpenStudio::SqlFile, nil] annual simulation SQL for an optional EUI comparison
    # @param benchmark_sql [OpenStudio::SqlFile, nil] annual benchmark SQL for an optional EUI comparison
    # @param model [OpenStudio::Model::Model, nil] model providing reference-basis details
    # @param reference_standard [String, nil] selected standard for screening, if any
    # @param benchmark_model [OpenStudio::Model::Model, nil] model corresponding to benchmark_sql
    # @param benchmark_metadata [Hash] known inputs for the corresponding benchmark
    # @param standard_comparison [String, nil] description of the report's 90.1 comparison policy
    # @return [Array<Hash>] summary and per-check flag tables
    def self.create_sections_from_check_results(results, model_sql: nil, benchmark_sql: nil, model: nil, reference_standard: nil,
                                                benchmark_model: nil, benchmark_metadata: {}, standard_comparison: nil)
      raise ArgumentError, 'Both model and benchmark SQL files are required for an EUI comparison.' if model_sql.nil? != benchmark_sql.nil?
      raise ArgumentError, 'Benchmark metadata must be a hash.' unless benchmark_metadata.is_a?(Hash)

      log_levels = { error: OpenStudio::Error, warning: OpenStudio::Warn, info: OpenStudio::Info }
      groups = { pre_simulation: [], post_simulation: [], comparison: [], calibration: [], diagnostics: [], unmet_hours: [], nil => [] }
      results.each_with_index do |result, index|
        raise ArgumentError, "Unknown QAQC check phase: #{result.phase.inspect}." unless [:pre_simulation, :post_simulation, nil].include?(result.phase)

        group = if result.check_method == 'check_energyplus_diagnostics'
                  :diagnostics
                elsif result.check_method == 'check_calibration'
                  :calibration
                elsif ['check_unmet_hours', 'check_unmet_hours_diagnostics'].include?(result.check_method)
                  :unmet_hours
                elsif QAQCRunner::BENCHMARK_EUI_CHECKS.include?(result.check_method.to_sym)
                  :comparison
                else
                  result.phase
                end
        groups[group] << [result, index]
        result.flags.each do |flag|
          OpenStudio.logFree(log_levels.fetch(flag.severity), 'openstudio.standards.QAQC', "#{result.name} - #{flag}")
        end
        OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.QAQC', "#{result.name} - #{result.status}, #{result.flags.size} flags.")
      end

      sections = [qaqc_result_summary_section(results)]
      sections << qaqc_model_reference_section(model, reference_standard, standard_comparison) unless model.nil?
      sections << qaqc_check_report_section('Pre-Simulation Checks', 'pre-simulation-checks', groups[:pre_simulation])
      diagnostic_tables = groups[:diagnostics].flat_map { |result, index| energyplus_diagnostics_section(result, index)[:tables] }
      sections << {
        id: 'energyplus-simulation-diagnostics', title: 'EnergyPlus Simulation Diagnostics',
        description: diagnostic_tables.empty? ? 'EnergyPlus simulation diagnostics were not run.' : nil,
        tables: diagnostic_tables
      }
      sections << qaqc_check_report_section('Post-Simulation Checks', 'post-simulation-checks', groups[:post_simulation])
      unmet = qaqc_check_report_section('Unmet Hours', 'unmet-hours', groups[:unmet_hours])
      unmet[:description] = 'Zone results show coincident indicators, not proven causes. Interval timestamps are timestep end times; occupied unmet hours may cover only part of an interval.'
      groups[:unmet_hours].each do |result, _index|
        intervals = result.details && result.details[:intervals]
        next if intervals.nil?

        unmet[:tables] << {
          title: 'Zone diagnostic screening parameters',
          header: ['Parameter', 'Value'],
          data: [
            ['Minimum zone occupied unmet hours per heating or cooling mode', result.details[:zone_threshold_hours]],
            ['Low occupancy threshold as a fraction of zone design occupancy', result.details[:low_occupancy_fraction]]
          ],
          check_summary: true
        }
        next if intervals.empty?

        unmet[:tables] << {
          title: 'Zone unmet-hour intervals',
          header: ['Zone', 'Mode', 'Weather period', 'First timestep end', 'Last timestep end', 'Unmet hours', 'Indicator', 'Occupants (min-max)', 'Air minus setpoint (C, min-max)'],
          data: intervals.map do |item|
            [item[:zone], item[:mode], item[:period], item[:first], item[:last], format('%.2f', item[:hours]),
             item[:indicator], "#{format('%.2f', item[:min_occupants])} to #{format('%.2f', item[:max_occupants])}",
             "#{format('%.2f', item[:min_difference])} to #{format('%.2f', item[:max_difference])}"]
          end
        }
      end
      sections << unmet
      comparison = benchmark_eui_report_section(model_sql, benchmark_sql, benchmark_model, benchmark_metadata)
      comparison[:tables].concat(qaqc_check_report_section('', 'comparison', groups[:comparison])[:tables]) unless groups[:comparison].empty?
      sections << comparison
      calibration = qaqc_check_report_section('Calibration', 'calibration', groups[:calibration])
      calibration[:description] = 'Calibration reporting will be developed further. No calibration checks were run.' if groups[:calibration].empty?
      sections << calibration
      sections << qaqc_runtime_diagnostics_section(results, groups)
      unless groups[nil].empty?
        sections << qaqc_check_report_section('Checks with Unspecified Phase', 'unspecified-phase', groups[nil])
      end
      OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.QAQC', "total flags: #{results.sum { |result| result.flags.size }}")
      sections
    end

    # @api private
    def self.qaqc_result_category(result)
      return :error if result.status == :execution_error
      return :skipped if result.status == :skipped

      QAQCFlag::SEVERITIES.find { |severity| result.flags.any? { |flag| flag.severity == severity } } || :passed
    end
    private_class_method :qaqc_result_category

    # @api private
    def self.qaqc_runtime_diagnostics_section(results, groups)
      timed_results = results.filter_map(&:elapsed_seconds)
      simulation_runtime = results.filter_map do |result|
        next unless result.check_method == 'check_energyplus_diagnostics' && result.details

        result.details[:simulation_runtime_seconds]
      end.first
      section_groups = [
        ['Pre-Simulation Checks', groups[:pre_simulation]],
        ['EnergyPlus Simulation Diagnostics', groups[:diagnostics]],
        ['Post-Simulation Checks', groups[:post_simulation]],
        ['Unmet Hours', groups[:unmet_hours]],
        ['Typical Building EUI Comparison', groups[:comparison]],
        ['Calibration', groups[:calibration]],
        ['Checks with Unspecified Phase', groups[nil]]
      ]
      section_runtime = lambda do |checks|
        elapsed = checks.filter_map { |result, _index| result.elapsed_seconds }
        elapsed.empty? ? 'N/A' : format('%.3f', elapsed.sum)
      end
      {
        id: 'qaqc-runtime-diagnostics', title: 'QAQC Runtime Diagnostics',
        description: 'EnergyPlus runtime is read from the simulation completion summary. QAQC runtime sums timed check calls; it excludes report rendering, prerequisite processing, and skipped checks without a measured duration.',
        tables: [
          {
            title: 'Simulation and QAQC runtime',
            header: ['Metric', 'Runtime (seconds)'],
            data: [
              ['EnergyPlus simulation run time', simulation_runtime ? format('%.3f', simulation_runtime) : 'N/A'],
              ['Total QAQC runtime', timed_results.empty? ? 'N/A' : format('%.3f', timed_results.sum)]
            ],
            check_summary: true
          },
          {
            title: 'QAQC runtime by section',
            header: ['Report section', 'Runtime (seconds)'],
            data: section_groups.map { |title, checks| [title, section_runtime.call(checks)] }
          }
        ]
      }
    end
    private_class_method :qaqc_runtime_diagnostics_section

    # @api private
    def self.qaqc_result_summary_section(results)
      labels = { error: 'Errors', warning: 'Warnings', info: 'Info', skipped: 'Skipped', passed: 'Green Flags (passed)' }
      counts = Hash.new(0)
      results.each { |result| counts[qaqc_result_category(result)] += 1 }
      {
        id: 'check-results-summary', title: 'Check Results Summary',
        description: 'Each check is counted once by its highest finding severity. Execution errors count as errors; skipped checks are counted separately; green indicates a passed check with no flags.',
        tables: [{
          title: 'Check results by severity', header: ['Result', 'Number of checks'],
          data: labels.map { |category, label| [label, counts[category]] },
          data_color: labels.map { |category, _label| [CHECK_RESULT_COLORS.fetch(category)] * 2 },
          check_summary: true
        }]
      }
    end
    private_class_method :qaqc_result_summary_section

    # @api private
    def self.qaqc_check_report_section(title, id, checks)
      colors = CHECK_RESULT_COLORS
      summary = {
        title: 'Check summary',
        header: ['Name', 'Category', 'Reference basis', 'Status', 'Flags', 'Time (s)', 'Description'],
        data: [], data_color: [], data_links: [], check_summary: true
      }
      tables = [summary]
      checks.each do |result, index|
        color = colors.fetch(qaqc_result_category(result))
        elapsed = result.elapsed_seconds.nil? ? 'N/A' : format('%.3f', result.elapsed_seconds)
        summary[:data] << [result.name, result.category, result.reference_basis || 'Not specified', result.status.to_s, result.flags.size, elapsed, result.description]
        summary[:data_color] << ['', '', '', color, color, '', '']
        detail_id = "qaqc-check-#{index}"
        summary[:data_links] << [result.flags.empty? ? nil : detail_id]
        next if result.flags.empty?

        tables << {
          id: detail_id,
          title: "List of Flags Triggered for #{result.name}.",
          header: ['Severity', 'Object type', 'Object name', 'Issue / diagnosis', 'Fix'],
          data: result.flags.map { |flag| [flag.severity.to_s.upcase, flag.object_type, flag.object_name, flag.message, flag.fix] },
          data_color: result.flags.map { |flag| [colors.fetch(flag.severity)] },
          detail_groups: qaqc_html_detail_groups(result.flags)
        }
      end
      { id: id, title: title, tables: tables }
    end
    private_class_method :qaqc_check_report_section

    # @api private
    def self.qaqc_model_reference_section(model, reference_standard, standard_comparison)
      building = model.getBuilding
      site = model.getSite
      type = building.standardsBuildingType
      weather = model.weatherFile
      weather_path = weather.is_initialized && weather.get.path.is_initialized ? weather.get.path.get.to_s : 'Not specified'
      zones = model.getClimateZones.climateZones.reject { |zone| zone.value.empty? }.map { |zone| "#{zone.institution}: #{zone.value}" }
      rows = [
        ['Model', building.name.to_s],
        ['Building type', type.is_initialized ? type.get : 'Not specified'],
        ['Floor area', format('%.2f m2', building.floorArea)],
        ['Site', site.name.to_s],
        ['Latitude', site.isLatitudeDefaulted ? 'Not specified' : format('%.4f degrees', site.latitude)],
        ['Longitude', site.isLongitudeDefaulted ? 'Not specified' : format('%.4f degrees', site.longitude)],
        ['Elevation', site.isElevationDefaulted ? 'Not specified' : format('%.1f m', site.elevation)],
        ['Time zone', site.isTimeZoneDefaulted ? 'Not specified' : format('UTC%+.1f', site.timeZone)],
        ['Climate zone', zones.empty? ? 'Not specified' : zones.join(', ')],
        ['Weather file', weather_path],
        ['Selected standard for screening', reference_standard || 'Not specified']
      ]
      rows << ['90.1 comparison mode', standard_comparison] unless standard_comparison.nil?
      { id: 'model-and-site-information', title: 'Model and Site Information',
        tables: [{ title: 'Model and site information', header: ['Property', 'Value'], data: rows, check_summary: true }] }
    end
    private_class_method :qaqc_model_reference_section

    # @api private
    def self.energyplus_diagnostics_section(result, index)
      details = result.details || {}
      rows = [
        ['Check status', result.status.to_s],
        ['Completion status', details[:completion] || 'Not assessed'],
        ['Source file', details[:source] || 'Not specified'],
        ['Warnings', details[:warning_count].nil? ? 'Not assessed' : details[:warning_count]],
        ['Severe errors', details[:severe_count].nil? ? 'Not assessed' : details[:severe_count]],
        ['Fatal errors', details[:fatal_count].nil? ? 'Not assessed' : details[:fatal_count]],
        ['Count basis', details[:count_basis] || 'Not assessed']
      ]
      reason = result.skip_reason || result.execution_error
      rows << ['Reason', reason] unless reason.nil?
      tables = [{ id: "energyplus-diagnostics-#{index}", title: 'Simulation status and counts',
                  header: ['Property', 'Value'], data: rows, check_summary: true }]
      errors, other = result.flags.partition { |flag| flag.severity == :error }
      { 'Severe and fatal messages' => errors, 'Other diagnostic findings' => other }.each do |title, flags|
        next if flags.empty?

        tables << {
          title: title, header: ['Severity', 'Object type', 'Object name', 'Issue / diagnosis', 'Fix'],
          data: flags.map do |flag|
            severity = flag.object_type.nil? ? flag.severity.to_s.upcase : flag.object_type.sub('EnergyPlus ', '').upcase
            [severity, flag.object_type, flag.object_name, flag.message, flag.fix]
          end,
          data_color: flags.map { |flag| [CHECK_RESULT_COLORS.fetch(flag.severity)] },
          detail_groups: qaqc_html_detail_groups(flags), check_summary: true
        }
      end
      { title: 'Simulation Diagnostics', tables: tables }
    end
    private_class_method :energyplus_diagnostics_section

    # @api private
    def self.qaqc_html_detail_groups(flags)
      grouped = {}
      flags.each_with_index do |flag, index|
        name = flag.object_name.to_s
        if flag.report_group
          kind = :explicit
          description = flag.report_group
        elsif !name.strip.empty? && flag.message.start_with?("#{name} ")
          kind = :object_prefix
          description = "#{flag.object_type || 'Object'}#{flag.message[name.length, flag.message.length]}"
        else
          kind = :exact
          description = flag.message
        end
        key = [flag.severity, flag.object_type, flag.standard, flag.fix, kind, description]
        grouped[key] ||= { indices: [], description: description }
        grouped[key][:indices] << index
      end

      other = {}
      result = []
      grouped.each_value do |group|
        if group[:indices].size > 1
          result << group
        else
          flag = flags[group[:indices].first]
          key = [flag.severity, flag.object_type, flag.standard, flag.fix]
          other[key] ||= []
          other[key] << group
        end
      end
      other.each_value do |groups|
        if groups.size == 1
          result << groups.first
        else
          result << { indices: groups.map { |group| group[:indices].first }.sort,
                      description: 'Other findings in this check (individual conditions may differ).' }
        end
      end
      result.sort_by { |group| group[:indices].first }
    end
    private_class_method :qaqc_html_detail_groups

    # Renders the same report sections as Markdown.
    # @param sections [Array<Hash>] sections from {.create_sections_from_check_results}
    # @param name [String] display title
    # @param output_path [String] destination; its parent directory must exist
    # @param reference_standard [String, nil] standard used as a reference
    # @return [String] destination path
    def self.create_qaqc_markdown(sections, name, output_path: './report.md', reference_standard: nil)
      text = "# #{markdown_report_text(name)}\n\n"
      text << "#{REPORT_DESCRIPTION}\n\n"
      text << "## Table of Contents\n\n"
      sections.each_with_index do |section, index|
        id = section[:id] || "section-#{index}"
        text << "- [#{markdown_report_text(section[:title])}](##{ERB::Util.url_encode(id)})\n"
      end
      text << "\n"
      text << "**Reference standard:** #{markdown_report_text(reference_standard || 'Not specified')}\n\n"
      text << "Time (s) is the elapsed time spent executing each check; N/A means skipped or not timed.\n\n"
      sections.each_with_index do |section, index|
        text << "<a id=\"#{ERB::Util.html_escape(section[:id] || "section-#{index}")}\"></a>\n"
        text << "## #{markdown_report_text(section[:title])}\n\n"
        text << "#{markdown_report_text(section[:description])}\n\n" if section[:description]
        section[:tables].each do |table|
          text << "### #{markdown_report_text(table[:title])}\n\n"
          text << "| #{table[:header].map { |cell| markdown_report_text(cell) }.join(' | ')} |\n"
          text << "| #{table[:header].map { '---' }.join(' | ')} |\n"
          table[:data].each do |row|
            text << "| #{row.map { |cell| markdown_report_text(cell) }.join(' | ')} |\n"
          end
          text << "\n"
        end
      end
      File.write(output_path, text)
      output_path
    end

    # @api private
    def self.markdown_report_text(value)
      ERB::Util.html_escape(value.to_s).gsub(/([\\`*_{}\[\]|])/, '\\\\\1').gsub(/\r\n?|\n/, '<br>')
    end
    private_class_method :markdown_report_text

    # @api private
    def self.benchmark_eui_report_section(model_sql, benchmark_sql, benchmark_model, metadata)
      actual = benchmark_annual_euis(model_sql) unless model_sql.nil?
      benchmark = benchmark_annual_euis(benchmark_sql) unless benchmark_sql.nil?
      tables = [benchmark_information_table(benchmark_sql, benchmark_model, metadata, benchmark)]
      unless benchmark.nil?
        comparisons = [['Total', actual[:total], benchmark[:total]]]
        actual[:end_uses].each do |name, value|
          comparisons << [name, value, benchmark[:end_uses].fetch(name)]
        end
        rows = comparisons.map do |name, value, reference|
          difference = value - reference
          percentage = reference.zero? ? 'N/A' : format('%.1f%%', 100.0 * difference / reference)
          [name, format('%.2f', value), format('%.2f', reference), format('%+.2f', difference), percentage]
        end
        tables << {
          title: 'Total and all end uses (kBtu/ft^2); difference is model minus benchmark',
          header: ['End use', 'Model', 'Benchmark', 'Difference', 'Difference (%)'],
          data: rows
        }
      end
      description = 'Compare annual site energy use intensity and related peak demand with a separately simulated typical building. Review differences and benchmark assumptions; this is not a code compliance test.'
      description += ' No benchmark simulation results were supplied.' if benchmark.nil?
      {
        id: 'typical-building-eui-comparison', title: 'Typical Building EUI Comparison',
        description: description, tables: tables
      }
    end
    private_class_method :benchmark_eui_report_section

    # @api private
    def self.benchmark_information_table(sql, model, metadata, annual)
      unavailable = 'Not available'
      building_type = unavailable
      climate = unavailable
      weather_path = unavailable
      unless model.nil?
        type = model.getBuilding.standardsBuildingType
        building_type = type.get if type.is_initialized && !type.get.empty?
        zones = model.getClimateZones.climateZones.reject { |zone| zone.value.empty? }.map { |zone| "#{zone.institution}: #{zone.value}" }
        climate = zones.join(', ') unless zones.empty?
        weather = model.weatherFile
        weather_path = weather.get.path.get.to_s if weather.is_initialized && weather.get.path.is_initialized
      end
      weather_description = unavailable
      if !sql.nil? && sql.respond_to?(:execAndReturnFirstString)
        query = "SELECT Value FROM TabularDataWithStrings WHERE ReportName='InputVerificationandResultsSummary' " \
                "AND TableName='General' AND RowName='Weather File' AND ColumnName='Value'"
        value = sql.execAndReturnFirstString(query)
        weather_description = value.get.strip if value.is_initialized && !value.get.strip.empty?
      end
      input = ->(key) { metadata[key].nil? || metadata[key].to_s.empty? ? unavailable : metadata[key].to_s }
      end_uses = sql.endUses unless sql.nil?
      rows = [
        ['Building type', input.call(:building_type) == unavailable ? building_type : input.call(:building_type)],
        ['Total building area (simulation)', annual.nil? ? unavailable : format('%.2f m2', annual[:area_m2])],
        ['Climate zone (benchmark model)', climate],
        ['Weather file (benchmark model path)', weather_path],
        ['Weather location (simulation)', weather_description],
        ['Standard / template (benchmark input)', input.call(:template)],
        ['HVAC system type (benchmark input)', input.call(:hvac_system_type)],
        ['HVAC delivery type (benchmark input)', input.call(:hvac_delivery_type)],
        ['Heating fuel (benchmark input)', input.call(:heating_fuel)],
        ['Cooling fuel (benchmark input)', input.call(:cooling_fuel)],
        ['Service water heating fuel (benchmark input)', input.call(:service_water_heating_fuel)],
        ['Heating energy sources (simulation)', benchmark_end_use_fuels(end_uses, 'Heating')],
        ['Cooling energy sources (simulation)', benchmark_end_use_fuels(end_uses, 'Cooling')]
      ]
      { title: 'Comparison building inputs and characteristics', header: ['Property', 'Value'], data: rows, check_summary: true }
    end
    private_class_method :benchmark_information_table

    # @api private
    def self.benchmark_end_use_fuels(end_uses, end_use)
      return 'Not available' if end_uses.nil?

      category = OpenStudio::EndUseCategoryType.new(end_use)
      data = end_uses.get
      fuels = OpenStudio::EndUseFuelType.getValues.map { |value| OpenStudio::EndUseFuelType.new(value) }
      fuels.reject! { |fuel| fuel.valueName == 'Water' }
      names = fuels.select { |fuel| data.getEndUse(fuel, category).positive? }.map(&:valueDescription)
      names.empty? ? 'None reported (or rounded to zero)' : names.join(', ')
    end
    private_class_method :benchmark_end_use_fuels

    # Exports structured findings, without check execution metadata.
    # @param flags [Array<QAQCFlag>] findings
    # @param csv_path [String, nil] optional destination
    # @param fields [Array<Symbol>] flag fields and column order
    # @return [String] CSV text
    def self.create_csv_from_flags(flags, csv_path: nil, fields: DEFAULT_CSV_FIELDS)
      text = CSV.generate do |csv|
        csv << fields.map(&:to_s)
        flags.each do |flag|
          row = flag.to_h
          csv << fields.map { |field| row.fetch(field) }
        end
      end
      File.write(csv_path, text) unless csv_path.nil?
      text
    end

    # Exports structured findings, without check execution metadata.
    # @param flags [Array<QAQCFlag>] findings
    # @param json_path [String, nil] optional destination
    # @param include_metadata [Boolean] include timestamp and severity counts
    # @return [String] JSON text
    def self.create_json_from_flags(flags, json_path: nil, include_metadata: true)
      data = { flags: flags.map(&:to_h) }
      data[:metadata] = flag_metadata(flags) if include_metadata
      text = JSON.pretty_generate(data)
      File.write(json_path, text) unless json_path.nil?
      text
    end

    # Exports all check outcomes, including passes, skips, and execution failures.
    # A check with no flags still receives a row with blank flag fields.
    # @param results [Array<CheckResult>] check results
    # @param csv_path [String, nil] optional destination
    # @return [String] CSV text
    def self.create_csv_from_check_results(results, csv_path: nil)
      text = CSV.generate do |csv|
        csv << (['check_name', 'category', 'reference_basis', 'status', 'description', 'skip_reason', 'execution_error', 'elapsed_seconds'] + DEFAULT_CSV_FIELDS.map(&:to_s))
        results.each do |result|
          prefix = [result.name, result.category, result.reference_basis, result.status, result.description, result.skip_reason, result.execution_error, result.elapsed_seconds]
          if result.flags.empty?
            csv << (prefix + DEFAULT_CSV_FIELDS.map { |field| field == :check_method ? result.check_method : nil })
          else
            result.flags.each do |flag|
              values = flag.to_h
              csv << (prefix + DEFAULT_CSV_FIELDS.map { |field| field == :check_method ? result.check_method : values.fetch(field) })
            end
          end
        end
      end
      File.write(csv_path, text) unless csv_path.nil?
      text
    end

    # Exports full check results with their structured flags.
    # @param results [Array<CheckResult>] check results
    # @param json_path [String, nil] optional destination
    # @param include_metadata [Boolean] include timestamp, check statuses, and severity counts
    # @return [String] JSON text
    def self.create_json_from_check_results(results, json_path: nil, include_metadata: true)
      data = { checks: results.map(&:to_h) }
      if include_metadata
        data[:metadata] = flag_metadata(results.flat_map(&:flags)).merge(
          total_checks: results.size, counts_by_status: results.group_by(&:status).transform_values(&:size)
        )
      end
      text = JSON.pretty_generate(data)
      File.write(json_path, text) unless json_path.nil?
      text
    end

    # @param flags [Array<QAQCFlag>] findings
    # @return [Hash] timestamp and flag counts
    def self.flag_metadata(flags)
      { generated_at: Time.now.utc.iso8601, total_flags: flags.size,
        counts_by_severity: flags.group_by(&:severity).transform_values(&:size) }
    end
    private_class_method :flag_metadata
  end
end
