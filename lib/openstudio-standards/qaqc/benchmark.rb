require 'tmpdir'

module OpenstudioStandards
  module QAQC
    # Creates and simulates a benchmark using DOE prototype geometry and Create Typical.
    #
    # @param model [OpenStudio::Model::Model] model whose weather and climate zone are used
    # @param building_type [String, nil] typical building type, e.g. 'SmallOffice'
    # @param template [String, nil] registered 90.1 template, e.g. '90.1-2013'
    # @param run_parent [String, nil] existing directory for a new unique simulation directory
    # @param hvac_system_type [String, nil] Create Typical HVAC system type
    # @param hvac_delivery_type [String, nil] Create Typical inferred HVAC delivery type
    # @param heating_fuel [String, nil] Create Typical inferred HVAC heating fuel
    # @param cooling_fuel [String, nil] Create Typical inferred HVAC cooling fuel
    # @param service_water_heating_fuel [String, nil] Create Typical service water heating fuel
    # @return [Hash] benchmark model, connected SQL, and simulation directory
    # @raise [ArgumentError] if the input, prototype, weather, or climate zone is unavailable
    # @raise [RuntimeError] if model creation or simulation fails
    # @note This is a comparable typical building, not an Appendix G compliance baseline.
    #   Explicit system names determine HVAC fuels; delivery and fuel overrides apply to
    #   inferred systems. Omitted options retain Create Typical defaults.
    def self.create_and_run_benchmark(model, building_type: nil, template: nil, run_parent: nil,
                                      hvac_system_type: nil, hvac_delivery_type: nil, heating_fuel: nil,
                                      cooling_fuel: nil, service_water_heating_fuel: nil)
      raise ArgumentError, 'A source model is required for the benchmark.' if model.nil?
      unless template.is_a?(String) && /\A90\.1-\d{4}\z/ =~ template && Standard::STANDARDS_LIST.key?(template)
        raise ArgumentError, "Benchmark template must be a registered 90.1 vintage: #{template.inspect}."
      end

      prototype_name = "#{template}_#{building_type}"
      unless building_type.is_a?(String) && Standard::STANDARDS_LIST.key?(prototype_name)
        raise ArgumentError, "No DOE prototype geometry is registered for #{prototype_name.inspect}."
      end

      weather_path = OpenstudioStandards::Weather.model_get_full_weather_file_path(model)
      raise ArgumentError, 'The source model needs an accessible weather file.' if weather_path.empty?

      climate_zone = OpenstudioStandards::Weather.model_get_climate_zone(model)
      raise ArgumentError, 'The source model needs an assigned climate zone.' if climate_zone.empty?
      if !run_parent.nil? && !File.directory?(run_parent)
        raise ArgumentError, "Benchmark run parent is not a directory: #{run_parent.inspect}."
      end
      if !hvac_delivery_type.nil? && !['Forced Air', 'Hydronic'].include?(hvac_delivery_type)
        raise ArgumentError, "Unknown HVAC delivery type: #{hvac_delivery_type.inspect}."
      end

      fuel_options = {
        heating_fuel: [heating_fuel, ['Electricity', 'NaturalGas', 'DistrictHeating', 'DistrictHeatingWater', 'DistrictHeatingSteam', 'DistrictAmbient']],
        cooling_fuel: [cooling_fuel, ['Electricity', 'DistrictCooling', 'DistrictAmbient']],
        service_water_heating_fuel: [service_water_heating_fuel, ['Inferred', 'Electricity', 'NaturalGas', 'DistrictHeating', 'DistrictHeatingWater', 'DistrictHeatingSteam', 'HeatPump']]
      }
      fuel_options.each do |name, pair|
        raise ArgumentError, "Unknown #{name}: #{pair[0].inspect}." if !pair[0].nil? && !pair[1].include?(pair[0])
      end
      if !hvac_system_type.nil? && hvac_system_type != 'Inferred' &&
         [hvac_delivery_type, heating_fuel, cooling_fuel].any? { |value| !value.nil? }
        raise ArgumentError, 'HVAC delivery and fuels apply only to inferred systems; explicit system types specify their own architecture and fuels.'
      end

      prototype = Standard.build(prototype_name)
      # The prototype loader also supports geometry embedded in the OpenStudio CLI.
      benchmark = prototype.send(:load_geometry_osm, prototype.geometry_file)
      raise "Could not load benchmark geometry for #{prototype_name}." unless benchmark

      OpenstudioStandards::Weather.model_set_building_location(benchmark, weather_file_path: weather_path.get.to_s, climate_zone: climate_zone)
      if benchmark.getDesignDays.empty?
        model.getDesignDays.each { |day| day.clone(benchmark) }
      end
      raise 'Benchmark sizing requires design days in the weather DDY or source model.' if benchmark.getDesignDays.empty?

      run_dir = Dir.mktmpdir('qaqc-benchmark-', run_parent)
      options = { climate_zone: climate_zone, sizing_run_directory: run_dir }
      { hvac_system_type: hvac_system_type, hvac_delivery_type: hvac_delivery_type,
        heating_fuel: heating_fuel, cooling_fuel: cooling_fuel,
        service_water_heating_fuel: service_water_heating_fuel }.each do |key, value|
        options[key] = value unless value.nil?
      end
      unless OpenstudioStandards::CreateTypical.create_typical_building_from_model(benchmark, template, **options)
        raise "Create Typical failed for benchmark #{prototype_name}; see #{run_dir}."
      end

      control = benchmark.getSimulationControl
      control.setRunSimulationforSizingPeriods(false)
      control.setRunSimulationforWeatherFileRunPeriods(true)
      standard = Standard.build(template)
      unless standard.model_run_simulation_and_log_errors(benchmark, File.join(run_dir, 'annual'))
        raise "Benchmark annual simulation failed; see #{run_dir}."
      end

      sql = benchmark.sqlFile
      raise "Benchmark simulation did not attach a connected SQL file; see #{run_dir}." if sql.empty? || !sql.get.connectionOpen

      { model: benchmark, sql: sql.get, run_dir: run_dir }
    end

    # Compares annual total and end-use site EUI with a separately simulated benchmark.
    #
    # @param category [String] category for the check
    # @param benchmark_sql [OpenStudio::SqlFile, nil] connected benchmark simulation SQL
    # @param total_tolerance [Numeric] fractional difference from benchmark total EUI
    # @param end_use_tolerance [Numeric] fractional difference from benchmark end-use EUI
    # @param end_use_minimum [Numeric] minimum absolute end-use difference in kBtu/ft^2
    # @param name_only [Boolean] return the check name, category, and description without running
    # @return [CheckResult, Array<String>] check result or check metadata
    # @note Both SQL files must cover 8760 or 8784 hours and contain total site energy,
    #   total building area and end-use results. This is not a standard compliance test.
    def self.check_benchmark_eui_comparison(category, benchmark_sql: nil, total_tolerance: 0.2,
                                            end_use_tolerance: 0.3, end_use_minimum: 3.0, name_only: false)
      name = 'Simulated Benchmark EUI Comparison'
      description = 'Compare total and end-use site EUI against a separately simulated benchmark.'
      return [name, category, description] if name_only

      [total_tolerance, end_use_tolerance, end_use_minimum].each do |value|
        raise ArgumentError, 'Benchmark tolerances must be finite nonnegative numbers.' unless value.is_a?(Numeric) && value.finite? && value >= 0
      end
      raise ArgumentError, 'A connected benchmark SQL file is required.' if benchmark_sql.nil? || !benchmark_sql.connectionOpen

      actual = benchmark_annual_euis(@sql)
      expected = benchmark_annual_euis(benchmark_sql)
      result = CheckResult.new(check_method: __method__.to_s, name: name, category: category, description: description)

      comparisons = [['Total', actual[:total], expected[:total], total_tolerance, total_tolerance, 0.0]]
      actual[:end_uses].each do |name, value|
        comparisons << [name, value, expected[:end_uses].fetch(name), end_use_tolerance, end_use_tolerance, end_use_minimum]
      end
      result.flags.concat(benchmark_eui_flags(comparisons, result.check_method))
      result
    end

    # @api private
    def self.benchmark_eui_flags(comparisons, check_method, standard: nil)
      flags = []
      comparisons.each do |name, value, target, min_tolerance, max_tolerance, minimum|
        unless [min_tolerance, max_tolerance, minimum].all? { |number| number.is_a?(Numeric) && number.finite? && number >= 0 }
          raise ArgumentError, 'Benchmark tolerances must be finite nonnegative numbers.'
        end

        tolerance = value < target ? min_tolerance : max_tolerance
        difference = (value - target).abs
        next unless difference > minimum && difference > target.abs * tolerance

        direction = value > target ? 'above' : 'below'
        delta = "#{difference.round(2)} kBtu/ft^2"
        delta += " (#{(100.0 * difference / target.abs).round(1)}%)" unless target.zero?
        message = "#{name} EUI is #{value.round(2)} kBtu/ft^2, #{direction} the benchmark #{target.round(2)} kBtu/ft^2 by #{delta}."
        flag = QAQCFlag.new(severity: :warning, message: message, object_type: name == 'Total' ? 'Building' : 'EndUse',
                            object_name: name, check_method: check_method, standard: standard,
                            actual_value: value, expected_value: target)
        flags << flag
      end
      flags
    end

    # @api private
    def self.benchmark_annual_euis(sql)
      raise ArgumentError, 'A connected simulation SQL file is required.' if sql.nil? || !sql.connectionOpen

      query = "SELECT Value FROM TabularDataWithStrings WHERE ReportName='AnnualBuildingUtilityPerformanceSummary' " \
              "AND ReportForString='Entire Facility' AND TableName='Building Area' " \
              "AND RowName='Total Building Area' AND ColumnName='Area' AND Units='m2'"
      area = sql.execAndReturnFirstDouble(query)
      total = sql.totalSiteEnergy
      end_uses = sql.endUses
      hours = sql.hoursSimulated
      raise 'Annual simulation SQL is missing total building area, site energy, end-use results, or simulated hours.' if area.empty? || total.empty? || end_uses.empty? || hours.empty?
      raise 'Annual simulation SQL has a nonpositive total building area.' unless area.get > 0
      raise 'Benchmark comparison requires a complete annual simulation (8760 or 8784 hours).' unless [8760.0, 8784.0].include?(hours.get)

      factor = OpenStudio.convert(1.0, 'GJ/m^2', 'kBtu/ft^2').get / area.get
      fuels = OpenStudio::EndUseFuelType.getValues.map { |value| OpenStudio::EndUseFuelType.new(value) }
      fuels.reject! { |fuel| fuel.valueName == 'Water' }
      values = {}
      OpenStudio::EndUseCategoryType.getValues.each do |value|
        category = OpenStudio::EndUseCategoryType.new(value)
        energy = fuels.inject(0.0) { |sum, fuel| sum + end_uses.get.getEndUse(fuel, category) }
        values[category.valueDescription] = energy * factor
      end
      { total: total.get * factor, end_uses: values, area_m2: area.get }
    end
  end
end
