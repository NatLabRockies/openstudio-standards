module OpenstudioStandards
  module QAQC
    # A check's metadata, structured findings, and execution outcome.
    # @note Model findings and execution failures are distinct: an error-severity finding
    #   does not mean that the check itself failed to execute.
    class CheckResult
      attr_accessor :name, :category, :description, :elapsed_seconds, :phase, :reference_basis, :details
      attr_reader :check_method, :flags, :execution_error, :skip_reason

      # @!attribute elapsed_seconds
      #   @return [Float, nil] check execution time from the runner; nil if not timed
      # @!attribute phase
      #   @return [Symbol, nil] :pre_simulation, :post_simulation, or nil if unknown
      # @!attribute details
      #   @return [Hash, nil] structured check-specific details

      # @param check_method [String, nil] check method identifier
      # @param name [String, nil] display name
      # @param category [String, nil] reporting category
      # @param description [String, nil] check description
      # @param flags [Array<QAQCFlag>] findings raised by the check
      # @param skip_reason [String, nil] why the check was not executed
      # @param reference_basis [String, nil] source used for the comparison
      def initialize(check_method: nil, name: nil, category: nil, description: nil, flags: [], skip_reason: nil, reference_basis: nil)
        @check_method = check_method
        @name = name
        @category = category
        @description = description
        @flags = flags.dup
        @skip_reason = skip_reason
        @execution_error = nil
        @elapsed_seconds = nil
        @phase = nil
        @reference_basis = reference_basis
        @details = nil
      end

      # @return [Symbol] :passed, :findings, :skipped, or :execution_error
      def status
        return :execution_error unless @execution_error.nil?
        return :skipped unless @skip_reason.nil?

        @flags.empty? ? :passed : :findings
      end

      # Records an execution failure without discarding earlier findings.
      # @param exception [StandardError] exception raised while checking the model
      # @return [CheckResult] this result
      def fail!(exception)
        @execution_error = "#{exception.class}: #{exception.message}"
        @flags << QAQCFlag.from_exception(exception, check_method: @check_method)
        self
      end

      # @return [Hash] JSON-ready metadata, execution outcome, and findings
      def to_h
        {
          check_method: @check_method, name: @name, category: @category, description: @description,
          status: status, skip_reason: @skip_reason, execution_error: @execution_error,
          elapsed_seconds: @elapsed_seconds, phase: @phase, reference_basis: @reference_basis, details: @details,
          flags: @flags.map(&:to_h)
        }
      end
    end
  end
end
