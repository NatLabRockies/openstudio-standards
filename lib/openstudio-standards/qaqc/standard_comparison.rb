module OpenstudioStandards
  module QAQC
    # Policy for comparing model values with ASHRAE 90.1 reference values.
    module StandardComparison
      DEFAULT_STRICT_TOLERANCE = 0.001

      # @param mode [Symbol] :relative or :strict
      # @param tolerance [Numeric] allowed fractional difference in strict mode
      # @raise [ArgumentError] if the mode or tolerance is invalid
      def self.validate!(mode, tolerance)
        raise ArgumentError, "Unknown standard comparison mode: #{mode.inspect}." unless [:relative, :strict].include?(mode)
        return if tolerance.is_a?(Numeric) && tolerance.finite? && tolerance >= 0

        raise ArgumentError, 'Strict comparison tolerance must be a finite nonnegative number.'
      end

      # @param target [String, nil] selected standard template
      # @return [Boolean] whether the template is an ASHRAE 90.1 vintage
      def self.ashrae_90_1?(target)
        target.is_a?(String) && /\A90\.1-\d{4}\z/.match?(target)
      end

      # @param mode [Symbol] comparison mode
      # @param tolerance [Numeric] strict fractional tolerance
      # @return [String] display label for a comparison's policy
      def self.label(mode, tolerance)
        mode == :strict ? "strict matching, #{tolerance * 100}% tolerance" : 'relative reference'
      end

      # @param value [Numeric] comparison value
      # @param mode [Symbol] comparison mode
      # @param digits [Integer] decimal places in relative mode
      # @return [String, Numeric] a display value retaining strict-comparison precision
      def self.display(value, mode, digits: 2)
        mode == :strict ? value.to_s : value.round(digits)
      end
    end
  end
end
