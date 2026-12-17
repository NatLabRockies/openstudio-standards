# Module to apply QAQC checks to a model
module OpenstudioStandards
  module QAQC
    # Structured representation of a single QAQC issue raised by a check method.
    #
    # Flags retain their metadata through checks, reporting, and export.
    #
    # @example Flagging an equipment efficiency issue
    #   flag = OpenstudioStandards::QAQC::QAQCFlag.new(
    #     severity: :error,
    #     message: "COP of 2.8 for Chiller 1 is 15% below the expected value of 3.3.",
    #     object_type: 'ChillerElectricEIR',
    #     object_name: 'Chiller 1',
    #     check_method: 'check_hvac_efficiency',
    #     standard: '90.1-2013',
    #     actual_value: 2.8,
    #     expected_value: 3.3,
    #     suggested_fix: 'Increase the chiller reference COP to meet the standard minimum efficiency.'
    #   )
    #   result.flags << flag
    class QAQCFlag
      # Allowed severity levels.
      # :error   - model fails to meet the standard or contains an invalid configuration; must be fixed
      # :warning - model may not meet the standard, or a value is outside typical expectations; should be reviewed
      # :info    - informational; model is valid but the condition is worth noting
      SEVERITIES = [:error, :warning, :info].freeze

      attr_reader :severity, :message, :object_type, :object_name, :check_method,
                  :standard, :actual_value, :expected_value, :suggested_fix, :report_group

      # @param severity [Symbol, String] one of :error, :warning, :info (see SEVERITIES); required
      # @param message [String] human-readable description of the issue; required
      # @param object_type [String] the OpenStudio object class name affected, e.g. 'ThermalZone'
      # @param object_name [String] the name of the affected object
      # @param check_method [String] the name of the check method that raised this flag, e.g. 'check_hvac_efficiency'
      # @param standard [String] the standard template the check was run against, e.g. '90.1-2013'
      # @param actual_value [Numeric] the value found in the model
      # @param expected_value [Numeric] the value expected by the standard or typical practice
      # @param suggested_fix [String] actionable guidance for resolving the issue
      # @param report_group [String, nil] shared issue description for grouping similar HTML findings;
      #   use the same description only for findings representing the same condition
      # @raise [ArgumentError] if severity is nil or not one of SEVERITIES, or if message is nil/empty
      # @note severity and message use nil-defaulting keyword arguments rather than required keyword
      #   arguments (e.g. `severity:` without a default) to stay parseable under this gem's
      #   required_ruby_version; see openstudio-standards.gemspec.
      def initialize(severity: nil, message: nil, object_type: nil, object_name: nil, check_method: nil,
                     standard: nil, actual_value: nil, expected_value: nil, suggested_fix: nil, report_group: nil)
        raise ArgumentError, 'QAQCFlag requires a severity.' if severity.nil?
        raise ArgumentError, 'QAQCFlag message cannot be nil or empty.' if message.nil? || message.to_s.strip.empty?

        @severity = severity.to_s.downcase.to_sym
        unless SEVERITIES.include?(@severity)
          raise ArgumentError, "QAQCFlag severity must be one of #{SEVERITIES.join(', ')}, got #{severity.inspect}."
        end

        @message = message.to_s
        @object_type = object_type
        @object_name = object_name
        @check_method = check_method
        @standard = standard
        @actual_value = actual_value
        @expected_value = expected_value
        @suggested_fix = suggested_fix
        @report_group = report_group
      end

      # Renders the flag as a plain string with a leading severity tag, e.g. "[ERROR] message text".
      # A suggested fix, if present, is appended as a separate sentence.
      #
      # @return [String] the rendered flag text
      def to_s
        text = "[#{@severity.to_s.upcase}] #{@message}"
        text += " Suggested fix: #{@suggested_fix}" unless @suggested_fix.nil? || @suggested_fix.to_s.strip.empty?
        text
      end

      # Converts the flag to a Hash of its export fields. HTML-only report grouping is not exported.
      #
      # @return [Hash] hash of all flag fields
      def to_h
        {
          severity: @severity,
          message: @message,
          object_type: @object_type,
          object_name: @object_name,
          check_method: @check_method,
          standard: @standard,
          actual_value: @actual_value,
          expected_value: @expected_value,
          suggested_fix: @suggested_fix
        }
      end

      # Builds a flag describing a Ruby exception that prevented a check from completing.
      # Intended for use in the rescue block of a check method, in place of a manually
      # constructed "Error prevented QAQC check from running" flag.
      #
      # @param exception [StandardError] the rescued exception
      # @param check_method [String] the name of the check method that raised the exception
      # @return [QAQCFlag] an :error severity flag describing the exception
      def self.from_exception(exception, check_method: nil)
        new(
          severity: :error,
          message: "Error prevented QAQC check from running (#{exception}).",
          check_method: check_method
        )
      end
    end
  end
end
