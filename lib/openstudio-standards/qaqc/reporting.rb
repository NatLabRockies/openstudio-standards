require 'csv'
require 'erb'
require 'json'
require 'time'

module OpenstudioStandards
  module QAQC
    DEFAULT_CSV_FIELDS = [:severity, :message, :object_type, :object_name, :check_method, :standard, :actual_value, :expected_value, :suggested_fix].freeze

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
    # @return [Array<Hash>] summary and per-check flag tables
    def self.create_sections_from_check_results(results, model_sql: nil, benchmark_sql: nil, model: nil, reference_standard: nil)
      raise ArgumentError, 'Both model and benchmark SQL files are required for an EUI comparison.' if model_sql.nil? != benchmark_sql.nil?

      log_levels = { error: OpenStudio::Error, warning: OpenStudio::Warn, info: OpenStudio::Info }
      colors = { error: 'indianred', warning: 'khaki', info: 'lightblue' }
      groups = { pre_simulation: [], post_simulation: [], nil => [] }
      results.each do |result|
        phase = result.phase
        raise ArgumentError, "Unknown QAQC check phase: #{phase.inspect}." unless groups.key?(phase)

        groups[phase] << result
      end
      titles = { pre_simulation: 'Pre-simulation checks', post_simulation: 'Post-simulation checks', nil => 'Checks with unspecified phase' }
      sections = groups.map do |phase, checks|
        next if phase.nil? && checks.empty?

        summary = {
          title: 'Check summary',
          header: ['Name', 'Category', 'Reference basis', 'Status', 'Flags', 'Time (s)', 'Description'],
          data: [], data_color: [], data_links: [], check_summary: true
        }
        tables = [summary]
        checks.each_with_index do |result, index|
          highest = QAQCFlag::SEVERITIES.find { |severity| result.flags.any? { |flag| flag.severity == severity } }
          color = if result.status == :execution_error
                    'indianred'
                  elsif result.status == :skipped
                    'lightgray'
                  else
                    colors.fetch(highest, 'lightgreen')
                  end
          elapsed = result.elapsed_seconds.nil? ? 'N/A' : format('%.3f', result.elapsed_seconds)
          summary[:data] << [result.name, result.category, result.reference_basis || 'Not specified', result.status.to_s, result.flags.size, elapsed, result.description]
          summary[:data_color] << ['', '', '', color, color, '', '']
          detail_id = "qaqc-#{phase || 'unspecified'}-#{index}"
          summary[:data_links] << [result.flags.empty? ? nil : detail_id]
          result.flags.each do |flag|
            OpenStudio.logFree(log_levels.fetch(flag.severity), 'openstudio.standards.QAQC', "#{result.name} - #{flag}")
          end
          OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.QAQC', "#{result.name} - #{result.status}, #{result.flags.size} flags.")
          next if result.flags.empty?

          tables << {
            id: detail_id,
            title: "List of Flags Triggered for #{result.name}.",
            header: ['Severity', 'Object type', 'Object name', 'Issue / diagnosis', 'Suggested fix'],
            data: result.flags.map { |flag| [flag.severity.to_s.upcase, flag.object_type, flag.object_name, flag.message, flag.suggested_fix] },
            data_color: result.flags.map { |flag| [colors.fetch(flag.severity)] },
            detail_groups: qaqc_html_detail_groups(result.flags)
          }
        end
        { title: titles.fetch(phase), tables: tables }
      end.compact
      sections.unshift(qaqc_model_reference_section(model, reference_standard)) unless model.nil?
      sections << benchmark_eui_report_section(model_sql, benchmark_sql) unless model_sql.nil?
      OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.QAQC', "total flags: #{results.sum { |result| result.flags.size }}")
      sections
    end

    # @api private
    def self.qaqc_model_reference_section(model, reference_standard)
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
      { title: 'Reference Basis', tables: [{ title: 'Model and site information', header: ['Property', 'Value'], data: rows, check_summary: true }] }
    end
    private_class_method :qaqc_model_reference_section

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
        key = [flag.severity, flag.object_type, flag.standard, flag.suggested_fix, kind, description]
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
          key = [flag.severity, flag.object_type, flag.standard]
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
      text << "**Reference standard:** #{markdown_report_text(reference_standard || 'Not specified')}\n\n"
      text << "Time (s) is the elapsed time spent executing each check; N/A means skipped or not timed.\n\n"
      sections.each do |section|
        text << "## #{markdown_report_text(section[:title])}\n\n"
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
    def self.benchmark_eui_report_section(model_sql, benchmark_sql)
      actual = benchmark_annual_euis(model_sql)
      benchmark = benchmark_annual_euis(benchmark_sql)
      comparisons = [['Total', actual[:total], benchmark[:total]]]
      actual[:end_uses].each do |name, value|
        comparisons << [name, value, benchmark[:end_uses].fetch(name)]
      end
      rows = comparisons.map do |name, value, reference|
        difference = value - reference
        percentage = reference.zero? ? 'N/A' : format('%.1f%%', 100.0 * difference / reference)
        [name, format('%.2f', value), format('%.2f', reference), format('%+.2f', difference), percentage]
      end
      {
        title: 'Annual Site EUI Benchmark Comparison',
        tables: [{
          title: 'Total and all end uses (kBtu/ft^2); difference is model minus benchmark',
          header: ['End use', 'Model', 'Benchmark', 'Difference', 'Difference (%)'],
          data: rows
        }]
      }
    end
    private_class_method :benchmark_eui_report_section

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
