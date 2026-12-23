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

      SUGGESTED_FIXES = {
        'check_run_configuration' => 'Review SimulationControl, ensuring intended run modes and YearDescription are correct.',
        'check_calendar_schedule_coverage' => 'Ensure calendar schedules cover the simulation period. Align leap-day handling and interval timestamp with the model and run period.',
        'check_schedule_validity' => 'Ensure schedules have a ScheduleTypeLimits assigned.',
        'check_site_location_matches_weather_file' => 'Choose a weather file closer to the site, if doing so will not compromise temporal matching. Use the model_set_building_location method in the weather module to set the new weather file.',
        'check_design_day_weather_file_alignment' => 'Locate the .ddy file associated with the weather file. If it is not available, calculate it from the weather file. Use the model_set_design_days method in the weather module to set new design days. All models need annual dry-bulb heating and cooling design-day conditions. If the building uses water-based heat rejection, a wet-bulb design day is also necessary. Monthly cooling design days are recommended where peak cooling is driven by solar gain rather than just temperature. High-wind design days are recommended for winter conditions, particularly at elevation.',
        'check_climate_zone_matches_weather_file' => 'Determine the ASHRAE climate zone from ASHRAE Standard 169 based on the building location. Use the model_set_climate_zone method in the weather module to set the model climate zone.',
        'check_weather_file_anomalies' => 'Review the weather file in a weather visualization tool, such as epwvis, and determine whether the noted anomalies are reasonable. If there are significant and numerous errors, use a new weather file. If hourly or daily corrections are appropriate, replace the anomalies with weather data from surrounding days or use another interpolation method.',
        'check_water_mains_temperature' => 'Use the model_set_site_water_mains_temperature method in the weather module to set the site water mains temperatures from the .stat file. If no .stat file is present, generate one from the weather file.',
        'check_ground_temperatures_set' => 'Use the model_set_ground_temperatures method in the weather module to set ground temperatures from the .stat file. If no .stat file is present, generate one from the weather file. Depending on the ground boundary conditions, different ground-temperature objects may be necessary.',
        'check_surface_matching' => 'Visualize the model in a geometry viewer that allows you to view surface boundary conditions for the problematic surfaces. Make geometry adjustments as necessary to align the surface geometry, and then rerun surface matching.',
        'check_geometry_boundary_conditions' => 'Visualize the model in a geometry viewer that allows you to view surface boundary conditions for the problematic surfaces. Make geometry adjustments as necessary to align the surface geometry, and then rerun surface matching.',
        'check_upper_floor_boundaries' => 'Review the floor boundary conditions for the problematic surfaces. They may need to be changed to Ground or Outdoors depending on site grading.',
        'check_surface_geometry' => 'Visualize the problematic surfaces in a geometry viewer. The energy simulation engine will have difficulty with small, irregular surfaces. See whether geometric simplifications or realignment can reduce the number of small, irregular surfaces.',
        'check_subsurface_geometry' => 'Visualize the problematic subsurfaces in a geometry viewer. Move or remove subsurfaces.',
        'check_space_assignments' => 'Model spaces should have a thermal zone, building story, and space type assigned. If a space is interstitial or unoccupied, use a dummy space type and thermal zone without conditioning.',
        'check_space_dimensions' => 'The energy simulation engine may struggle with small spaces. Combine small spaces with larger spaces. Super-tall spaces can be split into two or more spaces using air-wall objects and air mixing.',
        'check_air_loop_temperatures' => 'Align the air-loop and zone design-sizing temperatures with setpoint-manager and air-loop component temperature setpoints.',
        'check_air_loop_fan_power' => 'High fan power commonly results from high airflow demand, often caused by air-loop component heat-transfer calculations requiring more airflow. Review air-loop component and control design-sizing inputs to ensure they are aligned.',
        'check_hvac_capacity' => 'Resolve other likely causes first, including failing internal-load and envelope checks. If the error remains, review HVAC design-sizing and control inputs.',
        'check_hvac_efficiency' => 'Unusual HVAC efficiency findings may be a consequence of failing internal-load or envelope checks. Resolve those first. If the finding remains, review HVAC design-sizing and control assumptions.',
        'check_hvac_part_load_efficiency' => 'If the model is intended to follow a specific standard, run the model_apply_hvac_efficiency_standard Standard method.',
        'check_plant_loop_capacity' => 'Review design-day alignment with the weather file and the heating and cooling equipment oversizing factors.',
        'check_plant_loop_temperatures' => 'Ensure the design days are appropriate for the site. Review plant-loop setpoint managers and match them with plant-loop design-sizing temperature assumptions. Review equipment sizing inputs to ensure adequate capacity at peak load.',
        'check_pump_power' => 'Check pump design-sizing inputs, including design flow, pump efficiency, and motor efficiency. Pump findings are often related to larger plant-loop component control and sizing issues; review those first.',
        'check_simultaneous_heating_and_cooling' => 'Several factors can cause simultaneous heating and cooling. Review overlap or interaction between heating and cooling zone setpoint schedules on the same loop. Incorrect zone loads or high dehumidification loads can cause unintended terminal operation. It may also reflect an inefficient HVAC design, such as perimeter and core zones sharing a loop.',
        'check_hvac_equipment_part_load_ratios' => 'Review design-day alignment with the weather file and the heating and cooling equipment oversizing factors. Continued low part-load ratios may indicate oversized equipment.',
        'check_heating_cooling_peak_demand' => 'First verify that the benchmark model reasonably matches building size, type, location, operational schedules, and fuel mix. If large differences remain, review HVAC system simulation for potential model issues.',
        'check_envelope_conductance' => 'Review construction properties and their reference targets. Confirm differences are intentional, or adjust constructions if exact matching is required.',
        'check_exterior_shade_properties' => 'Review the shade construction reflectance and transmittance schedules. Provide explicit properties rather than relying on unsupported or default assumptions, and confirm that a fully transparent or always-active schedule is intentional.',
        'check_thermal_mass' => 'Modify or replace internal-mass objects in each affected space.',
        'check_thermal_bridging' => 'Modern standards commonly require thermal-bridge effects to be represented. Determine whether the model constructions already account for thermal bridging. If not, use the tbd gem to apply thermal bridging to model constructions.',
        'check_internal_loads' => 'Review people, lighting, plug, gas, and other equipment densities and areas for the affected space types. Resolve conflicting values and remove unintentional double assignments. Some internal loads are not regulated by a standard or may legitimately be lower than standard values; in that case, no action may be needed.',
        'check_internal_loads_schedules' => 'Review lighting, equipment, occupant, and ventilation schedules for the affected space type. Some mismatch with occupancy schedules may be intended. If unsure, use the methods in the schedules module to reassign schedules from the model occupancy schedule.',
        'check_annual_lighting_use' => 'Annual lighting use may be low because of limited schedules or ample daylighting. If neither applies, review schedule alignment with the occupancy schedule.',
        'check_eui' => 'Confirm that the modeled and benchmark buildings use comparable areas, weather, operational assumptions, fuel boundaries, and simulation periods. Review major loads and systems for unintended differences after benchmark comparability is confirmed.',
        'check_eui_by_end_use' => 'Review the affected end use for differences in equipment, loads, schedules, controls, and fuel or meter mapping. Large end-use EUI differences may indicate a model issue; review the systems and components contributing to that end use.',
        'check_benchmark_eui_comparison' => 'Verify that the benchmark SQL is from a valid simulation of a comparable prototype and that the model, benchmark, weather, area, and reporting periods are compatible. Review the benchmark assumptions and the applicable total or end-use discrepancy before changing the model.',
        'check_schedule_coordination' => 'Review the occupancy, lighting, equipment, and HVAC availability schedules for the affected spaces. Align their start and end times for comparable operation, or document and preserve intentional 24-hour, process, cleaning, or continuous-use exceptions.',
        'check_thermostat_setpoint_coordination' => 'Review paired heating and cooling setpoint schedules for simultaneous overlap or an insufficient deadband. Correct the schedule values or intentional zone temperatures, and verify that the change is consistent across days and seasons.',
        'check_thermostat_setbacks' => 'Review heating setbacks and cooling setups for occupied and unoccupied periods. Add representative setback/setup schedules where appropriate, or document intentional continuous operation and process-load exceptions.',
        'check_design_day_load_schedules' => 'Review summer and winter design-day profiles for people, lighting, equipment, and other internal loads. Assign explicit profiles if needed, and preserve only intentional process-load or special-occupancy exceptions.',
        'check_zone_sizing_factors' => 'Review global and zone-level heating and cooling sizing factors. Remove unintended overrides or adjust inherited values based on the intended design margin, diversity, and equipment configuration.',
        'check_equipment_curve_normalization' => "Verify the curve type, input units, valid input domains, and rated point. Use the manufacturer's rating conditions or supported defaults to confirm that normalized modifiers evaluate to 1.0 at the appropriate rated inputs.",
        'check_vav_terminal_airflow' => 'Review minimum and maximum airflow fractions for the affected VAV terminals. Confirm zone ventilation, heating, and diversity requirements, then correct invalid or unusually high minimum-flow settings.',
        'check_combustion_elevation' => "Set and verify the model elevation for combustion equipment. Confirm whether the equipment data or manufacturer's correction applies at the modeled altitude and adjust equipment ratings or elevation input consistently.",
        'check_infiltration_inputs' => 'Review infiltration flow inputs, coefficients, schedules, and weather correlations for the affected spaces. The likely cause of infiltration findings is incorrect conversion or normalization to natural-pressure conditions. Use methods in the infiltration module to reassign model infiltration if the input provenance is uncertain.',
        'check_demand_controlled_ventilation' => 'Review occupancy sensors, zone population, control logic, ventilation minimums, and applicable standards. If DCV is required or intended, enable and configure it consistently. Otherwise, verify that the affected control configuration is not applicable. Use HVAC control methods to reassign DCV as necessary.',
        'check_energy_recovery' => 'Review air-loop equipment, sensible and latent effectiveness, bypass or frost controls, and applicability assumptions. Use HVAC control methods to add or modify energy-recovery components as necessary.',
        'check_outdoor_air_rates' => 'Verify effective outdoor-air flow rates against required ventilation rates. Ensure ventilation requirements match intended zone occupancy. Use the ventilation module to reassign space and space-type ventilation rates as necessary.',
        'check_outdoor_air_loads' => 'Large variations may indicate inadequate air tempering. Review outdoor-air flow, temperature and humidity assumptions, recovery, economizer operation, and the heating or cooling setpoints used to calculate ventilation loads.',
        'check_service_hot_water' => 'Review water-use flow rates, schedules, building type, occupancy or unit assumptions, and the applicable target-consumption source. Correct missing schedules or inconsistent demand assumptions and document intentional process or atypical domestic-hot-water loads.',
        'check_plenum_loads' => 'Remove people and lighting from identified plenum spaces, or reclassify a space as occupied when it is intentionally accessible and conditioned.',
        'check_supply_air_and_thermostat_temperature_difference' => 'Align air-loop operating temperatures, zone thermostat setpoints, sizing temperatures, and setpoint-manager inputs. Remove unintended differences that are not required for humidity control, reheat, or another documented process.',
        'check_occupied_zones_conditioned' => 'Assign a thermostat and heating/cooling setpoints to occupied zones unless the zone is intentionally unconditioned or naturally ventilated.',
        'check_unmet_hours' => 'Many factors can cause unmet hours. Distinguish occupied from unoccupied unmet hours. Residual occupancy outside the intended HVAC operation may represent unmet hours. HVAC cycling within a few degrees of setpoint may also trigger unmet hours even if the deviation is small; increase the unmet-hours tolerance if appropriate. If large, severe deviations remain during occupied periods, review HVAC capacity, sizing inputs, and controls.',
        'extract_simulation_results' => 'Failure to extract results likely indicates a simulation failure. Verify that the energy simulation completed and that all paths are correct.'
      }.freeze

      attr_reader :severity, :message, :object_type, :object_name, :check_method,
                  :standard, :actual_value, :expected_value, :report_group

      # Returns contextual remediation, then check-specific guidance, then the flag's default.
      # @return [String, nil] suggested remediation
      def suggested_fix
        return nil if @suppress_suggested_fix

        @suggested_fix_override || SUGGESTED_FIXES.fetch(check_method, @suggested_fix)
      end

      # @param severity [Symbol, String] one of :error, :warning, :info (see SEVERITIES); required
      # @param message [String] human-readable description of the issue; required
      # @param object_type [String] the OpenStudio object class name affected, e.g. 'ThermalZone'
      # @param object_name [String] the name of the affected object
      # @param check_method [String] the name of the check method that raised this flag, e.g. 'check_hvac_efficiency'
      # @param standard [String] the standard template the check was run against, e.g. '90.1-2013'
      # @param actual_value [Numeric] the value found in the model
      # @param expected_value [Numeric] the value expected by the standard or typical practice
      # @param suggested_fix [String] actionable guidance for resolving the issue
      # @param suggested_fix_override [String, nil] contextual guidance that takes precedence over check-level guidance
      # @param suppress_suggested_fix [Boolean] suppress check-level and flag-specific guidance
      # @param report_group [String, nil] shared issue description for grouping similar HTML findings;
      #   use the same description only for findings representing the same condition
      # @raise [ArgumentError] if severity is nil or not one of SEVERITIES, or if message is nil/empty
      # @note severity and message use nil-defaulting keyword arguments rather than required keyword
      #   arguments (e.g. `severity:` without a default) to stay parseable under this gem's
      #   required_ruby_version; see openstudio-standards.gemspec.
      def initialize(severity: nil, message: nil, object_type: nil, object_name: nil, check_method: nil,
                     standard: nil, actual_value: nil, expected_value: nil, suggested_fix: nil, suggested_fix_override: nil,
                     suppress_suggested_fix: false, report_group: nil)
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
        @suggested_fix_override = suggested_fix_override
        @suppress_suggested_fix = suppress_suggested_fix
        @report_group = report_group
      end

      # Renders the flag as a plain string with a leading severity tag, e.g. "[ERROR] message text".
      # A suggested fix, if present, is appended as a separate sentence.
      #
      # @return [String] the rendered flag text
      def to_s
        text = "[#{@severity.to_s.upcase}] #{@message}"
        text += " Suggested fix: #{suggested_fix}" unless suggested_fix.nil? || suggested_fix.to_s.strip.empty?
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
          suggested_fix: suggested_fix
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
          check_method: check_method,
          suggested_fix_override: 'Review the exception and rerun with error_backtrace: true for diagnostics. Correct the underlying input or check implementation and rerun the check. The check did not establish whether the model passes.'
        )
      end
    end
  end
end
