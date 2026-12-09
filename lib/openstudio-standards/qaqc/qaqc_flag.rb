# Module to apply QAQC checks to a model
module OpenstudioStandards
  module QAQC
    # Structured representation of a single QAQC issue raised by a check method.
    #
    # QAQCFlag standardizes the metadata attached to a flagged issue (severity,
    # affected object, suggested fix, etc.) while still rendering down to the
    # plain string that OpenStudio::Attribute.new('flag', ...) has always expected.
    # This keeps the check methods and QAQC reporting backward compatible with
    # existing measures and tests while enabling richer filtering and export
    # (e.g. severity-based coloring, CSV/JSON export) in the future.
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
    #   check_elems << flag.to_attribute
    class QAQCFlag
      # Allowed severity levels.
      # :error   - model fails to meet the standard or contains an invalid configuration; must be fixed
      # :warning - model may not meet the standard, or a value is outside typical expectations; should be reviewed
      # :info    - informational; model is valid but the condition is worth noting
      SEVERITIES = [:error, :warning, :info].freeze

      attr_reader :severity, :message, :object_type, :object_name, :check_method,
                  :standard, :actual_value, :expected_value, :suggested_fix

      # @param severity [Symbol, String] one of :error, :warning, :info (see SEVERITIES); required
      # @param message [String] human-readable description of the issue; required
      # @param object_type [String] the OpenStudio object class name affected, e.g. 'ThermalZone'
      # @param object_name [String] the name of the affected object
      # @param check_method [String] the name of the check method that raised this flag, e.g. 'check_hvac_efficiency'
      # @param standard [String] the standard template the check was run against, e.g. '90.1-2013'
      # @param actual_value [Numeric] the value found in the model
      # @param expected_value [Numeric] the value expected by the standard or typical practice
      # @param suggested_fix [String] actionable guidance for resolving the issue
      # @raise [ArgumentError] if severity is nil or not one of SEVERITIES, or if message is nil/empty
      # @note severity and message use nil-defaulting keyword arguments rather than required keyword
      #   arguments (e.g. `severity:` without a default) to stay parseable under this gem's
      #   required_ruby_version; see openstudio-standards.gemspec.
      def initialize(severity: nil, message: nil, object_type: nil, object_name: nil, check_method: nil,
                     standard: nil, actual_value: nil, expected_value: nil, suggested_fix: nil)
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
        record!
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

      # Converts the flag to an OpenStudio::Attribute named 'flag', matching the format
      # that QAQC check methods have always used, so existing reporting and tests keep working.
      #
      # @return [OpenStudio::Attribute] attribute named 'flag' with the rendered string as its value
      def to_attribute
        OpenStudio::Attribute.new('flag', to_s)
      end

      # Converts the flag to a Hash of its structured fields, for future export (CSV, JSON) or aggregation.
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

      # Parses a leading "[SEVERITY]" tag from flag text produced by #to_s.
      #
      # @param text [String] flag text, as returned by OpenStudio::Attribute#valueAsString
      # @return [Symbol, nil] the severity symbol if a recognized tag is found at the start of the text, otherwise nil
      def self.severity_from_text(text)
        return nil if text.nil?

        match = text.to_s.match(/\A\[(ERROR|WARNING|INFO)\]/)
        return nil if match.nil?

        match[1].downcase.to_sym
      end

      # --- Opt-in flag recording registry (used by QAQCRunner) ---
      #
      # QAQCFlag#to_attribute renders a flag down to a plain string, which is all that
      # OpenStudio::Attribute (and therefore the existing check methods, reporting.rb, and the
      # test suite) have ever needed. That rendered string only preserves severity, message, and
      # suggested_fix text; object_type, object_name, check_method, standard, actual_value, and
      # expected_value are lost once a flag becomes an Attribute.
      #
      # Rather than changing any of the 26 existing check methods (which all build their own
      # OpenStudio::AttributeVector and call `QAQCFlag.new(...).to_attribute` directly) to also
      # report flags through some other channel, QAQCFlag can optionally record every flag it
      # constructs into a class-level registry. QAQCRunner turns recording on immediately before
      # calling a check method and off immediately after, so it can capture the fully structured
      # QAQCFlag objects for that one check without requiring any changes to the check itself.
      #
      # Recording defaults to off, so calling `QAQCFlag.new(...)` directly (as every existing
      # check method does today) has no behavior change and no memory growth.
      class << self
        # @return [Boolean] whether flag recording is currently active
        def recording?
          @recording ||= false
        end

        # Clears the registry and turns recording on.
        #
        # @return [void]
        def start_recording!
          @recorded_flags = []
          @recording = true
          nil
        end

        # Turns recording off. The registry contents are left in place so callers can still
        # read {.recorded_flags} after stopping; call {.start_recording!} again to clear it.
        #
        # @return [void]
        def stop_recording!
          @recording = false
          nil
        end

        # @return [Array<QAQCFlag>] all flags constructed since the most recent {.start_recording!}
        def recorded_flags
          @recorded_flags ||= []
        end
      end

      # Appends this flag to the recording registry if recording is active. Called automatically
      # at the end of {#initialize}; has no effect (and no cost beyond the boolean check) when
      # recording is off, which is the default.
      #
      # @return [void]
      def record!
        self.class.recorded_flags << self if self.class.recording?
        nil
      end
      private :record!
    end
  end
end
