# Module to apply QAQC checks to a model
require 'csv'
require 'erb'
require 'json'
require 'time'

module OpenstudioStandards
  module QAQC
    # @!group QAQC HTML reporting

    # Default columns (and column order) used by {.create_csv_from_flags} when `fields` is not
    # given, matching QAQCFlag#to_h's keys.
    DEFAULT_CSV_FIELDS = [:severity, :message, :object_type, :object_name, :check_method, :standard, :actual_value, :expected_value, :suggested_fix].freeze

    # Cleanup and prepare HTML
    # @param html_in_path [String] HTML input path
    # @param sections [Array] sections from create_sections_from_check_attributes
    # @param name [String] the name that a user will see
    # @param output_path [String] destination HTML path; its parent directory must exist
    # @return [String] HTML output path
    def self.create_qaqc_html(html_in_path, sections, name, output_path: './report.html')
      # read in template
      unless File.exist?(html_in_path)
        html_in_path = "#{File.dirname(__FILE__)}/report.html.erb"
      end
      html_in = ''
      File.open(html_in_path, 'r') do |file|
        html_in = file.read
      end

      # configure template with variable values
      # instance variables for erb
      @sections = sections
      @name = name
      renderer = ERB.new(html_in)
      html_out = renderer.result(binding)

      # write html file
      html_out_path = output_path
      File.open(html_out_path, 'w') do |file|
        file << html_out
        # make sure data is written to the disk one way or the other
        begin
          file.fsync
        rescue StandardError
          file.flush
        end
      end

      return html_out_path
    end

    # Make HTML sections from a collection of QAQC checks
    #
    # @param check_elems [OpenStudio::AttributeVector.new] vector of check elements
    # @return [Array] Array of HTML sections
    def self.create_sections_from_check_attributes(check_elems)
      # developer notes
      # method below is custom version of standard OpenStudio results methods. It passes an array of sections vs. a single section.
      # It doesn't use the model or SQL file. It just gets data form OpenStudio attributes passed in
      # It doesn't have a name_only section since it doesn't populate user arguments

      # inspecting check attributes
      # make single table with checks.
      # make second table with flag description (with column for where it came from)

      # array to hold sections
      sections = []

      # gather data for section
      qaqc_check_summary = {}
      qaqc_check_summary[:title] = 'List of Checks in Measure'
      qaqc_check_summary[:header] = ['Name', 'Category', 'Flags', 'Description']
      qaqc_check_summary[:data] = []
      qaqc_check_summary[:data_color] = []
      @qaqc_check_section = {}
      @qaqc_check_section[:title] = 'QAQC Check Summary'
      @qaqc_check_section[:tables] = [qaqc_check_summary]

      # add sections to array
      sections << @qaqc_check_section

      # counter for flags thrown
      num_flags = 0

      check_elems.each do |check|
        # gather data for section
        qaqc_flag_details = {}
        qaqc_flag_details[:title] = "List of Flags Triggered for #{check.valueAsAttributeVector.first.valueAsString}."
        qaqc_flag_details[:header] = ['Flag Detail']
        qaqc_flag_details[:data] = []
        @qaqc_flag_section = {}
        @qaqc_flag_section[:title] = check.valueAsAttributeVector.first.valueAsString.to_s
        @qaqc_flag_section[:tables] = [qaqc_flag_details]

        check_name, check_cat, check_desc, flags = parse_check_attribute(check)
        severities = flags.map { |text| QAQCFlag.severity_from_text(text) || :warning }
        qaqc_flag_details[:header] = ['Severity', 'Flag Detail']
        flags.zip(severities).each do |text, severity|
          qaqc_flag_details[:data] << [severity.to_s.upcase, text]
          log_level = { error: OpenStudio::Error, warning: OpenStudio::Warn, info: OpenStudio::Info }.fetch(severity)
          OpenStudio.logFree(log_level, 'openstudio.standards.QAQC', "#{check_name} - #{text}")
          num_flags += 1
        end

        # add row to table for this check
        qaqc_check_summary[:data] << [check_name, check_cat, flags.size, check_desc]

        # add info message for check if no flags found (this way user still knows what ran)
        if check.valueAsAttributeVector.size < 4
          OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.QAQC', "#{check_name} - no flags.")
        end

        # color cells based and add logging messages based on flag status
        if flags.empty?
          qaqc_check_summary[:data_color] << ['', '', 'lightgreen', '']
          OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.QAQC', "#{check_name.downcase.tr(' ', '_')} #{flags.size} flags")
        else
          color = if severities.include?(:error)
                    'indianred'
                  elsif severities.include?(:warning)
                    'khaki'
                  else
                    'lightblue'
                  end
          qaqc_check_summary[:data_color] << ['', '', color, '']
          OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.QAQC', "#{check_name.downcase.tr(' ', '_')} #{flags.size} flags")
        end

        # add table for this check if there are flags
        if !qaqc_flag_details[:data].empty?
          sections << @qaqc_flag_section
        end
      end

      # add total flags registerValue
      OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.QAQC', "total flags: #{num_flags}")

      return sections
    end

    # @!group QAQC CSV/JSON export

    # Builds a CSV export from an array of structured QAQCFlag objects, e.g. from
    # `QAQCRunner#all_flags`. Unlike {.create_csv_from_check_attributes}, this preserves every
    # QAQCFlag field (object_type, object_name, actual_value, expected_value, standard,
    # suggested_fix), since QAQCFlag objects - not flattened OpenStudio::Attribute strings - are
    # the source of truth here.
    #
    # @param flags [Array<QAQCFlag>] flags to export, e.g. from `QAQCRunner#all_flags`
    # @param csv_path [String, nil] file path to write the CSV to; if nil, only the CSV text is returned
    # @param fields [Array<Symbol>] which QAQCFlag#to_h fields to include as columns, and in what order
    # @return [String] the CSV text
    def self.create_csv_from_flags(flags, csv_path: nil, fields: DEFAULT_CSV_FIELDS)
      csv_text = CSV.generate do |csv|
        csv << fields.map(&:to_s)
        flags.each do |flag|
          row = flag.to_h
          csv << fields.map { |field| row[field] }
        end
      end

      unless csv_path.nil?
        File.open(csv_path, 'w') { |file| file << csv_text }
      end

      csv_text
    end

    # Builds a JSON export from an array of structured QAQCFlag objects, e.g. from
    # `QAQCRunner#all_flags`. Unlike {.create_json_from_check_attributes}, this preserves every
    # QAQCFlag field, for the same reason as {.create_csv_from_flags}.
    #
    # @param flags [Array<QAQCFlag>] flags to export, e.g. from `QAQCRunner#all_flags`
    # @param json_path [String, nil] file path to write the JSON to; if nil, only the JSON text is returned
    # @param include_metadata [Boolean] whether to include a 'metadata' key with a timestamp and
    #   counts of flags by severity, alongside the 'flags' array
    # @return [String] the JSON text (pretty-printed)
    def self.create_json_from_flags(flags, json_path: nil, include_metadata: true)
      data = { 'flags' => flags.map { |flag| flag.to_h.transform_keys(&:to_s).transform_values { |value| value.is_a?(Symbol) ? value.to_s : value } } }

      if include_metadata
        counts_by_severity = flags.group_by(&:severity).transform_keys(&:to_s).transform_values(&:size)
        data['metadata'] = {
          'generated_at' => Time.now.utc.iso8601,
          'total_flags' => flags.size,
          'counts_by_severity' => counts_by_severity
        }
      end

      json_text = JSON.pretty_generate(data)

      unless json_path.nil?
        File.open(json_path, 'w') { |file| file << json_text }
      end

      json_text
    end

    # Builds a CSV export directly from a vector of 'check' OpenStudio::Attribute objects, the
    # same input {.create_sections_from_check_attributes} takes. Works without a QAQCRunner, so
    # any existing code that manually builds a `check_elems` vector (as every check method has
    # always returned, and as `test/modules/qaqc/test_qaqc.rb` does today) can export to CSV with
    # no other changes. Since flags are flattened to plain strings once they become attributes,
    # only `check_name`, `category`, `description`, `severity` (parsed from the leading
    # `[SEVERITY]` tag, if present), and the full flag `message` text are available as columns -
    # not the richer per-flag fields (object_type, object_name, etc.) that
    # {.create_csv_from_flags} can include.
    #
    # @param check_elems [OpenStudio::AttributeVector, Array<OpenStudio::Attribute>] vector of
    #   'check' attributes
    # @param csv_path [String, nil] file path to write the CSV to; if nil, only the CSV text is returned
    # @return [String] the CSV text
    def self.create_csv_from_check_attributes(check_elems, csv_path: nil)
      csv_text = CSV.generate do |csv|
        csv << ['check_name', 'category', 'description', 'severity', 'message']
        check_elems.each do |check|
          check_name, category, description, flag_texts = parse_check_attribute(check)
          if flag_texts.empty?
            csv << [check_name, category, description, '', '']
          else
            flag_texts.each do |text|
              csv << [check_name, category, description, QAQCFlag.severity_from_text(text), text]
            end
          end
        end
      end

      unless csv_path.nil?
        File.open(csv_path, 'w') { |file| file << csv_text }
      end

      csv_text
    end

    # JSON equivalent of {.create_csv_from_check_attributes}; see that method for the same
    # fidelity caveat (no object_type/object_name/etc., only what survives in flattened flag text).
    #
    # @param check_elems [OpenStudio::AttributeVector, Array<OpenStudio::Attribute>] vector of
    #   'check' attributes
    # @param json_path [String, nil] file path to write the JSON to; if nil, only the JSON text is returned
    # @param include_metadata [Boolean] whether to include a 'metadata' key with a timestamp and total check/flag counts
    # @return [String] the JSON text (pretty-printed)
    def self.create_json_from_check_attributes(check_elems, json_path: nil, include_metadata: true)
      checks = check_elems.map do |check|
        check_name, category, description, flag_texts = parse_check_attribute(check)
        {
          'check_name' => check_name,
          'category' => category,
          'description' => description,
          'flags' => flag_texts.map { |text| { 'severity' => QAQCFlag.severity_from_text(text), 'message' => text } }
        }
      end

      data = { 'checks' => checks }

      if include_metadata
        data['metadata'] = {
          'generated_at' => Time.now.utc.iso8601,
          'total_checks' => checks.size,
          'total_flags' => checks.sum { |check| check['flags'].size }
        }
      end

      json_text = JSON.pretty_generate(data)

      unless json_path.nil?
        File.open(json_path, 'w') { |file| file << json_text }
      end

      json_text
    end

    # Shared parsing helper for {.create_csv_from_check_attributes} and
    # {.create_json_from_check_attributes}: reads the name/category/description/flags
    # positional structure every check method's return value has always used (see
    # {.create_sections_from_check_attributes}, which parses the same structure for HTML).
    #
    # @param check [OpenStudio::Attribute] a 'check' attribute
    # @return [Array(String, String, String, Array<String>)] check_name, category, description, flag texts
    def self.parse_check_attribute(check)
      check_name = nil
      category = nil
      description = nil
      flag_texts = []
      check.valueAsAttributeVector.each_with_index do |value, index|
        case index
        when 0
          check_name = value.valueAsString
        when 1
          category = value.valueAsString
        when 2
          description = value.valueAsString
        else
          flag_texts << value.valueAsString
        end
      end
      [check_name, category, description, flag_texts]
    end
    private_class_method :parse_check_attribute
  end
end
