# Module to apply QAQC checks to a model
module OpenstudioStandards
  module QAQC
    # Centralizes execution of QAQC check methods: consistent `@model`/`@sql`/`@error_backtrace`/
    # `@utility_name` context, aggregation of results and flags across many checks, prerequisite
    # handling (skip checks that need a completed simulation when no SQL file is available), and
    # delegation to {OpenstudioStandards::QAQC} reporting/export helpers.
    #
    # @note Implementation detail: every one of the existing `check_*` methods is defined as
    #   `def self.check_xxx(...)` directly on the {OpenstudioStandards::QAQC} module, and each reads
    #   its model/sql/context from bare `@model`/`@sql`/`@error_backtrace`/`@utility_name` instance
    #   variables *on that module object*, not on whatever object happens to call the method. So
    #   that existing checks keep working completely unchanged, {QAQCRunner} does not try to pass
    #   model/sql to them as arguments; instead it writes its own `@model`/`@sql`/`@error_backtrace`/
    #   `@utility_name` onto {OpenstudioStandards::QAQC} itself immediately before every check call
    #   (see {#sync_context!}). This also means two {QAQCRunner} instances cannot safely run checks
    #   concurrently (they would overwrite each other's context) - that already was, and remains, a
    #   constraint of the underlying check methods, not something introduced by this class.
    #
    # @example Running a full QAQC pass for a 90.1-2013 model with a completed annual simulation
    #   runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: model, sql: sql, error_backtrace: false)
    #   runner.run_checks(OpenstudioStandards::QAQC::QAQCRunner.default_check_specs('90.1-2013'))
    #   puts "#{runner.flags_by_severity(:error).size} error-severity flags"
    #   runner.export_json(json_path: 'qaqc_results.json')
    #   runner.export_csv(csv_path: 'qaqc_results.csv')
    #
    # @example Running named checklists before and after a simulation
    #   runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: model)
    #   runner.run_checklist(:model_readiness, target_standard: '90.1-2013')
    #   runner.prepare_simulation_outputs
    #   # Simulate the prepared model and open its annual SQL as `sql`.
    #   model.setSqlFile(sql)
    #   runner.sql = sql
    #   runner.run_checklist(:simulation_review, target_standard: '90.1-2013')
    #   runner.run_benchmark(building_type: 'SmallOffice', template: '90.1-2013')
    #   runner.run_checklist(:benchmark_comparison, target_standard: '90.1-2013')
    #   runner.create_report(output_path: 'qaqc.html', output_format: :both, reference_standard: '90.1-2013')
    #
    # @example Inspecting a failed simulation without SQL
    #   runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: model, err_path: 'run/eplusout.err')
    #   runner.run_checklist(:simulation_review)
    # @note Benchmark simulation is explicitly requested with {#run_benchmark}; alternatively,
    #   a separately simulated benchmark SQL can be supplied. The caller must supply annual
    #   results for the correct model.
    # @note The Appendix G system-type screen is not included in the checklists. Request it
    #   explicitly with `run_check(:check_hvac_system_type, 'HVAC', '90.1-2019')` for an
    #   Appendix G baseline model. It is not a full Appendix G compliance assessment.
    class QAQCRunner
      # Names of check methods that, per direct inspection of their implementation, require a
      # completed annual simulation (i.e. a connected `@sql` file, or a `@model` with
      # `setSqlFile` already called) to produce meaningful results rather than immediately
      # rescuing into a generic "cannot find simulation run period" error flag.
      #
      # This is a best-effort default based on which methods reference `@sql` directly or call a
      # helper (e.g. `OpenstudioStandards::SqlFile.*`, `@model.getUtilityBills`) that reads
      # simulation results; it is not derived from the QA/QC ("before"/"after" simulation) labels
      # used elsewhere in this module's documentation, since those don't always track actual
      # `@sql` usage (e.g. `check_hvac_capacity` and `check_air_loop_fan_power`). Override per call
      # via `run_check(..., requires_sql: true/false)` if this default is wrong for your use case.
      #
      # @note `check_internal_loads` only needs `@sql` for its `'ICC IECC 2015'` branch; it is
      #   intentionally left out of this list (treated as not requiring sql by default) since its
      #   more commonly used ASHRAE 90.1 branch does not need it. Pass `requires_sql: true`
      #   explicitly when calling it with `target_standard: 'ICC IECC 2015'`.
      SQL_REQUIRED_CHECKS = [
        'check_eui',
        'check_eui_by_end_use',
        'check_heating_cooling_peak_demand',
        'check_annual_lighting_use',
        'check_air_loop_temperatures',
        'check_plant_loop_temperatures',
        'check_simultaneous_heating_and_cooling',
        'check_hvac_equipment_part_load_ratios',
        'check_unmet_hours',
        'check_unmet_hours_diagnostics',
        'check_hvac_capacity',
        'check_calibration',
        'check_thermostat_demand_availability',
        'check_simulated_fixture_temperatures'
      ].freeze

      # Checklist phase is separate from SQL_REQUIRED_CHECKS: calibration additionally needs
      # utility bills, and the ICC internal-loads branch needs results only for that template.
      POST_SIMULATION_CHECKS = [
        :check_eui, :check_eui_by_end_use, :check_air_loop_temperatures, :check_plant_loop_temperatures,
        :check_simultaneous_heating_and_cooling, :check_hvac_equipment_part_load_ratios,
        :check_unmet_hours, :check_unmet_hours_diagnostics, :check_hvac_capacity, :check_calibration,
        :check_heating_cooling_peak_demand, :check_annual_lighting_use, :check_energyplus_diagnostics,
        :check_thermostat_demand_availability, :check_simulated_fixture_temperatures
      ].freeze
      BENCHMARK_EUI_CHECKS = [:check_eui, :check_eui_by_end_use, :check_benchmark_eui_comparison,
                              :check_heating_cooling_peak_demand].freeze
      ALIGNMENT_CHECKS = [:check_envelope_conductance, :check_hvac_efficiency].freeze
      NUMERIC_STANDARD_COMPARISONS = [:check_envelope_conductance, :check_hvac_efficiency, :check_interior_lighting].freeze
      GENERAL_MODEL_CHECKS = [
        :check_run_configuration, :check_calendar_schedule_coverage, :check_schedule_validity,
        :check_load_schedule_assignments, :check_load_accounting, :check_occupied_space_loads,
        :check_occupancy_totals, :check_coincident_load_coordination, :check_equipment_availability,
        :check_thermostat_demand_availability,
        :check_ground_temperatures_set, :check_space_enclosure, :check_surface_matching,
        :check_geometry_boundary_conditions, :check_upper_floor_boundaries, :check_surface_geometry,
        :check_subsurface_geometry, :check_space_assignments, :check_space_dimensions,
        :check_construction_completeness, :check_envelope_material_validity, :check_surface_exposure_consistency,
        :check_window_shading_controls, :check_ground_model_applicability,
        :check_exterior_shade_properties, :check_schedule_coordination, :check_thermostat_setpoint_coordination,
        :check_thermostat_setbacks, :check_design_day_load_schedules, :check_zone_sizing_factors,
        :check_zone_hvac_connectivity, :check_plant_hvac_connectivity, :check_outdoor_air_control_consistency,
        :check_hvac_hard_sized_inputs, :check_equipment_curve_physical_behavior,
        :check_equipment_curve_normalization, :check_vav_terminal_airflow, :check_combustion_elevation,
        :check_service_water_connectivity, :check_water_heater_inputs,
        :check_fixture_supply_temperatures, :check_simulated_fixture_temperatures,
        :check_unmet_hours_diagnostics,
        :check_plenum_loads, :check_occupied_zones_conditioned
      ].freeze
      WEATHER_CHECKS = [:check_site_location_matches_weather_file, :check_design_day_weather_file_alignment,
                        :check_climate_zone_matches_weather_file, :check_weather_file_anomalies,
                        :check_water_mains_temperature].freeze
      # Only checks whose thresholds or criteria depend on the selected code/template.
      STANDARD_REQUIRED_CHECKS = [
        :check_envelope_conductance, :check_internal_loads, :check_internal_loads_schedules,
        :check_demand_controlled_ventilation, :check_energy_recovery, :check_outdoor_air_rates,
        :check_supply_air_and_thermostat_temperature_difference, :check_service_hot_water,
        :check_air_loop_fan_power, :check_hvac_system_type, :check_hvac_capacity,
        :check_hvac_efficiency, :check_hvac_part_load_efficiency, :check_plant_loop_capacity,
        :check_pump_power, :check_eui, :check_eui_by_end_use
      ].freeze
      MODEL_SQL_CHECKS = [
        :check_air_loop_temperatures, :check_unmet_hours, :check_unmet_hours_diagnostics, :check_hvac_capacity,
        :check_hvac_equipment_part_load_ratios
      ].freeze
      CHECKLIST_ALIASES = {
        'qa' => 'model_readiness',
        'qc' => 'simulation_review',
        'qc_basic' => 'simulation_review',
        'ashrae_90_1' => 'reference_alignment',
        'calibration' => 'utility_bill_calibration'
      }.freeze
      CHECKLISTS = (['model_readiness', 'simulation_review', 'reference_alignment', 'utility_bill_calibration',
                     'benchmark_comparison', 'qc_benchmark'] + CHECKLIST_ALIASES.keys).freeze

      attr_reader :model, :sql, :error_backtrace, :utility_name, :comparison_mode, :strict_tolerance
      # @return [OpenStudio::SqlFile, nil] simulated benchmark results
      attr_reader :benchmark_sql
      # @return [OpenStudio::Model::Model, nil] model corresponding to benchmark results
      attr_reader :benchmark_model
      # @return [Hash] known benchmark simulation inputs
      attr_reader :benchmark_metadata
      # @return [String, nil] explicitly supplied EnergyPlus error-file path
      attr_accessor :err_path

      # @param model [OpenStudio::Model::Model] the model to check; required
      # @param sql [OpenStudio::SqlFile, nil] the completed annual simulation's sql file, if available
      # @param benchmark_sql [OpenStudio::SqlFile, nil] externally simulated benchmark results
      # @param benchmark_model [OpenStudio::Model::Model, nil] model corresponding to benchmark_sql
      # @param benchmark_metadata [Hash] known inputs for the corresponding benchmark simulation,
      #   not the model under review; unavailable fields are shown as such in reports.
      #   Keys may include :building_type, :template, :hvac_system_type, :hvac_delivery_type,
      #   :heating_fuel, :cooling_fuel, and :service_water_heating_fuel
      # @param err_path [String, nil] EnergyPlus error file, including for a failed run without SQL
      # @param error_backtrace [Boolean] whether checks should include Ruby backtraces (as :info
      #   severity flags) when they rescue an exception
      # @param utility_name [String, nil] optional utility name, used by a few checks (e.g.
      #   `check_supply_air_and_thermostat_temperature_difference`) to customize messages when a
      #   utility-specific tolerance applies
      # @param comparison_mode [Symbol] :relative or :strict for 90.1 numeric comparisons
      # @param strict_tolerance [Numeric] allowed fractional difference from a strict target
      # @raise [ArgumentError] if model is nil
      def initialize(model: nil, sql: nil, benchmark_sql: nil, benchmark_model: nil, benchmark_metadata: {}, err_path: nil,
                     error_backtrace: false, utility_name: nil, comparison_mode: :relative,
                     strict_tolerance: StandardComparison::DEFAULT_STRICT_TOLERANCE)
        raise ArgumentError, 'QAQCRunner requires a model.' if model.nil?
        raise ArgumentError, 'Benchmark metadata must be a hash.' unless benchmark_metadata.is_a?(Hash)

        StandardComparison.validate!(comparison_mode, strict_tolerance)

        @model = model
        @sql = sql
        @benchmark_sql = benchmark_sql
        @benchmark_model = benchmark_model
        @benchmark_metadata = benchmark_metadata.dup
        @err_path = err_path
        @error_backtrace = error_backtrace
        @utility_name = utility_name
        @comparison_mode = comparison_mode
        @strict_tolerance = strict_tolerance

        @check_results = []

        sync_context!
      end

      # Replaces benchmark results and clears metadata associated with the previous benchmark.
      # @param sql [OpenStudio::SqlFile, nil] new benchmark SQL
      # @return [void]
      def benchmark_sql=(sql)
        unless @benchmark_sql.equal?(sql)
          @benchmark_model = nil
          @benchmark_metadata = {}
        end
        @benchmark_sql = sql
      end

      # Replaces the sql file this runner uses for subsequent checks (e.g. after a new simulation
      # completes) and re-syncs context onto {OpenstudioStandards::QAQC}.
      #
      # @param sql [OpenStudio::SqlFile, nil]
      # @return [void]
      def sql=(sql)
        @sql = sql
        sync_context!
      end

      # Replaces the model this runner uses for subsequent checks and re-syncs context onto
      # {OpenstudioStandards::QAQC}. Replacing it clears the benchmark results, metadata, and explicit error-file path.
      # Supply matching simulation SQL for the new model before running post-simulation checks.
      #
      # @param model [OpenStudio::Model::Model]
      # @return [void]
      def model=(model)
        unless @model.equal?(model)
          self.benchmark_sql = nil
          @benchmark_model = nil
          @benchmark_metadata = {}
          @err_path = nil
        end
        @model = model
        sync_context!
      end

      # Prepares SQL, summary reports, hourly heating/cooling meters, and the output variables
      # used by the HVAC temperature, equipment part-load, and simultaneous heating/cooling
      # checks, thermostat-demand and equipment-availability comparisons, and fixture
      # mixed-water temperature comparisons.
      # Call after HVAC is built and before simulation.
      # Existing unrestricted requests with the same frequency and matching key (or `*`) are
      # reused. Existing summary reports and other meter requests are preserved, including
      # the forward translator's AllSummary default for an empty summary-report list.
      # This changes the model but does not run a simulation or update existing SQL.
      #
      # @return [Array<OpenStudio::Model::OutputVariable>] newly added variable requests;
      #   SQL, summary-report, and meter configuration changes are not included
      # @raise [RuntimeError] if a request cannot be configured
      def prepare_simulation_outputs
        unless @model.getOutputSQLite.setOptionType('SimpleAndTabular')
          raise 'Could not configure QAQC SimpleAndTabular SQL output.'
        end

        summaries = @model.getOutputTableSummaryReports
        existing_reports = summaries.summaryReports.to_a.map(&:downcase)
        required_reports = if existing_reports.empty?
                             ['AllSummary']
                           elsif existing_reports.intersect?(['allsummary', 'allsummaryandmonthly'])
                             []
                           else
                             ['HVACSizingSummary', 'SystemSummary', 'AnnualBuildingUtilityPerformanceSummary']
                           end
        required_reports.each do |report|
          next if existing_reports.include?(report.downcase)
          raise "Could not configure QAQC summary report #{report}." unless summaries.addSummaryReport(report)
        end

        ['Heating', 'Cooling'].each do |end_use|
          covered = @model.getOutputMeters.any? do |meter|
            ['*', "#{end_use.downcase}:*"].include?(meter.nameString.downcase) &&
              meter.reportingFrequency.casecmp('Hourly').zero? && !meter.cumulative && !meter.meterFileOnly
          end
          next if covered

          meter = OpenStudio::Model::OutputMeter.new(@model)
          unless meter.setName("#{end_use}:*").is_initialized && meter.setReportingFrequency('Hourly') &&
                 meter.setCumulative(false) && meter.setMeterFileOnly(false)
            meter.remove
            raise "Could not configure QAQC hourly #{end_use} meter request."
          end
        end

        requests = []
        (@model.getAirLoopHVACs + @model.getPlantLoops).each do |loop|
          ['System Node Temperature', 'System Node Standard Density Volume Flow Rate'].each do |variable|
            requests << [variable, 'Timestep', loop.supplyOutletNode.nameString]
          end
        end

        equipment = {
          'Boiler Part Load Ratio' => @model.getBoilerHotWaters,
          'Chiller Part Load Ratio' => @model.getChillerElectricEIRs,
          'Cooling Tower Fan Electric Power' => @model.getCoolingTowerSingleSpeeds + @model.getCoolingTowerTwoSpeeds + @model.getCoolingTowerVariableSpeeds,
          'Cooling Coil Total Cooling Rate' => @model.getCoilCoolingDXSingleSpeeds + @model.getCoilCoolingDXTwoSpeeds + @model.getCoilCoolingDXVariableSpeeds,
          'Heating Coil Heating Rate' => @model.getCoilHeatingGass + @model.getCoilHeatingElectrics + @model.getCoilHeatingDXSingleSpeeds
        }
        equipment.each do |variable, components|
          components.each { |component| requests << [variable, 'Hourly', component.nameString] }
        end
        @model.getAirTerminalSingleDuctVAVReheats.each do |terminal|
          ['Heating Coil Heating Rate', 'Heating Coil Air Heating Rate'].each do |variable|
            requests << [variable, 'Hourly', terminal.reheatCoil.nameString]
          end
          requests << ['Zone Air Terminal Sensible Cooling Rate', 'Hourly', "ADU #{terminal.nameString}"]
        end
        @model.getThermalZones.each do |zone|
          requests << ['Zone Predicted Sensible Load to Setpoint Heat Transfer Rate', 'Timestep', zone.nameString]
          ['Zone Air Temperature', 'Zone Thermostat Heating Setpoint Temperature',
           'Zone Thermostat Cooling Setpoint Temperature', 'Zone People Occupant Count',
           'Zone Heating Setpoint Not Met While Occupied Time',
           'Zone Cooling Setpoint Not Met While Occupied Time'].each do |variable|
            requests << [variable, 'Timestep', zone.nameString]
          end
        end
        @model.getWaterUseEquipments.each do |fixture|
          ['Water Use Equipment Mixed Water Temperature', 'Water Use Equipment Target Water Temperature',
           'Water Use Equipment Total Mass Flow Rate'].each do |variable|
            requests << [variable, 'Timestep', fixture.nameString]
          end
        end
        OpenstudioStandards::QAQC.send(:operation_availability_targets, nil, model: @model).each do |target|
          target[:schedules].each do |schedule, _mode|
            requests << ['Schedule Value', 'Timestep', schedule.nameString]
          end
        end

        existing = @model.getOutputVariables.select { |output| output.schedule.empty? }.map do |output|
          [output.variableName.downcase, output.reportingFrequency.downcase, output.keyValue.downcase]
        end
        added = []
        requests.uniq.each do |variable, frequency, key|
          normalized = [variable.downcase, frequency.downcase, key.downcase]
          next if existing.include?(normalized) || existing.include?([normalized[0], normalized[1], '*'])

          output = OpenStudio::Model::OutputVariable.new(variable, @model)
          unless output.setReportingFrequency(frequency) && output.setKeyValue(key)
            output.remove
            raise "Could not configure QAQC output request for #{variable}, #{frequency}, #{key}."
          end
          existing << normalized
          added << output
        end
        added
      end

      # Explicitly builds and simulates a benchmark and stores its model, inputs, and SQL.
      #
      # @param building_type [String, nil] typical building type
      # @param template [String, nil] registered 90.1 template for Create Typical
      # @param run_parent [String, nil] existing directory for the new unique run directory
      # @param hvac_system_type [String, nil] Create Typical HVAC system type
      # @param hvac_delivery_type [String, nil] inferred HVAC delivery type
      # @param heating_fuel [String, nil] inferred HVAC heating fuel
      # @param cooling_fuel [String, nil] inferred HVAC cooling fuel
      # @param service_water_heating_fuel [String, nil] service water heating fuel
      # @return [Hash] benchmark model, SQL, and run directory
      # @raise [ArgumentError, RuntimeError] when the benchmark cannot be built or simulated
      def run_benchmark(building_type: nil, template: nil, run_parent: nil, hvac_system_type: nil,
                        hvac_delivery_type: nil, heating_fuel: nil, cooling_fuel: nil, service_water_heating_fuel: nil)
        self.benchmark_sql = nil
        @benchmark_model = nil
        @benchmark_metadata = {}
        result = OpenstudioStandards::QAQC.create_and_run_benchmark(
          @model, building_type: building_type, template: template, run_parent: run_parent,
                  hvac_system_type: hvac_system_type, hvac_delivery_type: hvac_delivery_type,
                  heating_fuel: heating_fuel, cooling_fuel: cooling_fuel, service_water_heating_fuel: service_water_heating_fuel
        )
        @benchmark_sql = result.fetch(:sql)
        @benchmark_model = result.fetch(:model)
        @benchmark_metadata = {
          building_type: building_type, template: template, hvac_system_type: hvac_system_type,
          hvac_delivery_type: hvac_delivery_type, heating_fuel: heating_fuel, cooling_fuel: cooling_fuel,
          service_water_heating_fuel: service_water_heating_fuel
        }.transform_values { |value| value.nil? ? 'Not explicitly selected' : value }
        result
      end

      # @return [Boolean] whether this runner currently has a connected sql file available
      def sql_available?
        return false if @sql.nil?

        begin
          @sql.connectionOpen
        rescue StandardError
          false
        end
      end

      # Writes this runner's model/sql/error_backtrace/utility_name onto the
      # {OpenstudioStandards::QAQC} module, since that is where every check method reads them
      # from. Called automatically by {#initialize}, {#model=}, {#sql=}, and {#run_check}; public
      # so it can also be called directly if something else mutates the module's context between
      # runner calls.
      #
      # @return [void]
      def sync_context!
        OpenstudioStandards::QAQC.instance_variable_set(:@model, @model)
        OpenstudioStandards::QAQC.instance_variable_set(:@sql, @sql)
        OpenstudioStandards::QAQC.instance_variable_set(:@error_backtrace, @error_backtrace)
        OpenstudioStandards::QAQC.instance_variable_set(:@utility_name, @utility_name)
        nil
      end

      # Runs a single QAQC check method with consistent context, prerequisite handling, and flag
      # capture.
      #
      # @param method_name [String, Symbol] name of the check method to call, e.g. `:check_eui`
      # @param category [String] category to bin this check into (passed through to the check)
      # @param requires_sql [Boolean, Symbol] `:auto` (default) looks up {SQL_REQUIRED_CHECKS};
      #   `true`/`false` overrides the default for this call
      # @param kwargs [Hash] keyword arguments to pass to the check method, e.g. `{min_pass_pct: 0.15}`
      # @return [CheckResult] findings and execution outcome, including skipped checks
      # @note Elapsed time measures the check call, excluding prerequisite checks and reporting.
      def run_check(method_name, category, *args, requires_sql: :auto, **kwargs)
        method_name = method_name.to_s
        needs_sql = requires_sql == :auto ? SQL_REQUIRED_CHECKS.include?(method_name) : requires_sql
        phase = self.class.check_phase(method_name, args)

        if needs_sql && !sql_available?
          reason = 'requires a completed annual simulation (a connected sql file), which this QAQCRunner does not currently have.'
          return record_skipped_check(method_name, category, reason).tap do |result|
                   result.phase = phase
                   result.reference_basis = self.class.reference_basis(method_name, args, kwargs)
                 end
        end

        sync_context!
        comparison_target = method_name == 'check_interior_lighting' && args.empty? ? '90.1-2019' : args.first
        if NUMERIC_STANDARD_COMPARISONS.include?(method_name.to_sym) && StandardComparison.ashrae_90_1?(comparison_target) &&
           (method_name != 'check_interior_lighting' || kwargs[:standard_comparison])
          if (kwargs.key?(:comparison_mode) && kwargs[:comparison_mode] != @comparison_mode) ||
             (kwargs.key?(:strict_tolerance) && kwargs[:strict_tolerance] != @strict_tolerance)
            raise ArgumentError, 'Configure the 90.1 comparison mode and tolerance on the runner, not individual checks.'
          end

          kwargs[:comparison_mode] = @comparison_mode
          kwargs[:strict_tolerance] = @strict_tolerance
        end
        kwargs[:err_path] = @err_path if method_name == 'check_energyplus_diagnostics' && !kwargs.key?(:err_path) && !@err_path.nil?
        if BENCHMARK_EUI_CHECKS.include?(method_name.to_sym)
          kwargs[:benchmark_sql] = @benchmark_sql unless kwargs.key?(:benchmark_sql)
          if kwargs[:benchmark_sql].nil? || !kwargs[:benchmark_sql].connectionOpen
            return record_skipped_check(method_name, category, 'requires a connected benchmark sql file.').tap do |result|
              result.phase = phase
              result.reference_basis = self.class.reference_basis(method_name, args, kwargs)
            end
          end
        end
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        result =
          begin
            check = OpenstudioStandards::QAQC.public_send(method_name, category, *args, **kwargs)
            raise TypeError, "#{method_name} did not return a CheckResult." unless check.is_a?(CheckResult)

            check
          rescue StandardError => e
            CheckResult.new(check_method: method_name, name: method_name, category: category,
                            description: "Error invoking #{method_name}.").fail!(e)
          end
        result.elapsed_seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        result.phase = phase
        result.reference_basis ||= self.class.reference_basis(method_name, args, kwargs)
        @check_results << result
        result
      end

      # Runs a batch of checks, e.g. from {.default_check_specs}.
      #
      # @param specs [Array<Hash>] each a hash with keys `:method` (required), `:category`
      #   (required), `:args` (optional Array), `:kwargs` (optional Hash), and `:requires_sql`
      #   (optional, defaults to `:auto`), and `:requires_standard` (optional). Specs from
      #   {.checklist_specs} also have prerequisites and a :phase; custom specs may set
      #   :phase to :pre_simulation or :post_simulation.
      # @return [Array<CheckResult>] result for each spec, in order
      def run_checks(specs)
        specs.each do |spec|
          if spec.key?(:phase) && ![:pre_simulation, :post_simulation].include?(spec[:phase])
            raise ArgumentError, "Unknown QAQC check phase: #{spec[:phase].inspect}."
          end
        end
        if @sql.nil? && specs.any? { |spec| spec.key?(:prerequisites) } && !@model.sqlFile.empty?
          self.sql = @model.sqlFile.get
        end

        results = specs.map do |spec|
          prerequisites = spec.fetch(:prerequisites, [])
          method_name = spec.fetch(:method).to_s
          category = spec.fetch(:category)
          if spec[:requires_standard] && spec.fetch(:args, []).first.nil?
            next record_skipped_check(method_name, category, 'requires an explicitly selected target standard; no standard was provided.')
          end

          if prerequisites.include?(:benchmark_sql) && (@benchmark_sql.nil? || !@benchmark_sql.connectionOpen)
            reason = 'requires a connected benchmark sql file'
            reason += ' and a connected simulation sql file' unless sql_available?
            next record_skipped_check(method_name, category, "#{reason}.")
          end

          if prerequisites.include?(:utility_bills) && @model.getUtilityBills.empty?
            reason = 'requires utility bills in the model'
            reason += ' and a completed annual simulation (a connected sql file)' unless sql_available?
            next record_skipped_check(method_name, category, "#{reason}.")
          end

          if prerequisites.include?(:simulation_sql) && sql_available? && !@model.sqlFile.empty? &&
             @model.sqlFile.get.path.to_s != @sql.path.to_s
            next record_skipped_check(method_name, category, 'the model and runner are connected to different simulation sql files.')
          end

          if prerequisites.include?(:model_sql) && sql_available? &&
             (@model.sqlFile.empty? || !@model.sqlFile.get.connectionOpen)
            next record_skipped_check(method_name, category, 'requires the simulation sql file to be connected to the model with setSqlFile.')
          end

          kwargs = spec.fetch(:kwargs, {}).dup
          kwargs[:benchmark_sql] = @benchmark_sql if prerequisites.include?(:benchmark_sql)
          run_check(
            method_name,
            category,
            *spec.fetch(:args, []),
            requires_sql: spec.fetch(:requires_sql, :auto),
            **kwargs
          )
        end
        results.each_with_index do |result, index|
          spec = specs[index]
          result.phase = spec.fetch(:phase) { self.class.check_phase(spec.fetch(:method), spec.fetch(:args, [])) }
          result.reference_basis = spec[:reference_basis] if spec[:reference_basis]
          result.reference_basis ||= self.class.reference_basis(spec.fetch(:method), spec.fetch(:args, []), spec.fetch(:kwargs, {}))
        end
        results
      end

      # Runs one named checklist, accumulating results alongside other runner calls.
      #
      # @param checklist [String, Symbol] a name in {CHECKLISTS}; legacy names remain available
      # @param target_standard [String, nil] explicitly selected standard template; standard-
      #   dependent checks are skipped when nil
      # @return [Array<CheckResult>] one result per selected check
      # @raise [ArgumentError] for an unknown checklist or invalid target standard
      # @note The ASHRAE 90.1 selection is a limited alignment screen, not a compliance determination.
      def run_checklist(checklist, target_standard: nil)
        run_checks(self.class.checklist_specs(checklist, target_standard: target_standard))
      end

      # @return [Array<QAQCFlag>] every flag raised across all checks run so far, in call order
      def all_flags
        @check_results.flat_map(&:flags)
      end

      # @return [Array<CheckResult>] one entry per check call in execution order
      def check_results
        @check_results.dup
      end

      # @param severity [Symbol, String] one of QAQCFlag::SEVERITIES
      # @return [Array<QAQCFlag>] flags matching the given severity
      def flags_by_severity(severity)
        severity = severity.to_s.downcase.to_sym
        all_flags.select { |flag| flag.severity == severity }
      end

      # @param object_type [String] e.g. 'ThermalZone'
      # @param object_name [String] e.g. 'Zone 1'
      # @return [Array<QAQCFlag>] flags matching both the given object_type and object_name
      def flags_by_object(object_type, object_name)
        all_flags.select { |flag| flag.object_type == object_type && flag.object_name == object_name }
      end

      # @param category [String] the category passed to {#run_check}/{#run_checks}, e.g. 'HVAC'
      # @return [Array<QAQCFlag>] flags raised by checks run under the given category
      def flags_by_category(category)
        @check_results.select { |result| result.category == category }.flat_map(&:flags)
      end

      # @param method_name [String, Symbol] e.g. `:check_hvac_efficiency`
      # @return [Array<QAQCFlag>] flags raised by the given check method
      def flags_by_check_method(method_name)
        method_name = method_name.to_s
        @check_results.select { |result| result.check_method == method_name }.flat_map(&:flags)
      end

      # Exports all check outcomes and their structured flags.
      #
      # @param json_path [String, nil] file path to write to; if nil, only the JSON string is returned
      # @param include_metadata [Boolean] whether to include a metadata header (timestamp, counts)
      # @return [String] the JSON text
      def export_json(json_path: nil, include_metadata: true)
        OpenstudioStandards::QAQC.create_json_from_check_results(check_results, json_path: json_path, include_metadata: include_metadata)
      end

      # Exports all check outcomes and their structured flags.
      #
      # @param csv_path [String, nil] file path to write to; if nil, only the CSV string is returned
      # @return [String] the CSV text
      def export_csv(csv_path: nil)
        OpenstudioStandards::QAQC.create_csv_from_check_results(check_results, csv_path: csv_path)
      end

      # Writes the check report as HTML, Markdown, or both.
      # @param name [String] report title
      # @param output_format [String, Symbol] html (default), markdown, or both
      # @param output_path [String] output base path, optionally ending in .html or .md
      # @param reference_standard [String, nil] standard used by the checks
      # @param html_in_path [String] optional custom HTML template
      # @return [Hash{Symbol => String}] output paths keyed by :html and/or :markdown
      # @raise [ArgumentError] for an invalid output format, extension, or missing model SQL
      # @note When benchmark SQL is present, the report includes the total and end-use EUI comparison.
      def create_report(name: 'QAQC Results', output_format: :html, output_path: './report.html',
                        reference_standard: nil, html_in_path: '')
        format = output_format.to_s.downcase
        raise ArgumentError, "Unknown QAQC report format: #{output_format.inspect}." unless ['html', 'markdown', 'both'].include?(format)

        extension = File.extname(output_path).downcase
        raise ArgumentError, "Unsupported QAQC report extension: #{extension}." unless ['', '.html', '.md'].include?(extension)
        raise ArgumentError, 'A connected model SQL file is required for the benchmark report.' if !@benchmark_sql.nil? && !sql_available?

        base = extension.empty? ? output_path : output_path[0...-extension.length]
        comparison_label = StandardComparison.label(@comparison_mode, @strict_tolerance)
        sections = if @benchmark_sql.nil?
                     OpenstudioStandards::QAQC.create_sections_from_check_results(check_results, model: @model, reference_standard: reference_standard,
                                                                                                 standard_comparison: comparison_label)
                   else
                     OpenstudioStandards::QAQC.create_sections_from_check_results(
                       check_results, model_sql: @sql, benchmark_sql: @benchmark_sql,
                                      model: @model, reference_standard: reference_standard,
                                      benchmark_model: @benchmark_model, benchmark_metadata: @benchmark_metadata,
                                      standard_comparison: comparison_label
                     )
                   end
        paths = {}
        if ['html', 'both'].include?(format)
          paths[:html] = OpenstudioStandards::QAQC.create_qaqc_html(html_in_path, sections, name,
                                                                    output_path: "#{base}.html", reference_standard: reference_standard)
        end
        if ['markdown', 'both'].include?(format)
          paths[:markdown] = OpenstudioStandards::QAQC.create_qaqc_markdown(sections, name,
                                                                            output_path: "#{base}.md", reference_standard: reference_standard)
        end
        paths
      end

      # Identifies the phase for built-in checks. Unknown custom checks are left unclassified.
      # @param method_name [String, Symbol] check method
      # @param args [Array] positional check arguments
      # @return [Symbol, nil] check phase, or nil if unknown
      def self.check_phase(method_name, args = [])
        method = method_name.to_sym
        return :post_simulation if POST_SIMULATION_CHECKS.include?(method) || method == :check_benchmark_eui_comparison
        return :post_simulation if method == :check_internal_loads && args.first == 'ICC IECC 2015'
        return :pre_simulation if method == :check_hvac_system_type
        return :pre_simulation if default_check_specs.any? { |spec| spec[:method] == method }

        nil
      end

      # @param method_name [String, Symbol] check method
      # @return [String] comparison basis, or an explicit unknown label
      def self.reference_basis(method_name, args = [], kwargs = {})
        method = method_name.to_sym
        if method == :check_hvac_efficiency
          dataset = args.first || 'not specified'
          return "Standard screening (#{dataset})" if kwargs[:standard_comparison]

          return "Standard-derived reference (#{dataset}; reasonableness screen)"
        end
        if [:check_interior_lighting, :check_electric_equipment, :check_gas_equipment, :check_occupancy,
            :check_internal_loads_schedules, :check_hvac_part_load_efficiency, :check_occupant_activity].include?(method)
          dataset = args.first
          return 'Typical building defaults (dataset not specified)' if method == :check_hvac_part_load_efficiency && dataset.nil?

          dataset ||= '90.1-2019'
          return "Standard screening (#{dataset})" if method == :check_interior_lighting && kwargs[:standard_comparison]

          return "Typical building defaults (#{dataset} dataset)"
        end
        return 'Mixed comparison sources' if method == :check_internal_loads
        return 'Benchmark comparison' if BENCHMARK_EUI_CHECKS.include?(method) || method == :check_heating_cooling_peak_demand
        return 'Measured utility data' if method == :check_calibration
        return 'EnergyPlus simulation diagnostics' if method == :check_energyplus_diagnostics
        return 'Appendix G baseline system-type screen' if method == :check_hvac_system_type
        return 'Standard screening' if ALIGNMENT_CHECKS.include?(method)
        return 'General model validation' if GENERAL_MODEL_CHECKS.include?(method)
        return 'Weather data / model consistency' if WEATHER_CHECKS.include?(method)

        'Not specified'
      end

      # Builds the standard list of {#run_checks} specs for all of the check methods.
      #
      # @param target_standard [String, nil] explicitly selected standard template, e.g. '90.1-2013';
      #   standard-dependent checks are skipped when nil
      # @return [Array<Hash>] specs suitable for {#run_checks}
      def self.default_check_specs(target_standard = nil)
        specs = []
        defaults_template = target_standard || '90.1-2019'
        specs << { method: :check_energyplus_diagnostics, category: 'Simulation Diagnostics', requires_sql: false }
        specs << { method: :check_run_configuration, category: 'Simulation Configuration' }
        specs << { method: :check_calendar_schedule_coverage, category: 'Schedules' }
        specs << { method: :check_schedule_validity, category: 'Schedules' }
        specs << { method: :check_load_schedule_assignments, category: 'Internal Loads' }
        specs << { method: :check_load_accounting, category: 'Internal Loads' }
        specs << { method: :check_occupied_space_loads, category: 'Internal Loads' }
        specs << { method: :check_occupant_activity, category: 'Occupancy', args: [defaults_template], requires_standard: false }
        specs << { method: :check_occupancy_totals, category: 'Occupancy' }
        specs << { method: :check_coincident_load_coordination, category: 'Schedules' }
        specs << { method: :check_equipment_availability, category: 'HVAC' }
        specs << { method: :check_thermostat_demand_availability, category: 'HVAC' }
        specs << { method: :check_site_location_matches_weather_file, category: 'Site', args: [] }
        specs << { method: :check_design_day_weather_file_alignment, category: 'Site', args: [] }
        specs << { method: :check_climate_zone_matches_weather_file, category: 'Site', args: [] }
        specs << { method: :check_weather_file_anomalies, category: 'Site', args: [] }
        specs << { method: :check_water_mains_temperature, category: 'Site', args: [] }
        specs << { method: :check_ground_temperatures_set, category: 'Site', args: [] }
        specs << { method: :check_space_enclosure, category: 'Geometry', args: [] }
        specs << { method: :check_surface_matching, category: 'Geometry', args: [] }
        specs << { method: :check_geometry_boundary_conditions, category: 'Geometry', args: [] }
        specs << { method: :check_upper_floor_boundaries, category: 'Geometry', args: [] }
        specs << { method: :check_surface_geometry, category: 'Geometry', args: [] }
        specs << { method: :check_subsurface_geometry, category: 'Geometry', args: [] }
        specs << { method: :check_space_assignments, category: 'Geometry', args: [] }
        specs << { method: :check_space_dimensions, category: 'Geometry', args: [] }
        specs << { method: :check_construction_completeness, category: 'Envelope' }
        specs << { method: :check_envelope_material_validity, category: 'Envelope' }
        specs << { method: :check_surface_exposure_consistency, category: 'Envelope' }
        specs << { method: :check_window_shading_controls, category: 'Envelope' }
        specs << { method: :check_ground_model_applicability, category: 'Envelope' }
        specs << { method: :check_envelope_conductance, category: 'Envelope', args: [target_standard] }
        specs << { method: :check_exterior_shade_properties, category: 'Envelope' }
        specs << { method: :check_thermal_mass, category: 'Envelope' }
        specs << { method: :check_thermal_bridging, category: 'Envelope' }
        specs << { method: :check_interior_lighting, category: 'Interior Lighting', args: [defaults_template] }
        specs << { method: :check_electric_equipment, category: 'Electric Equipment', args: [defaults_template] }
        specs << { method: :check_gas_equipment, category: 'Gas Equipment', args: [defaults_template] }
        specs << { method: :check_occupancy, category: 'Occupancy', args: [defaults_template] }
        specs << { method: :check_internal_loads_schedules, category: 'Schedules', args: [defaults_template], requires_standard: false }
        if target_standard == 'ICC IECC 2015'
          specs << { method: :check_internal_loads, category: 'Internal Loads', args: [target_standard], kwargs: { include_ventilation: false } }
        end
        specs << { method: :check_schedule_coordination, category: 'Schedules', args: [target_standard] }
        specs << { method: :check_thermostat_setpoint_coordination, category: 'Schedules' }
        specs << { method: :check_thermostat_setbacks, category: 'Schedules' }
        specs << { method: :check_design_day_load_schedules, category: 'Schedules' }
        specs << { method: :check_zone_sizing_factors, category: 'HVAC' }
        specs << { method: :check_zone_hvac_connectivity, category: 'HVAC' }
        specs << { method: :check_plant_hvac_connectivity, category: 'HVAC' }
        specs << { method: :check_outdoor_air_control_consistency, category: 'Ventilation' }
        specs << { method: :check_hvac_hard_sized_inputs, category: 'HVAC' }
        specs << { method: :check_equipment_curve_physical_behavior, category: 'HVAC' }
        specs << { method: :check_equipment_curve_normalization, category: 'HVAC' }
        specs << { method: :check_vav_terminal_airflow, category: 'HVAC' }
        specs << { method: :check_combustion_elevation, category: 'HVAC' }
        specs << { method: :check_infiltration_inputs, category: 'Infiltration' }
        specs << { method: :check_demand_controlled_ventilation, category: 'Ventilation', args: [target_standard] }
        specs << { method: :check_energy_recovery, category: 'Ventilation', args: [target_standard] }
        specs << { method: :check_outdoor_air_rates, category: 'Ventilation', args: [target_standard] }
        specs << { method: :check_outdoor_air_loads, category: 'Ventilation' }
        specs << { method: :check_calibration, category: 'Calibration', args: [target_standard] }
        specs << { method: :check_plenum_loads, category: 'Zone Conditions', args: [target_standard] }
        specs << { method: :check_supply_air_and_thermostat_temperature_difference, category: 'Zone Conditions', args: [target_standard] }
        specs << { method: :check_occupied_zones_conditioned, category: 'Zone Conditions', args: [target_standard] }
        specs << { method: :check_unmet_hours, category: 'Unmet Hours', args: [target_standard] }
        specs << { method: :check_unmet_hours_diagnostics, category: 'Unmet Hours' }
        specs << { method: :check_service_hot_water, category: 'Service Water Heating', args: [target_standard] }
        specs << { method: :check_service_water_connectivity, category: 'Service Water Heating' }
        specs << { method: :check_water_heater_inputs, category: 'Service Water Heating' }
        specs << { method: :check_fixture_supply_temperatures, category: 'Service Water Heating' }
        specs << { method: :check_simulated_fixture_temperatures, category: 'Service Water Heating' }
        specs << { method: :check_air_loop_temperatures, category: 'HVAC', args: [] }
        specs << { method: :check_air_loop_fan_power, category: 'HVAC', args: [target_standard] }
        specs << { method: :check_hvac_capacity, category: 'HVAC', args: [target_standard] }
        specs << { method: :check_hvac_efficiency, category: 'HVAC', args: [target_standard] }
        specs << { method: :check_hvac_part_load_efficiency, category: 'HVAC', args: [target_standard] }
        specs << { method: :check_plant_loop_capacity, category: 'HVAC', args: [target_standard] }
        specs << { method: :check_plant_loop_temperatures, category: 'HVAC', args: [] }
        specs << { method: :check_pump_power, category: 'HVAC', args: [target_standard] }
        specs << { method: :check_simultaneous_heating_and_cooling, category: 'HVAC', args: [] }
        specs << { method: :check_hvac_equipment_part_load_ratios, category: 'HVAC', args: [] }
        specs << { method: :check_heating_cooling_peak_demand, category: 'HVAC',
                   prerequisites: [:model, :simulation_sql, :benchmark_sql], requires_sql: true }
        specs << { method: :check_annual_lighting_use, category: 'Internal Loads', requires_sql: true }
        specs << { method: :check_eui, category: 'Energy Use Intensity', args: [target_standard],
                   prerequisites: [:model, :simulation_sql, :benchmark_sql], requires_sql: true }
        specs << { method: :check_eui_by_end_use, category: 'Energy Use Intensity', args: [target_standard],
                   prerequisites: [:model, :simulation_sql, :benchmark_sql], requires_sql: true }
        specs.each do |spec|
          spec[:requires_standard] = true if !spec.key?(:requires_standard) && STANDARD_REQUIRED_CHECKS.include?(spec[:method])
        end
        specs
      end

      # Selects checks by execution phase and purpose. Simulation review excludes calibration
      # and benchmark comparisons. Benchmark comparison selects only the separately simulated
      # benchmark checks; the legacy qc_benchmark includes simulation review as well.
      #
      # @param checklist [String, Symbol] one of {CHECKLISTS}
      # @param target_standard [String, nil] explicitly selected standard template used by checks;
      #   checks that depend on a code/template are skipped when nil
      # @return [Array<Hash>] {#run_checks} specs with phase, purposes, and prerequisites
      # @raise [ArgumentError] for an unknown checklist or invalid target standard
      # @note ASHRAE 90.1 alignment includes envelope, interior lighting, and HVAC efficiency
      #   screens. The runner's comparison mode controls their tolerance and finding severity;
      #   neither mode is a compliance assessment.
      # @note The EUI and peak-demand comparisons require a connected, separately simulated benchmark SQL.
      def self.checklist_specs(checklist, target_standard: nil)
        name = checklist.to_s
        raise ArgumentError, "Unknown QAQC checklist: #{checklist.inspect}." unless CHECKLISTS.include?(name)

        name = CHECKLIST_ALIASES.fetch(name, name)
        unless target_standard.nil? || (target_standard.is_a?(String) && Standard::STANDARDS_LIST.key?(target_standard))
          raise ArgumentError, "Unknown QAQC target standard: #{target_standard.inspect}."
        end
        if name == 'reference_alignment' && !(/\A90\.1-\d{4}\z/ =~ target_standard)
          raise ArgumentError, 'The ASHRAE 90.1 alignment checklist requires a 90.1 vintage template.'
        end

        specs = default_check_specs(target_standard).map do |spec|
          method = spec[:method]
          post_simulation = check_phase(method, spec.fetch(:args, [])) == :post_simulation
          needs_sql = post_simulation && method != :check_energyplus_diagnostics
          prerequisites = [:model]
          prerequisites << :simulation_sql if needs_sql
          prerequisites << :model_sql if MODEL_SQL_CHECKS.include?(method)
          prerequisites << :utility_bills if method == :check_calibration
          prerequisites << :benchmark_sql if BENCHMARK_EUI_CHECKS.include?(method)
          purposes = [post_simulation ? :performance : :model_quality]
          purposes << :standards_alignment if ALIGNMENT_CHECKS.include?(method)
          purposes << :benchmark_comparison if BENCHMARK_EUI_CHECKS.include?(method)
          spec.merge(phase: post_simulation ? :post_simulation : :pre_simulation,
                     purposes: purposes, prerequisites: prerequisites, requires_sql: needs_sql)
        end

        if name == 'reference_alignment'
          lighting = specs.find { |spec| spec[:method] == :check_interior_lighting }
          lighting[:kwargs] = { standard_comparison: true }
          lighting[:purposes] = lighting[:purposes] + [:standards_alignment]
          lighting[:requires_standard] = true
          efficiency = specs.find { |spec| spec[:method] == :check_hvac_efficiency }
          efficiency[:kwargs] = { standard_comparison: true }
        end

        specs.select do |spec|
          case name
          when 'model_readiness'
            spec[:phase] == :pre_simulation
          when 'simulation_review'
            spec[:phase] == :post_simulation && spec[:method] != :check_calibration &&
              !spec[:purposes].include?(:benchmark_comparison)
          when 'qc_benchmark'
            spec[:phase] == :post_simulation && spec[:method] != :check_calibration
          when 'benchmark_comparison'
            spec[:purposes].include?(:benchmark_comparison)
          when 'reference_alignment'
            spec[:purposes].include?(:standards_alignment)
          when 'utility_bill_calibration'
            spec[:method] == :check_calibration
          end
        end
      end

      private

      def record_skipped_check(method_name, category, reason)
        flag = QAQCFlag.new(
          severity: :info,
          message: "Skipped #{method_name}: #{reason}.",
          check_method: method_name,
          suppress_fix: true
        )
        result = CheckResult.new(check_method: method_name, name: method_name, category: category,
                                 description: "#{method_name} (skipped)", flags: [flag], skip_reason: reason)
        @check_results << result
        result
      end
    end
  end
end
