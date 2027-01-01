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

    # Compares annual peak hourly heating and cooling energy inputs with a simulated benchmark.
    # @note This is a reasonableness comparison, not a standards requirement. Peaks are
    #   independent building-level peaks, not loads delivered to zones or area-normalized
    #   values. Hourly end-use meters are summed across fuels at each hour before finding
    #   the peak. Annual end-use totals are reported to the nearest 0.01 GJ by the SDK.
    # @param category [String] reporting category
    # @param benchmark_sql [OpenStudio::SqlFile, nil] connected benchmark simulation SQL
    # @param tolerance [Numeric] allowed fractional difference from each benchmark peak
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_heating_cooling_peak_demand(category, benchmark_sql: nil, tolerance: 0.3, name_only: false)
      controls_check(__method__, 'Heating and Cooling Peak Energy Input', category,
                     'Compare coincident hourly end-use energy-input peaks with a simulated benchmark.', name_only) do |result|
        controls_validate_number!('tolerance', tolerance)
        actual_context = qaqc_annual_end_use_context(@sql, 'Model', result)
        benchmark_context = qaqc_annual_end_use_context(benchmark_sql, 'Benchmark', result)
        next if actual_context.nil? || benchmark_context.nil?

        ['Heating', 'Cooling'].each do |end_use|
          actual = qaqc_hourly_end_use_peak(@sql, actual_context, end_use, 'Model', result)
          benchmark = qaqc_hourly_end_use_peak(benchmark_sql, benchmark_context, end_use, 'Benchmark', result)
          next if actual.nil? || benchmark.nil?
          next unless (actual - benchmark).abs > benchmark * tolerance

          result.flags << QAQCFlag.new(
            severity: :warning, check_method: result.check_method, object_type: 'EndUse', object_name: end_use,
            actual_value: actual, expected_value: benchmark,
            message: "#{end_use} peak hourly energy input is #{actual.round(2)} kW versus #{benchmark.round(2)} kW for the benchmark, outside the #{(tolerance * 100).round(1)}% tolerance. These are independent whole-building peaks, not delivered loads or area-normalized values.",
            fix: 'Review building size, fuel mix, schedules, equipment operation, and benchmark similarity.'
          )
        end
      end
    end

    # Compares annual interior-lighting electricity with continuous full-design operation.
    # @note This is a building-level reasonableness check, not a standards requirement.
    #   Annual SQL energy is rounded to 0.01 GJ; model space multipliers are included.
    # @param category [String] reporting category
    # @param minimum_fraction [Numeric] warning threshold as a fraction of full-year design use
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_annual_lighting_use(category, minimum_fraction: 0.1, name_only: false)
      controls_check(__method__, 'Annual Interior Lighting Use', category,
                     'Compare annual interior-lighting electricity with continuous design-power operation.', name_only) do |result|
        controls_validate_number!('minimum_fraction', minimum_fraction, maximum: 1.0)
        context = qaqc_annual_end_use_context(@sql, 'Model', result)
        next if context.nil?

        spaces = @model.getSpaces
        unassigned = spaces.select { |space| space.thermalZone.empty? && space.lightingPower > 0 }
        unless unassigned.empty?
          qaqc_unavailable(result, 'Interior Lighting', 'Spaces with lighting but no thermal zone prevent a reliable building-level design comparison.')
          next
        end
        design_w = spaces.sum { |space| space.lightingPower * space.multiplier }
        unless design_w.finite? && design_w > 0
          qaqc_unavailable(result, 'Interior Lighting', 'No positive finite building interior-lighting design power is available; annual lighting use was not assessed.')
          next
        end
        actual_gj = context[:end_uses].getEndUse(OpenStudio::EndUseFuelType.new('Electricity'),
                                                 OpenStudio::EndUseCategoryType.new('InteriorLights'))
        unless actual_gj.finite? && actual_gj >= 0
          qaqc_unavailable(result, 'Interior Lighting', 'Annual interior-lighting electricity is invalid; annual lighting use was not assessed.')
          next
        end
        design_gj = design_w * context[:hours] * 3600.0 / 1.0e9
        fraction = actual_gj / design_gj
        next if minimum_fraction.zero?

        threshold_gj = design_gj * minimum_fraction
        if actual_gj - 0.005 < threshold_gj && actual_gj + 0.005 >= threshold_gj
          qaqc_unavailable(result, 'Interior Lighting', 'Annual lighting energy is too close to the threshold to assess reliably because SQL end-use values are rounded to 0.01 GJ.')
          next
        end
        next unless fraction < minimum_fraction

        result.flags << QAQCFlag.new(
          severity: :warning, check_method: result.check_method, object_type: 'EndUse', object_name: 'Interior Lighting',
          actual_value: fraction, expected_value: minimum_fraction,
          message: "Annual interior-lighting electricity is #{actual_gj.round(2)} GJ, #{(fraction * 100).round(1)}% of #{design_gj.round(2)} GJ at continuous design power; this is below #{(minimum_fraction * 100).round(1)}%.",
          fix: 'Review interior-lighting schedules, controls, design loads, and whether low operating hours are intentional.'
        )
      end
    end

    # @api private
    def self.qaqc_unavailable(result, object_name, message)
      result.flags << QAQCFlag.new(severity: :info, check_method: result.check_method,
                                   object_type: 'EndUse', object_name: object_name, message: message,
                                   fix: 'Resolve the missing or invalid input or simulation data identified in this finding, then rerun the comparison. Do not interpret unavailable results as zero.')
    end

    # @api private
    def self.qaqc_annual_end_use_context(sql, label, result)
      if sql.nil? || !sql.connectionOpen
        qaqc_unavailable(result, label, "#{label} simulation SQL is unavailable; annual end-use data was not assessed.")
        return nil
      end
      hours = sql.hoursSimulated
      end_uses = sql.endUses
      if hours.empty? || ![8760.0, 8784.0].include?(hours.get) || end_uses.empty?
        qaqc_unavailable(result, label, "#{label} SQL lacks a complete annual run or annual end-use results; this comparison was not assessed.")
        return nil
      end
      periods = sql.availableEnvPeriods.select do |period|
        type = sql.environmentType(period)
        type.is_initialized && type.get == OpenStudio::EnvironmentType.new('WeatherRunPeriod')
      end
      if periods.size != 1
        qaqc_unavailable(result, label, "#{label} SQL must contain exactly one weather run period; this comparison was not assessed.")
        return nil
      end
      { period: periods.first, hours: hours.get, end_uses: end_uses.get }
    end

    # @api private
    def self.qaqc_hourly_end_use_peak(sql, context, end_use, label, result)
      fuels = {
        'Electricity' => 'Electricity', 'Gas' => 'NaturalGas', 'Gasoline' => 'Gasoline', 'Diesel' => 'Diesel',
        'Coal' => 'Coal', 'FuelOil_1' => 'FuelOilNo1', 'FuelOil_2' => 'FuelOilNo2', 'Propane' => 'Propane',
        'OtherFuel_1' => 'OtherFuel1', 'OtherFuel_2' => 'OtherFuel2', 'DistrictCooling' => 'DistrictCooling',
        'DistrictHeating' => 'DistrictHeatingWater', 'DistrictHeatingSteam' => 'DistrictHeatingSteam'
      }
      available = sql.availableVariableNames(context[:period], 'Hourly').to_a
      totals = Array.new(context[:hours].to_i, 0.0)
      reference_dates = nil
      meter_count = 0
      fuel_types = OpenStudio::EndUseFuelType.getValues.map { |value| OpenStudio::EndUseFuelType.new(value) }
      fuel_types.reject! { |fuel| fuel.valueName == 'Water' }
      fuel_types.each do |fuel|
        resource = fuels[fuel.valueName]
        if resource.nil?
          qaqc_unavailable(result, end_use, "#{label} fuel #{fuel.valueName} has no supported meter mapping; the peak was not assessed.")
          return nil
        end
        annual_gj = context[:end_uses].getEndUse(fuel, OpenStudio::EndUseCategoryType.new(end_use))
        meter = "#{end_use}:#{resource}"
        unless annual_gj.finite? && annual_gj >= 0
          qaqc_unavailable(result, end_use, "#{label} annual #{meter} energy is invalid; the peak was not assessed.")
          return nil
        end
        unless available.include?(meter)
          next if annual_gj.zero?

          qaqc_unavailable(result, end_use, "#{label} #{meter} has annual energy but no hourly meter; the peak was not assessed.")
          return nil
        end
        series = sql.timeSeries(context[:period], 'Hourly', meter, '')
        if series.empty?
          qaqc_unavailable(result, end_use, "#{label} #{meter} hourly meter data is unavailable; the peak was not assessed.")
          return nil
        end
        series = series.get
        values = series.values.to_a
        dates = series.dateTimes.to_a
        interval = series.intervalLength
        valid = series.units == 'J' && interval.is_initialized && (interval.get.totalHours - 1.0).abs < 1.0e-9 &&
                values.size == totals.size && dates.size == values.size &&
                values.all? { |value| value.finite? && value >= 0 } &&
                dates.each_cons(2).all? { |first, second| ((second - first).totalHours - 1.0).abs < 1.0e-9 } &&
                (reference_dates.nil? || dates == reference_dates) &&
                ((values.sum / 1.0e9) - annual_gj).abs <= 0.0051
        unless valid
          qaqc_unavailable(result, end_use, "#{label} #{meter} hourly values, timestamps, units, or annual total are incomplete or inconsistent; the peak was not assessed.")
          return nil
        end
        reference_dates ||= dates
        values.each_with_index { |value, index| totals[index] += value }
        meter_count += 1
      end
      if meter_count.zero?
        qaqc_unavailable(result, end_use, "#{label} has no hourly #{end_use.downcase} energy-input meters; the peak was not assessed.")
        return nil
      end
      totals.max / 3_600_000.0
    end
  end
end
