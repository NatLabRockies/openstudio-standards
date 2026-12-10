module OpenstudioStandards
  module QAQC
    # Checks total site EUI against a separately simulated benchmark.
    #
    # @note This is a reasonableness comparison, not a standards-compliance determination.
    # @param category [String] reporting category
    # @param target_standard [String] benchmark standard template for reporting
    # @param benchmark_sql [OpenStudio::SqlFile, nil] connected annual benchmark SQL
    # @param min_pass_pct [Numeric] allowed fractional decrease below the benchmark
    # @param max_pass_pct [Numeric] allowed fractional increase above the benchmark
    # @param name_only [Boolean] return metadata without running the check
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_eui(category, target_standard, benchmark_sql: nil, min_pass_pct: 0.2, max_pass_pct: 0.2, name_only: false)
      result = CheckResult.new(check_method: __method__.to_s, name: 'EUI Reasonableness', category: category,
                               description: "Compare total site EUI against a separately simulated #{target_standard} benchmark.")
      return [result.name, result.category, result.description] if name_only

      begin
        actual = benchmark_annual_euis(@sql)
        expected = benchmark_annual_euis(benchmark_sql)
        comparisons = [['Total', actual[:total], expected[:total], min_pass_pct, max_pass_pct, 0.0]]
        result.flags.concat(benchmark_eui_flags(comparisons, result.check_method, standard: target_standard))
      rescue StandardError => e
        result.fail!(e)
        result.flags << QAQCFlag.new(severity: :info, message: e.backtrace.join("\n"), check_method: result.check_method) if @error_backtrace
      end
      result
    end

    # Checks end-use site EUIs against a separately simulated benchmark.
    #
    # @note This is a reasonableness comparison, not a standards-compliance determination.
    #   A finding must exceed both the fractional tolerance and the absolute minimum.
    # @param category [String] reporting category
    # @param target_standard [String] benchmark standard template for reporting
    # @param benchmark_sql [OpenStudio::SqlFile, nil] connected annual benchmark SQL
    # @param min_pass_pct [Numeric] allowed fractional decrease below the benchmark
    # @param max_pass_pct [Numeric] allowed fractional increase above the benchmark
    # @param end_use_minimum [Numeric] minimum absolute difference in kBtu/ft^2
    # @param name_only [Boolean] return metadata without running the check
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_eui_by_end_use(category, target_standard, benchmark_sql: nil, min_pass_pct: 0.3,
                                  max_pass_pct: 0.3, end_use_minimum: 3.0, name_only: false)
      result = CheckResult.new(check_method: __method__.to_s, name: 'End Use by Category', category: category,
                               description: "Compare end-use site EUIs against a separately simulated #{target_standard} benchmark.")
      return [result.name, result.category, result.description] if name_only

      begin
        actual = benchmark_annual_euis(@sql)
        expected = benchmark_annual_euis(benchmark_sql)
        comparisons = actual[:end_uses].map do |name, value|
          [name, value, expected[:end_uses].fetch(name), min_pass_pct, max_pass_pct, end_use_minimum]
        end
        result.flags.concat(benchmark_eui_flags(comparisons, result.check_method, standard: target_standard))
      rescue StandardError => e
        result.fail!(e)
        result.flags << QAQCFlag.new(severity: :info, message: e.backtrace.join("\n"), check_method: result.check_method) if @error_backtrace
      end
      result
    end
  end
end
