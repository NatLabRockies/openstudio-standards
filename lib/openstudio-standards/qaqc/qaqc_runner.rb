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
    #   runner.run_checklist(:qa, target_standard: '90.1-2013')
    #   model.setSqlFile(sql)
    #   runner.sql = sql
    #   runner.run_checklist(:qc_basic, target_standard: '90.1-2013')
    #   runner.run_benchmark(building_type: 'SmallOffice', template: '90.1-2013')
    #   runner.run_checklist(:qc_benchmark, target_standard: '90.1-2013')
    # @note Benchmark simulation is explicitly requested with {#run_benchmark}; alternatively,
    #   a separately simulated benchmark SQL can be supplied. The caller must supply annual
    #   results for the correct model.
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
        'check_air_loop_temperatures',
        'check_plant_loop_temperatures',
        'check_simultaneous_heating_and_cooling',
        'check_hvac_equipment_part_load_ratios',
        'check_unmet_hours',
        'check_hvac_capacity',
        'check_calibration'
      ].freeze

      # Checklist phase is separate from SQL_REQUIRED_CHECKS: calibration additionally needs
      # utility bills, and the ICC internal-loads branch needs results only for that template.
      POST_SIMULATION_CHECKS = [
        :check_eui, :check_eui_by_end_use, :check_air_loop_temperatures, :check_plant_loop_temperatures,
        :check_simultaneous_heating_and_cooling, :check_hvac_equipment_part_load_ratios,
        :check_unmet_hours, :check_hvac_capacity, :check_calibration
      ].freeze
      PROTOTYPE_BENCHMARK_CHECKS = [:check_eui, :check_eui_by_end_use].freeze
      ALIGNMENT_CHECKS = [:check_envelope_conductance, :check_hvac_efficiency].freeze
      MODEL_SQL_CHECKS = [
        :check_air_loop_temperatures, :check_unmet_hours, :check_hvac_capacity,
        :check_hvac_equipment_part_load_ratios
      ].freeze
      CHECKLISTS = ['qa', 'qc', 'qc_basic', 'qc_benchmark', 'ashrae_90_1', 'calibration'].freeze

      attr_reader :model, :sql, :error_backtrace, :utility_name
      # @return [OpenStudio::SqlFile, nil] simulated benchmark results
      attr_accessor :benchmark_sql

      # @param model [OpenStudio::Model::Model] the model to check; required
      # @param sql [OpenStudio::SqlFile, nil] the completed annual simulation's sql file, if available
      # @param benchmark_sql [OpenStudio::SqlFile, nil] externally simulated benchmark results
      # @param error_backtrace [Boolean] whether checks should include Ruby backtraces (as :info
      #   severity flags) when they rescue an exception
      # @param utility_name [String, nil] optional utility name, used by a few checks (e.g.
      #   `check_supply_air_and_thermostat_temperature_difference`) to customize messages when a
      #   utility-specific tolerance applies
      # @raise [ArgumentError] if model is nil
      def initialize(model: nil, sql: nil, benchmark_sql: nil, error_backtrace: false, utility_name: nil)
        raise ArgumentError, 'QAQCRunner requires a model.' if model.nil?

        @model = model
        @sql = sql
        @benchmark_sql = benchmark_sql
        @error_backtrace = error_backtrace
        @utility_name = utility_name

        @flags = []           # QAQCFlag objects across all checks run so far, in call order
        @check_results = []   # [{ method:, category:, requires_sql:, skipped:, attribute:, flags: }]

        sync_context!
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
      # {OpenstudioStandards::QAQC}. Replacing it clears the weather-specific benchmark SQL.
      #
      # @param model [OpenStudio::Model::Model]
      # @return [void]
      def model=(model)
        @benchmark_sql = nil unless @model.equal?(model)
        @model = model
        sync_context!
      end

      # Explicitly builds and simulates a benchmark and stores its SQL for subsequent checks.
      #
      # @param building_type [String, nil] DOE prototype building type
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
        @benchmark_sql = nil
        result = OpenstudioStandards::QAQC.create_and_run_benchmark(
          @model, building_type: building_type, template: template, run_parent: run_parent,
                  hvac_system_type: hvac_system_type, hvac_delivery_type: hvac_delivery_type,
                  heating_fuel: heating_fuel, cooling_fuel: cooling_fuel, service_water_heating_fuel: service_water_heating_fuel
        )
        @benchmark_sql = result.fetch(:sql)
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
      # @param args [Array] positional arguments after `category`, e.g. `[target_standard]`
      # @param requires_sql [Boolean, Symbol] `:auto` (default) looks up {SQL_REQUIRED_CHECKS};
      #   `true`/`false` overrides the default for this call
      # @param kwargs [Hash] keyword arguments to pass to the check method, e.g. `{min_pass_pct: 0.15}`
      # @return [OpenStudio::Attribute] the check's 'check' attribute (name/category/description/flags),
      #   whether the check actually ran or was skipped for a missing prerequisite
      def run_check(method_name, category, *args, requires_sql: :auto, **kwargs)
        method_name = method_name.to_s
        needs_sql = requires_sql == :auto ? SQL_REQUIRED_CHECKS.include?(method_name) : requires_sql

        if needs_sql && !sql_available?
          return record_skipped_check(method_name, category,
                                      'requires a completed annual simulation (a connected sql file), which this QAQCRunner does not currently have.',
                                      needs_sql)
        end

        sync_context!
        QAQCFlag.start_recording!
        attribute =
          begin
            OpenstudioStandards::QAQC.public_send(method_name, category, *args, **kwargs)
          rescue StandardError => e
            # Defensive catch-all: every existing check method already rescues StandardError
            # internally, so this only fires for errors outside that (e.g. an ArgumentError from
            # a bad method_name/args combination) rather than duplicating each check's own
            # error-flag handling. QAQCFlag.from_exception itself calls QAQCFlag.new, so this flag
            # is captured by the recording registry just like any other, below.
            flag = QAQCFlag.from_exception(e, check_method: method_name)
            check_elems = OpenStudio::AttributeVector.new
            check_elems << OpenStudio::Attribute.new('name', method_name)
            check_elems << OpenStudio::Attribute.new('category', category)
            check_elems << OpenStudio::Attribute.new('description', "Error invoking #{method_name}.")
            check_elems << flag.to_attribute
            OpenStudio::Attribute.new('check', check_elems)
          end
        flags = QAQCFlag.recorded_flags.dup
        QAQCFlag.stop_recording!

        @flags.concat(flags)
        @check_results << { method: method_name, category: category, requires_sql: needs_sql, skipped: false,
                            attribute: attribute, flags: flags }
        attribute
      end

      # Runs a batch of checks, e.g. from {.default_check_specs}.
      #
      # @param specs [Array<Hash>] each a hash with keys `:method` (required), `:category`
      #   (required), `:args` (optional Array), `:kwargs` (optional Hash), and `:requires_sql`
      #   (optional, defaults to `:auto`). Specs from {.checklist_specs} also have prerequisites.
      # @return [Array<OpenStudio::Attribute>] the 'check' attribute for each spec, in order
      def run_checks(specs)
        if @sql.nil? && specs.any? { |spec| spec.key?(:prerequisites) } && !@model.sqlFile.empty?
          self.sql = @model.sqlFile.get
        end

        specs.map do |spec|
          prerequisites = spec.fetch(:prerequisites, [])
          method_name = spec.fetch(:method).to_s
          category = spec.fetch(:category)
          if prerequisites.include?(:benchmark_sql) && (@benchmark_sql.nil? || !@benchmark_sql.connectionOpen)
            reason = 'requires a connected benchmark sql file'
            reason += ' and a connected simulation sql file' unless sql_available?
            next record_skipped_check(method_name, category, "#{reason}.", true)
          end

          if prerequisites.include?(:utility_bills) && @model.getUtilityBills.empty?
            reason = 'requires utility bills in the model'
            reason += ' and a completed annual simulation (a connected sql file)' unless sql_available?
            next record_skipped_check(method_name, category, "#{reason}.", true)
          end

          if prerequisites.include?(:simulation_sql) && sql_available? && !@model.sqlFile.empty? &&
             @model.sqlFile.get.path.to_s != @sql.path.to_s
            next record_skipped_check(method_name, category, 'the model and runner are connected to different simulation sql files.', true)
          end

          if prerequisites.include?(:model_sql) && sql_available? &&
             (@model.sqlFile.empty? || !@model.sqlFile.get.connectionOpen)
            next record_skipped_check(method_name, category, 'requires the simulation sql file to be connected to the model with setSqlFile.', true)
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
      end

      # Runs one named checklist, accumulating results alongside other runner calls.
      #
      # @param checklist [String, Symbol] qa, qc (alias for qc_basic), qc_basic, qc_benchmark,
      #   ashrae_90_1, or calibration
      # @param target_standard [String, nil] standard template used by checks
      # @return [Array<OpenStudio::Attribute>] one result per selected check
      # @raise [ArgumentError] for an unknown checklist or invalid target standard
      # @note The ASHRAE 90.1 selection is a limited alignment screen, not a compliance determination.
      def run_checklist(checklist, target_standard: nil)
        run_checks(self.class.checklist_specs(checklist, target_standard: target_standard))
      end

      # @return [Array<QAQCFlag>] every flag raised across all checks run so far, in call order
      def all_flags
        @flags.dup
      end

      # @return [Array<Hash>] one entry per {#run_check}/{#run_checks} call so far, each with
      #   `:method`, `:category`, `:requires_sql`, `:skipped`, `:attribute`, and `:flags` keys
      def check_results
        @check_results.dup
      end

      # @return [Array<OpenStudio::Attribute>] the raw 'check' attribute from every check run so
      #   far, in call order; pass this directly to
      #   {OpenstudioStandards::QAQC.create_sections_from_check_attributes} for HTML reporting, the
      #   same way existing code passes a manually built `check_elems` vector
      def all_check_attributes
        @check_results.map { |result| result[:attribute] }
      end

      # @return [OpenStudio::AttributeVector] {#all_check_attributes} as an AttributeVector
      def check_attribute_vector
        vector = OpenStudio::AttributeVector.new
        all_check_attributes.each { |attribute| vector << attribute }
        vector
      end

      # Wraps {#check_attribute_vector} in the same `summary_report > report > checks` nesting
      # that measures typically build by hand (see `test/modules/qaqc/test_qaqc.rb`), ready to
      # `.saveToXml`.
      #
      # @return [OpenStudio::Attribute] attribute named 'summary_report'
      def to_report_attribute
        report_elems = OpenStudio::AttributeVector.new
        report_elems << OpenStudio::Attribute.new('checks', check_attribute_vector)
        top_level_elems = OpenStudio::AttributeVector.new
        top_level_elems << OpenStudio::Attribute.new('report', report_elems)
        OpenStudio::Attribute.new('summary_report', top_level_elems)
      end

      # @param severity [Symbol, String] one of QAQCFlag::SEVERITIES
      # @return [Array<QAQCFlag>] flags matching the given severity
      def flags_by_severity(severity)
        severity = severity.to_s.downcase.to_sym
        @flags.select { |flag| flag.severity == severity }
      end

      # @param object_type [String] e.g. 'ThermalZone'
      # @param object_name [String] e.g. 'Zone 1'
      # @return [Array<QAQCFlag>] flags matching both the given object_type and object_name
      def flags_by_object(object_type, object_name)
        @flags.select { |flag| flag.object_type == object_type && flag.object_name == object_name }
      end

      # @param category [String] the category passed to {#run_check}/{#run_checks}, e.g. 'HVAC'
      # @return [Array<QAQCFlag>] flags raised by checks run under the given category
      def flags_by_category(category)
        methods_in_category = @check_results.select { |result| result[:category] == category }.map { |result| result[:method] }
        @flags.select { |flag| methods_in_category.include?(flag.check_method) }
      end

      # @param method_name [String, Symbol] e.g. `:check_hvac_efficiency`
      # @return [Array<QAQCFlag>] flags raised by the given check method
      def flags_by_check_method(method_name)
        method_name = method_name.to_s
        @flags.select { |flag| flag.check_method == method_name }
      end

      # Delegates to {OpenstudioStandards::QAQC.create_json_from_flags} using {#all_flags}.
      #
      # @param json_path [String, nil] file path to write to; if nil, only the JSON string is returned
      # @param include_metadata [Boolean] whether to include a metadata header (timestamp, counts)
      # @return [String] the JSON text
      def export_json(json_path: nil, include_metadata: true)
        OpenstudioStandards::QAQC.create_json_from_flags(all_flags, json_path: json_path, include_metadata: include_metadata)
      end

      # Delegates to {OpenstudioStandards::QAQC.create_csv_from_flags} using {#all_flags}.
      #
      # @param csv_path [String, nil] file path to write to; if nil, only the CSV string is returned
      # @param fields [Array<Symbol>] which QAQCFlag#to_h fields to include as columns, and in what order
      # @return [String] the CSV text
      def export_csv(csv_path: nil, fields: OpenstudioStandards::QAQC::DEFAULT_CSV_FIELDS)
        OpenstudioStandards::QAQC.create_csv_from_flags(all_flags, csv_path: csv_path, fields: fields)
      end

      # Builds the standard list of {#run_checks} specs for all of the check methods.
      #
      # @param target_standard [String] standard template, e.g. '90.1-2013'
      # @return [Array<Hash>] specs suitable for {#run_checks}
      def self.default_check_specs(target_standard)
        specs = []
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
        specs << { method: :check_envelope_conductance, category: 'Envelope', args: [target_standard] }
        specs << { method: :check_internal_loads, category: 'Internal Loads', args: [target_standard] }
        specs << { method: :check_internal_loads_schedules, category: 'Internal Loads', args: [target_standard] }
        specs << { method: :check_schedule_coordination, category: 'Schedules', args: [target_standard] }
        specs << { method: :check_calibration, category: 'Calibration', args: [target_standard] }
        specs << { method: :check_plenum_loads, category: 'Zone Conditions', args: [target_standard] }
        specs << { method: :check_supply_air_and_thermostat_temperature_difference, category: 'Zone Conditions', args: [target_standard] }
        specs << { method: :check_occupied_zones_conditioned, category: 'Zone Conditions', args: [target_standard] }
        specs << { method: :check_unmet_hours, category: 'Zone Conditions', args: [target_standard] }
        specs << { method: :check_service_hot_water, category: 'Service Water Heating', args: [target_standard] }
        specs << { method: :check_air_loop_temperatures, category: 'HVAC', args: [] }
        specs << { method: :check_air_loop_fan_power, category: 'HVAC', args: [target_standard] }
        specs << { method: :check_hvac_system_type, category: 'HVAC', args: [target_standard] }
        specs << { method: :check_hvac_capacity, category: 'HVAC', args: [target_standard] }
        specs << { method: :check_hvac_efficiency, category: 'HVAC', args: [target_standard] }
        specs << { method: :check_hvac_part_load_efficiency, category: 'HVAC', args: [target_standard] }
        specs << { method: :check_plant_loop_capacity, category: 'HVAC', args: [target_standard] }
        specs << { method: :check_plant_loop_temperatures, category: 'HVAC', args: [] }
        specs << { method: :check_pump_power, category: 'HVAC', args: [target_standard] }
        specs << { method: :check_simultaneous_heating_and_cooling, category: 'HVAC', args: [] }
        specs << { method: :check_hvac_equipment_part_load_ratios, category: 'HVAC', args: [] }
        specs << { method: :check_eui, category: 'Energy Use Intensity', args: [target_standard] }
        specs << { method: :check_eui_by_end_use, category: 'Energy Use Intensity', args: [target_standard] }
        specs
      end

      # Selects checks by execution phase and purpose. QC basic excludes calibration and
      # benchmark comparisons. QC benchmark includes the existing prototype-target EUI
      # checks and the simulated-benchmark comparison.
      #
      # @param checklist [String, Symbol] one of {CHECKLISTS}
      # @param target_standard [String, nil] standard template used by checks
      # @return [Array<Hash>] {#run_checks} specs with phase, purposes, and prerequisites
      # @raise [ArgumentError] for an unknown checklist or invalid target standard
      # @note ASHRAE 90.1 alignment includes only envelope conductance and HVAC efficiency
      #   reasonableness checks with their existing tolerances. It is not a compliance assessment.
      # @note The EUI checks use precomputed prototype targets and do not require benchmark SQL.
      #   The checks themselves report problems finding those targets.
      def self.checklist_specs(checklist, target_standard: nil)
        name = checklist.to_s
        raise ArgumentError, "Unknown QAQC checklist: #{checklist.inspect}." unless CHECKLISTS.include?(name)
        unless target_standard.is_a?(String) && Standard::STANDARDS_LIST.key?(target_standard)
          raise ArgumentError, "Unknown QAQC target standard: #{target_standard.inspect}."
        end
        if name == 'ashrae_90_1' && !(/\A90\.1-\d{4}\z/ =~ target_standard)
          raise ArgumentError, 'The ASHRAE 90.1 alignment checklist requires a 90.1 vintage template.'
        end

        specs = default_check_specs(target_standard).map do |spec|
          method = spec[:method]
          post_simulation = POST_SIMULATION_CHECKS.include?(method) ||
                            (method == :check_internal_loads && target_standard == 'ICC IECC 2015')
          prerequisites = [:model]
          prerequisites << :simulation_sql if post_simulation
          prerequisites << :model_sql if MODEL_SQL_CHECKS.include?(method)
          prerequisites << :utility_bills if method == :check_calibration
          prerequisites << :prototype_targets if PROTOTYPE_BENCHMARK_CHECKS.include?(method)
          purposes = [post_simulation ? :performance : :model_quality]
          purposes << :standards_alignment if ALIGNMENT_CHECKS.include?(method)
          purposes << :benchmark_comparison if PROTOTYPE_BENCHMARK_CHECKS.include?(method)
          spec.merge(phase: post_simulation ? :post_simulation : :pre_simulation,
                     purposes: purposes, prerequisites: prerequisites, requires_sql: post_simulation)
        end

        selected = specs.select do |spec|
          case name
          when 'qa'
            spec[:phase] == :pre_simulation
          when 'qc', 'qc_basic'
            spec[:phase] == :post_simulation && spec[:method] != :check_calibration &&
              !spec[:purposes].include?(:benchmark_comparison)
          when 'qc_benchmark'
            spec[:phase] == :post_simulation && spec[:method] != :check_calibration
          when 'ashrae_90_1'
            spec[:purposes].include?(:standards_alignment)
          when 'calibration'
            spec[:method] == :check_calibration
          end
        end
        if name == 'qc_benchmark'
          selected << { method: :check_benchmark_eui_comparison, category: 'Energy Use Intensity',
                        phase: :post_simulation, purposes: [:benchmark_comparison],
                        prerequisites: [:model, :simulation_sql, :benchmark_sql], requires_sql: true }
        end
        selected
      end

      private

      def record_skipped_check(method_name, category, reason, requires_sql)
        flag = QAQCFlag.new(
          severity: :info,
          message: "Skipped #{method_name}: #{reason}",
          check_method: method_name
        )
        check_elems = OpenStudio::AttributeVector.new
        check_elems << OpenStudio::Attribute.new('name', method_name)
        check_elems << OpenStudio::Attribute.new('category', category)
        description = if reason.start_with?('requires a completed annual simulation')
                        "#{method_name} (skipped - requires sql)"
                      else
                        "#{method_name} (skipped)"
                      end
        check_elems << OpenStudio::Attribute.new('description', description)
        check_elems << flag.to_attribute
        attribute = OpenStudio::Attribute.new('check', check_elems)
        @flags << flag
        @check_results << { method: method_name, category: category, requires_sql: requires_sql, skipped: true,
                            attribute: attribute, flags: [flag] }
        attribute
      end
    end
  end
end
