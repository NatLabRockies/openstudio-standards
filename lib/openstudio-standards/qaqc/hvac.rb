# Module to apply QAQC checks to a model
module OpenstudioStandards
  module QAQC
    # @!group HVAC

    # Check the air loop and zone operational vs. sizing temperatures and make sure everything is coordinated.
    # This identifies problems caused by sizing to one set of conditions and operating at a different set.
    #
    # @note Severity is derived per-flag from this check's existing Minor Error/Warning/Major Error
    #   classification (minor sizing mismatches vs. major out-of-bounds operating temperatures),
    #   rather than a single default severity.
    # @note This is a general modeling consistency check, not a direct code compliance check:
    #   it compares sizing inputs against operating setpoints/schedules within the model itself,
    #   so no ASHRAE 90.1 (or other standard) section or table applies.
    # @note Missing supply-node temperature or flow timeseries cannot establish an operating
    #   temperature issue, so those findings do not suggest changes to the air loop.
    # @param category [String] category to bin this check into
    # @param max_sizing_temp_delta [Double] threshold for throwing an error for design sizing temperatures
    # @param max_operating_temp_delta [Double] threshold for throwing an error on operating temperatures
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_air_loop_temperatures(category, max_sizing_temp_delta: 2.0, max_operating_temp_delta: 5.0, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Air System Temperatures'
      result.category = category
      result.description = 'Check that air-system sizing and operating temperatures are coordinated.'

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      check_method = 'check_air_loop_temperatures'

      begin
        # get the weather file run period (as opposed to design day run period)
        ann_env_pd = nil
        @sql ||= @model.sqlFile.get
        @sql.availableEnvPeriods.each do |env_pd|
          env_type = @sql.environmentType(env_pd)
          if env_type.is_initialized && (env_type.get == OpenStudio::EnvironmentType.new('WeatherRunPeriod'))
            ann_env_pd = env_pd
            break
          end
        end

        # only try to get the annual timeseries if an annual simulation was run
        if ann_env_pd.nil?
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :warning,
            message: 'Cannot find the annual simulation run period; cannot check air loop temperatures.',
            object_type: 'Model',
            object_name: @model.getBuilding.name.to_s,
            check_method: check_method,
            fix: 'Connect SQL containing the intended weather-run results before checking operating temperatures. Preserve intentional short or design-day-only simulations and review unsupported periods separately.'
          )
          return result
        end

        @model.getAirLoopHVACs.sort.each do |air_loop|
          supply_outlet_node_name = air_loop.supplyOutletNode.name.to_s
          design_cooling_sat = air_loop.sizingSystem.centralCoolingDesignSupplyAirTemperature
          design_cooling_sat = OpenStudio.convert(design_cooling_sat, 'C', 'F').get
          design_heating_sat = air_loop.sizingSystem.centralHeatingDesignSupplyAirTemperature
          design_heating_sat = OpenStudio.convert(design_heating_sat, 'C', 'F').get

          # check if the system is a unitary system
          is_unitary_system = OpenstudioStandards::HVAC.air_loop_hvac_unitary_system?(air_loop)
          is_direct_evap = OpenstudioStandards::HVAC.air_loop_hvac_direct_evap?(air_loop)

          if is_unitary_system && !is_direct_evap
            unitary_system_name = nil
            unitary_system_type = '<unspecified>'
            unitary_min_temp_f = nil
            unitary_max_temp_f = nil
            air_loop.supplyComponents.each do |component|
              obj_type = component.iddObjectType.valueName.to_s
              case obj_type
              when 'OS_AirLoopHVAC_UnitarySystem', 'OS_AirLoopHVAC_UnitaryHeatPump_AirToAir', 'OS_AirLoopHVAC_UnitaryHeatPump_AirToAir_MultiSpeed', 'OS_AirLoopHVAC_UnitaryHeatCool_VAVChangeoverBypass'
                unitary_system_name = component.name.to_s
                unitary_system_type = obj_type
                unitary_system_temps = OpenstudioStandards::HVAC.unitary_system_min_max_temperature_value(component)
                unitary_min_temp_f = unitary_system_temps['min_temp']
                unitary_max_temp_f = unitary_system_temps['max_temp']
              end
            end
            # set expected minimums for operating temperatures
            expected_min = unitary_min_temp_f.nil? ? design_cooling_sat : [design_cooling_sat, unitary_min_temp_f].min
            expected_max = unitary_max_temp_f.nil? ? design_heating_sat : [design_heating_sat, unitary_max_temp_f].max
          else
            # get setpoint manager
            spm_name = nil
            spm_type = '<unspecified>'
            spm_min_temp_f = nil
            spm_max_temp_f = nil
            @model.getSetpointManagers.each do |spm|
              if spm.setpointNode.is_initialized
                spm_node = spm.setpointNode.get
                if spm_node.name.to_s == supply_outlet_node_name
                  spm_name = spm.name
                  spm_type = spm.iddObjectType.valueName.to_s
                  spm_temps_f = OpenstudioStandards::HVAC.setpoint_manager_min_max_temperature(spm)
                  spm_min_temp_f = spm_temps_f['min_temp']
                  spm_max_temp_f = spm_temps_f['max_temp']
                  break
                end
              end
            end

            # check setpoint manager temperatures against design temperatures
            if spm_min_temp_f && ((spm_min_temp_f - design_cooling_sat).abs > max_sizing_temp_delta)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Air loop '#{air_loop.name}' sizing uses a #{design_cooling_sat.round(1)}F design cooling supply air temperature, but the setpoint manager operates down to #{spm_min_temp_f.round(1)}F.",
                object_type: 'AirLoopHVAC',
                object_name: air_loop.name.to_s,
                check_method: check_method,
                actual_value: spm_min_temp_f,
                expected_value: design_cooling_sat,
                fix: 'Align the air-loop design-sizing temperatures with the setpoint manager.'
              )
            end
            if spm_max_temp_f && ((spm_max_temp_f - design_heating_sat).abs > max_sizing_temp_delta)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Air loop '#{air_loop.name}' sizing uses a #{design_heating_sat.round(1)}F design heating supply air temperature, but the setpoint manager operates up to #{spm_max_temp_f.round(1)}F.",
                object_type: 'AirLoopHVAC',
                object_name: air_loop.name.to_s,
                check_method: check_method,
                actual_value: spm_max_temp_f,
                expected_value: design_heating_sat,
                fix: 'Align the air-loop design-sizing temperatures with the setpoint manager.'
              )
            end

            # set expected minimums for operating temperatures
            expected_min = spm_min_temp_f.nil? ? design_cooling_sat : [design_cooling_sat, spm_min_temp_f].min
            expected_max = spm_max_temp_f.nil? ? design_heating_sat : [design_heating_sat, spm_max_temp_f].max

            # check zone sizing temperature against air loop design temperatures
            air_loop.thermalZones.each do |zone|
              # if this zone has a reheat terminal, get the reheat temp for comparison
              reheat_op_f = nil
              reheat_zone = false
              zone.equipment.each do |equipment|
                obj_type = equipment.iddObjectType.valueName.to_s
                case obj_type
                when 'OS_AirTerminal_SingleDuct_ConstantVolume_Reheat'
                  term = equipment.to_AirTerminalSingleDuctConstantVolumeReheat.get
                  reheat_op_f = OpenStudio.convert(term.maximumReheatAirTemperature, 'C', 'F').get
                  reheat_zone = true
                when 'OS_AirTerminal_SingleDuct_VAV_HeatAndCool_Reheat'
                  term = equipment.to_AirTerminalSingleDuctVAVHeatAndCoolReheat.get
                  reheat_op_f = OpenStudio.convert(term.maximumReheatAirTemperature, 'C', 'F').get
                  reheat_zone = true
                when 'OS_AirTerminal_SingleDuct_VAV_Reheat'
                  term = equipment.to_AirTerminalSingleDuctVAVReheat.get
                  reheat_op_f = OpenStudio.convert(term.maximumReheatAirTemperature, 'C', 'F').get
                  reheat_zone = true
                when 'OS_AirTerminal_SingleDuct_ParallelPIU_Reheat', 'OS_AirTerminal_SingleDuct_SeriesPIU_Reheat'
                  # reheat_op_f = # Not an OpenStudio input
                  reheat_zone = true
                end
              end

              # get the zone heating and cooling SAT for sizing
              sizing_zone = zone.sizingZone
              zone_siz_htg_f = OpenStudio.convert(sizing_zone.zoneHeatingDesignSupplyAirTemperature, 'C', 'F').get
              zone_siz_clg_f = OpenStudio.convert(sizing_zone.zoneCoolingDesignSupplyAirTemperature, 'C', 'F').get

              # check cooling temperatures
              if (design_cooling_sat - zone_siz_clg_f).abs > max_sizing_temp_delta
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :warning,
                  message: "Air loop '#{air_loop.name}' sizing uses a #{design_cooling_sat.round(1)}F design cooling supply air temperature but the sizing for zone #{zone.name} uses a cooling supply air temperature of #{zone_siz_clg_f.round(1)}F.",
                  object_type: 'ThermalZone',
                  object_name: zone.name.to_s,
                  check_method: check_method,
                  actual_value: zone_siz_clg_f,
                  expected_value: design_cooling_sat,
                  fix: 'Align the air-loop and zone design-sizing temperatures.'
                )
              end

              # check heating temperatures
              if reheat_zone && reheat_op_f
                if (reheat_op_f - zone_siz_htg_f).abs > max_sizing_temp_delta
                  result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                    severity: :warning,
                    message: "For zone '#{zone.name}', the reheat air temperature is set to #{reheat_op_f.round(1)}F, but the sizing for the zone is done with a heating supply air temperature of #{zone_siz_htg_f.round(1)}F.",
                    object_type: 'ThermalZone',
                    object_name: zone.name.to_s,
                    check_method: check_method,
                    actual_value: reheat_op_f,
                    expected_value: zone_siz_htg_f,
                    fix: 'Align the zone design-sizing temperatures with air-loop component temperature setpoints.'
                  )
                end
              elsif reheat_zone && !reheat_op_f
                # reheat zone but no reheat temperature available from terminal object
              elsif (design_heating_sat - zone_siz_htg_f).abs > max_sizing_temp_delta
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :warning,
                  message: "Air loop '#{air_loop.name}' sizing uses a #{design_heating_sat.round(1)}F design heating supply air temperature but the sizing for zone #{zone.name} uses a heating supply air temperature of #{zone_siz_htg_f.round(1)}F.",
                  object_type: 'ThermalZone',
                  object_name: zone.name.to_s,
                  check_method: check_method,
                  actual_value: zone_siz_htg_f,
                  expected_value: design_heating_sat,
                  fix: 'Align the air-loop and zone design-sizing temperatures.'
                )
              end
            end
          end

          # get supply air temperatures for supply outlet node
          supply_temp_timeseries = @sql.timeSeries(ann_env_pd, 'Timestep', 'System Node Temperature', supply_outlet_node_name)
          if supply_temp_timeseries.empty?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "No supply-node temperature time series was found for '#{air_loop.name}'.",
              object_type: 'AirLoopHVAC',
              object_name: air_loop.name.to_s,
              check_method: check_method,
              fix: 'Call prepare_simulation_outputs before simulation, rerun the model, and connect SQL containing the air-loop supply-node temperature time series.'
            )
            next
          else
            # convert to ruby array
            supply_temp_vector = supply_temp_timeseries.get.values
            temperatures = (0...supply_temp_vector.size).map { |i| supply_temp_vector[i] }
          end

          # get supply air flow rates for supply outlet node
          supply_flow_timeseries = @sql.timeSeries(ann_env_pd, 'Timestep', 'System Node Standard Density Volume Flow Rate', supply_outlet_node_name)
          if supply_flow_timeseries.empty?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "No supply-node flow-rate time series was found for '#{air_loop.name}'.",
              object_type: 'AirLoopHVAC',
              object_name: air_loop.name.to_s,
              check_method: check_method,
              fix: 'Call prepare_simulation_outputs before simulation, rerun the model, and connect SQL containing the air-loop supply-node flow-rate time series.'
            )
            next
          else
            # convert to ruby array
            supply_flow_vector = supply_flow_timeseries.get.values
            flowrates = (0...supply_flow_vector.size).map { |i| supply_flow_vector[i] }
          end
          # check reasonableness of supply air temperatures when supply air flow rate is operating
          flow_tolerance = OpenStudio.convert(10.0, 'cfm', 'm^3/s').get
          operating_temperatures = temperatures.select.with_index { |_t, k| flowrates[k] > flow_tolerance }
          operating_temperatures = operating_temperatures.map { |t| ((t * 1.8) + 32.0) }

          next if operating_temperatures.empty?

          runtime_fraction = operating_temperatures.size.to_f / temperatures.size
          temps_out_of_bounds = operating_temperatures.select { |t| (t < 40.0) || (t > 110.0) || ((t + max_operating_temp_delta) < expected_min) || ((t - max_operating_temp_delta) > expected_max) }

          next if temps_out_of_bounds.empty?

          min_op_temp_f = temps_out_of_bounds.min
          max_op_temp_f = temps_out_of_bounds.max
          # avg_F = temps_out_of_bounds.inject(:+).to_f / temps_out_of_bounds.size
          err = []
          err << "Expected supply air temperatures out of bounds for air loop '#{air_loop.name}'"
          err << "with #{design_cooling_sat.round(1)}F design cooling SAT"
          err << "and #{design_heating_sat.round(1)}F design heating SAT."
          unless is_unitary_system && !is_direct_evap
            err << "Air loop setpoint manager '#{spm_name}' of type '#{spm_type}' with a"
            err << "#{spm_min_temp_f.round(1)}F minimum setpoint temperature and"
            err << "#{spm_max_temp_f.round(1)}F maximum setpoint temperature."
          end
          if is_unitary_system && !is_direct_evap
            err << "Unitary system '#{unitary_system_name}' of type '#{unitary_system_type}' with"
            temp_str = unitary_min_temp_f.nil? ? 'no' : "#{unitary_min_temp_f.round(1)}F"
            err << "#{temp_str} minimum setpoint temperature and"
            temp_str = unitary_max_temp_f.nil? ? 'no' : "#{unitary_max_temp_f.round(1)}F"
            err << "#{temp_str} maximum setpoint temperature."
          end
          err << "Out of #{operating_temperatures.size}/#{temperatures.size} (#{(runtime_fraction * 100.0).round(1)}%) operating supply air temperatures"
          err << "#{temps_out_of_bounds.size}/#{operating_temperatures.size} (#{((temps_out_of_bounds.size.to_f / operating_temperatures.size) * 100.0).round(1)}%)"
          err << "are out of bounds with #{min_op_temp_f.round(1)}F min and #{max_op_temp_f.round(1)}F max."
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :error,
            message: err.join(' ').gsub("\n", ''),
            object_type: 'AirLoopHVAC',
            object_name: air_loop.name.to_s,
            check_method: check_method
          )
        end
      rescue StandardError => e
        # brief description of ruby error
        result.fail!(e)

        # backtrace of ruby error for diagnostic use
        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end

    # Check the fan power (W/cfm) for each air loop fan in the model to identify unrealistically sized fans.
    #
    # @note This check raises :warning severity flags, since fan power outside the expected
    #   range is a reasonableness signal to review rather than a direct standards violation.
    # @note This check compares against typical design W/cfm values (0.5 for single-zone, 1.1 for
    #   multi-zone systems), not ASHRAE 90.1's Fan Power Limitation (Section 6.5.3.1, Tables
    #   6.5.3.1-1 and 6.5.3.1-2), which requires a full brake horsepower and pressure-drop-adjustment
    #   calculation that this reasonableness check does not perform.
    # @param category [String] category to bin this check into
    # @param target_standard [String] standard template, e.g. '90.1-2013'
    # @param max_pct_delta [Double] threshold for throwing an error for percent difference
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_air_loop_fan_power(category, target_standard, max_pct_delta: 0.3, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Fan Power'
      result.category = category
      result.description = 'Check that fan power is reasonable for its airflow.'

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      std = Standard.build(target_standard)
      check_method = 'check_air_loop_fan_power'

      begin
        # Check each air loop
        @model.getAirLoopHVACs.sort.each do |air_loop|
          # Set the expected W/cfm
          if air_loop.thermalZones.size.to_i == 1
            # expect single zone systems to be lower
            expected_w_per_cfm = 0.5
          else
            expected_w_per_cfm = 1.1
          end

          # Check the W/cfm for each fan on each air loop
          air_loop.supplyComponents.each do |component|
            # Get the W/cfm for the fan
            obj_type = component.iddObjectType.valueName.to_s
            case obj_type
            when 'OS_Fan_ConstantVolume'
              actual_w_per_cfm = OpenstudioStandards::HVAC.fan_rated_w_per_cfm(component.to_FanConstantVolume.get)
            when 'OS_Fan_OnOff'
              actual_w_per_cfm = OpenstudioStandards::HVAC.fan_rated_w_per_cfm(component.to_FanOnOff.get)
            when 'OS_Fan_VariableVolume'
              actual_w_per_cfm = OpenstudioStandards::HVAC.fan_rated_w_per_cfm(component.to_FanVariableVolume.get)
            else
              next # Skip non-fan objects
            end

            unless actual_w_per_cfm
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :info,
                message: "Fan power per flow for #{component.name} could not be determined; comparison was not assessed.",
                object_type: obj_type, object_name: component.name.to_s,
                check_method: check_method, standard: target_standard,
                fix: 'Verify the fan\'s design airflow, pressure rise, and efficiency, and obtain valid rated or autosized values before comparing power per flow.'
              )
              next
            end

            # Compare W/cfm to expected/typical values
            if ((expected_w_per_cfm - actual_w_per_cfm) / actual_w_per_cfm).abs > max_pct_delta
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "For #{component.name} on #{air_loop.name}, the actual fan power of #{actual_w_per_cfm.round(1)} W/cfm is more than #{(max_pct_delta * 100.0).round(2)}% different from the typical #{expected_w_per_cfm} W/cfm.",
                object_type: obj_type,
                object_name: component.name.to_s,
                check_method: check_method,
                standard: target_standard,
                actual_value: actual_w_per_cfm,
                expected_value: expected_w_per_cfm
              )
            end
          end
        end
      rescue StandardError => e
        # brief description of ruby error
        result.fail!(e)

        # backtrace of ruby error for diagnostic use
        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end

    # checks the HVAC system type against 90.1 baseline system type
    #
    # @note This check raises :error severity flags, since the inferred HVAC system type
    #   must match ASHRAE 90.1 Tables G3.1.1 A-B baseline requirements.
    # @standards_reference ASHRAE 90.1-2013, Appendix G, Tables G3.1.1-A and G3.1.1-B: Baseline HVAC
    #   System Type
    # @param category [String] category to bin this check into
    # @param target_standard [String] standard template, e.g. '90.1-2013'; compared against
    #   ASHRAE 90.1 Tables G3.1.1 A-B baseline system type requirements
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_hvac_system_type(category, target_standard, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Mechanical System Type'
      result.category = category

      # add ASHRAE to display of target standard if includes with 90.1
      if target_standard.include?('90.1 2013')
        result.description = 'Check against ASHRAE 90.1 2013 Tables G3.1.1 A-B. Infer the baseline system type from the equipment serving each zone and its heating and cooling fuels. This is a high-level screen; required controls and other detailed requirements are not assessed.'
      else
        result.description = 'Check against ASHRAE 90.1. Infer the baseline system type from the equipment serving each zone and its heating and cooling fuels. This is a high-level screen; required controls and other detailed requirements are not assessed.'
      end

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      std = Standard.build(target_standard)
      check_method = 'check_hvac_system_type'

      begin
        # Get the actual system type for all zones in the model
        act_zone_to_sys_type = {}
        @model.getThermalZones.each do |zone|
          act_zone_to_sys_type[zone] = std.thermal_zone_infer_system_type(zone)
        end

        # Get the baseline system type for all zones in the model
        climate_zone = std.model_get_building_properties(@model)['climate_zone']
        req_zone_to_sys_type = std.model_get_baseline_system_type_by_zone(@model, climate_zone)

        # Compare the actual to the correct
        @model.getThermalZones.each do |zone|
          is_plenum = false
          zone.spaces.each do |space|
            if OpenstudioStandards::Space.space_plenum?(space)
              is_plenum = true
            end
          end
          next if is_plenum

          req_sys_type = req_zone_to_sys_type[zone]
          act_sys_type = act_zone_to_sys_type[zone]

          unless act_sys_type == req_sys_type
            if req_sys_type == '' then req_sys_type = 'Unknown' end
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :error,
              message: "#{zone.name} baseline system type is incorrect. Supposed to be #{req_sys_type}, but was #{act_sys_type} instead.",
              report_group: "Baseline system type is incorrect. Supposed to be #{req_sys_type}, but was #{act_sys_type} instead.",
              object_type: 'ThermalZone',
              object_name: zone.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: act_sys_type,
              expected_value: req_sys_type,
              fix: 'Verify the zone classification, heating and cooling fuels, and applicable Appendix G baseline-system rules. Correct the baseline system assignment or document an applicable exception.'
            )
          end
        end
      rescue StandardError => e
        # brief description of ruby error
        result.fail!(e)

        # backtrace of ruby error for diagnostic use
        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end

    # Check mechanical equipment capacity against typical sizing
    #
    # @note Severity is derived per-flag from this check's sizing_benchmarks thresholds
    #   (min_error/min_warning/max_warning/max_error tiers) rather than a single default severity.
    # @note This check compares equipment capacity against internal rule-of-thumb sizing
    #   benchmarks (chiller max flow rate, air loop max flow rate/cooling capacity, zone heating
    #   capacity), not a published ASHRAE 90.1 (or other standard) table, so no standards
    #   reference applies.
    # @param category [String] category to bin this check into
    # @param target_standard [String] standard template, e.g. '90.1-2013'
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_hvac_capacity(category, target_standard, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Mechanical System Capacity'
      result.category = category
      result.description = 'Check HVAC capacity against ASHRAE rules of thumb for maximum chiller flow rate, maximum air-loop flow rate, air-loop cooling capacity, and zone heating capacity. The zone heating check skips thermal zones without exterior exposure and unconditioned thermal zones.'

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      std = Standard.build(target_standard)
      check_method = 'check_hvac_capacity'

      # Sizing benchmarks.  Each option has a target value, min and max fractional tolerance, and units.
      # In the future climate zone specific targets may be in standards
      sizing_benchmarks = {}
      sizing_benchmarks['chiller_max_flow_rate'] = { 'min_error' => 1.5, 'min_warning' => 2.0, 'max_warning' => 3.0, 'max_error' => 3.5, 'units' => 'gal/ton*min' }
      sizing_benchmarks['air_loop_max_flow_rate'] = { 'min_error' => 0.2, 'min_warning' => 0.5, 'max_warning' => 2.0, 'max_error' => 4.0, 'units' => 'cfm/ft^2' }
      sizing_benchmarks['air_loop_cooling_capacity'] = { 'min_error' => 200.0, 'min_warning' => 300.0, 'max_warning' => 1200.0, 'max_error' => 2000.0, 'units' => 'ft^2/ton' }
      sizing_benchmarks['zone_heating_capacity'] = { 'min_error' => 4.0, 'min_warning' => 8.0, 'max_warning' => 30.0, 'max_error' => 60.0, 'units' => 'Btu/ft^2*h' }

      begin
        # check max flow rate of chillers in model
        @model.getPlantLoops.sort.each do |plant_loop|
          # next if no chiller on plant loop
          chillers = []
          plant_loop.supplyComponents.each do |sc|
            if sc.to_ChillerElectricEIR.is_initialized
              chillers << sc.to_ChillerElectricEIR.get
            end
          end
          next if chillers.empty?

          # gather targets for chiller capacity
          chiller_max_flow_rate_min_error = sizing_benchmarks['chiller_max_flow_rate']['min_error']
          chiller_max_flow_rate_min_warning = sizing_benchmarks['chiller_max_flow_rate']['min_warning']
          chiller_max_flow_rate_max_warning = sizing_benchmarks['chiller_max_flow_rate']['max_warning']
          chiller_max_flow_rate_max_error = sizing_benchmarks['chiller_max_flow_rate']['max_error']
          chiller_max_flow_rate_units_ip = sizing_benchmarks['chiller_max_flow_rate']['units']

          # get capacity of loop (not individual chiller but entire loop)
          total_cooling_capacity_w = OpenstudioStandards::HVAC.plant_loop_total_cooling_capacity(plant_loop)
          total_cooling_capacity_ton = OpenStudio.convert(total_cooling_capacity_w, 'W', 'Btu/h').get / 12_000.0

          # get the max flow rate (not individual chiller)
          maximum_loop_flow_rate = OpenstudioStandards::HVAC.plant_loop_maximum_loop_flow_rate(plant_loop)
          maximum_loop_flow_rate_ip = OpenStudio.convert(maximum_loop_flow_rate, 'm^3/s', 'gal/min').get

          if total_cooling_capacity_ton < 0.01
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :error,
              message: "Cooling capacity for #{plant_loop.name.get} is too small for flow rate #{maximum_loop_flow_rate_ip.round(2)} gal/min.",
              object_type: 'PlantLoop',
              object_name: plant_loop.name.get,
              check_method: check_method,
              standard: target_standard
            )
          end

          # calculate the flow per tons of cooling
          model_flow_rate_per_ton_cooling_ip = maximum_loop_flow_rate_ip / total_cooling_capacity_ton

          # check flow rate per capacity
          if model_flow_rate_per_ton_cooling_ip < chiller_max_flow_rate_min_error
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :error,
              message: "Flow Rate of #{model_flow_rate_per_ton_cooling_ip.round(2)} #{chiller_max_flow_rate_units_ip} for #{plant_loop.name.get} is below #{chiller_max_flow_rate_min_error.round(2)} #{chiller_max_flow_rate_units_ip}.",
              object_type: 'PlantLoop',
              object_name: plant_loop.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_flow_rate_per_ton_cooling_ip,
              expected_value: chiller_max_flow_rate_min_error
            )
          elsif model_flow_rate_per_ton_cooling_ip < chiller_max_flow_rate_min_warning
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Flow Rate of #{model_flow_rate_per_ton_cooling_ip.round(2)} #{chiller_max_flow_rate_units_ip} for #{plant_loop.name.get} is below #{chiller_max_flow_rate_min_warning.round(2)} #{chiller_max_flow_rate_units_ip}.",
              object_type: 'PlantLoop',
              object_name: plant_loop.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_flow_rate_per_ton_cooling_ip,
              expected_value: chiller_max_flow_rate_min_warning
            )
          elsif model_flow_rate_per_ton_cooling_ip > chiller_max_flow_rate_max_warning
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Flow Rate of #{model_flow_rate_per_ton_cooling_ip.round(2)} #{chiller_max_flow_rate_units_ip} for #{plant_loop.name.get} is above #{chiller_max_flow_rate_max_warning.round(2)} #{chiller_max_flow_rate_units_ip}.",
              object_type: 'PlantLoop',
              object_name: plant_loop.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_flow_rate_per_ton_cooling_ip,
              expected_value: chiller_max_flow_rate_max_warning
            )
          elsif model_flow_rate_per_ton_cooling_ip > chiller_max_flow_rate_max_error
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :error,
              message: "Flow Rate of #{model_flow_rate_per_ton_cooling_ip.round(2)} #{chiller_max_flow_rate_units_ip} for #{plant_loop.name.get} is above #{chiller_max_flow_rate_max_error.round(2)} #{chiller_max_flow_rate_units_ip}.",
              object_type: 'PlantLoop',
              object_name: plant_loop.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_flow_rate_per_ton_cooling_ip,
              expected_value: chiller_max_flow_rate_max_error
            )
          end
        end

        # loop through air loops to get max flow rate and cooling capacity.
        @model.getAirLoopHVACs.sort.each do |air_loop|
          # skip DOAS systems for now
          sizing_system = air_loop.sizingSystem
          next if sizing_system.typeofLoadtoSizeOn.to_s == 'VentilationRequirement'

          # gather argument sizing_benchmarks for air_loop_max_flow_rate checks
          air_loop_max_flow_rate_min_error = sizing_benchmarks['air_loop_max_flow_rate']['min_error']
          air_loop_max_flow_rate_min_warning = sizing_benchmarks['air_loop_max_flow_rate']['min_warning']
          air_loop_max_flow_rate_max_warning = sizing_benchmarks['air_loop_max_flow_rate']['max_warning']
          air_loop_max_flow_rate_max_error = sizing_benchmarks['air_loop_max_flow_rate']['max_error']
          air_loop_max_flow_rate_units_ip = sizing_benchmarks['air_loop_max_flow_rate']['units']

          # get values from model for air loop checks
          floor_area_served = OpenstudioStandards::HVAC.air_loop_hvac_floor_area(air_loop)
          design_supply_air_flow_rate = OpenstudioStandards::HVAC.air_loop_hvac_design_supply_air_flow_rate(air_loop)

          # check max flow rate of air loops in the model
          model_normalized_flow_rate_si = design_supply_air_flow_rate / floor_area_served
          model_normalized_flow_rate_ip = OpenStudio.convert(model_normalized_flow_rate_si, 'm^3/m^2*s', air_loop_max_flow_rate_units_ip).get
          if model_normalized_flow_rate_ip < air_loop_max_flow_rate_min_error
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :error,
              message: "Flow Rate of #{model_normalized_flow_rate_ip.round(2)} #{air_loop_max_flow_rate_units_ip} for #{air_loop.name.get} is below #{air_loop_max_flow_rate_min_error.round(2)} #{air_loop_max_flow_rate_units_ip}.",
              object_type: 'AirLoopHVAC',
              object_name: air_loop.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_normalized_flow_rate_ip,
              expected_value: air_loop_max_flow_rate_min_error
            )
          elsif model_normalized_flow_rate_ip < air_loop_max_flow_rate_min_warning
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Flow Rate of #{model_normalized_flow_rate_ip.round(2)} #{air_loop_max_flow_rate_units_ip} for #{air_loop.name.get} is below #{air_loop_max_flow_rate_min_warning.round(2)} #{air_loop_max_flow_rate_units_ip}.",
              object_type: 'AirLoopHVAC',
              object_name: air_loop.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_normalized_flow_rate_ip,
              expected_value: air_loop_max_flow_rate_min_warning
            )
          elsif model_normalized_flow_rate_ip > air_loop_max_flow_rate_max_warning
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Flow Rate of #{model_normalized_flow_rate_ip.round(2)} #{air_loop_max_flow_rate_units_ip} for #{air_loop.name.get} is above #{air_loop_max_flow_rate_max_warning.round(2)} #{air_loop_max_flow_rate_units_ip}.",
              object_type: 'AirLoopHVAC',
              object_name: air_loop.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_normalized_flow_rate_ip,
              expected_value: air_loop_max_flow_rate_max_warning
            )
          elsif model_normalized_flow_rate_ip > air_loop_max_flow_rate_max_error
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :error,
              message: "Flow Rate of #{model_normalized_flow_rate_ip.round(2)} #{air_loop_max_flow_rate_units_ip} for #{air_loop.name.get} is above #{air_loop_max_flow_rate_max_error.round(2)} #{air_loop_max_flow_rate_units_ip}.",
              object_type: 'AirLoopHVAC',
              object_name: air_loop.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_normalized_flow_rate_ip,
              expected_value: air_loop_max_flow_rate_max_error
            )
          end

          # loop through air loops to get max flow rate and cooling capacity.

          # check if DOAS, don't check airflow or cooling capacity if it is
          sizing_system = air_loop.sizingSystem
          next if sizing_system.typeofLoadtoSizeOn.to_s == 'VentilationRequirement'

          # gather argument options for air_loop_cooling_capacity checks
          air_loop_cooling_capacity_min_error = sizing_benchmarks['air_loop_cooling_capacity']['min_error']
          air_loop_cooling_capacity_min_warning = sizing_benchmarks['air_loop_cooling_capacity']['min_warning']
          air_loop_cooling_capacity_max_warning = sizing_benchmarks['air_loop_cooling_capacity']['max_warning']
          air_loop_cooling_capacity_max_error = sizing_benchmarks['air_loop_cooling_capacity']['max_error']
          air_loop_cooling_capacity_units_ip = sizing_benchmarks['air_loop_cooling_capacity']['units']

          # check cooling capacity of air loops in the model
          floor_area_served = OpenstudioStandards::HVAC.air_loop_hvac_floor_area(air_loop)
          capacity = OpenstudioStandards::HVAC.air_loop_hvac_total_cooling_capacity(air_loop)
          model_normalized_capacity_si = capacity / floor_area_served
          model_normalized_capacity_ip = OpenStudio.convert(model_normalized_capacity_si, 'W/m^2', 'Btu/ft^2*h').get / 12_000.0

          # want to display in tons/ft^2 so invert number and display for checks
          model_tons_per_area_ip = 1.0 / model_normalized_capacity_ip
          if model_tons_per_area_ip < air_loop_cooling_capacity_min_error
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :error,
              message: "Cooling Capacity of #{model_tons_per_area_ip.round} #{air_loop_cooling_capacity_units_ip} for #{air_loop.name.get} is below #{air_loop_cooling_capacity_min_error.round} #{air_loop_cooling_capacity_units_ip}.",
              object_type: 'AirLoopHVAC',
              object_name: air_loop.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_tons_per_area_ip,
              expected_value: air_loop_cooling_capacity_min_error
            )
          elsif model_tons_per_area_ip < air_loop_cooling_capacity_min_warning
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Cooling Capacity of #{model_tons_per_area_ip.round} #{air_loop_cooling_capacity_units_ip} for #{air_loop.name.get} is below #{air_loop_cooling_capacity_min_warning.round} #{air_loop_cooling_capacity_units_ip}.",
              object_type: 'AirLoopHVAC',
              object_name: air_loop.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_tons_per_area_ip,
              expected_value: air_loop_cooling_capacity_min_warning
            )
          elsif model_tons_per_area_ip > air_loop_cooling_capacity_max_error
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :error,
              message: "Cooling Capacity of #{model_tons_per_area_ip.round} #{air_loop_cooling_capacity_units_ip} for #{air_loop.name.get} is above #{air_loop_cooling_capacity_max_error.round} #{air_loop_cooling_capacity_units_ip}.",
              object_type: 'AirLoopHVAC',
              object_name: air_loop.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_tons_per_area_ip,
              expected_value: air_loop_cooling_capacity_max_error
            )
          elsif model_tons_per_area_ip > air_loop_cooling_capacity_max_warning
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Cooling Capacity of #{model_tons_per_area_ip.round} #{air_loop_cooling_capacity_units_ip} for #{air_loop.name.get} is above #{air_loop_cooling_capacity_max_warning.round} #{air_loop_cooling_capacity_units_ip}.",
              object_type: 'AirLoopHVAC',
              object_name: air_loop.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_tons_per_area_ip,
              expected_value: air_loop_cooling_capacity_max_warning
            )
          end
        end

        # check heating capacity of thermal zones in the model with exterior exposure
        report_name = 'HVACSizingSummary'
        table_name = 'Zone Sensible Heating'
        column_name = 'User Design Load per Area'
        min_error = sizing_benchmarks['zone_heating_capacity']['min_error']
        min_warning = sizing_benchmarks['zone_heating_capacity']['min_warning']
        max_warning = sizing_benchmarks['zone_heating_capacity']['max_warning']
        max_error = sizing_benchmarks['zone_heating_capacity']['max_error']
        units_ip = sizing_benchmarks['zone_heating_capacity']['units']

        @model.getThermalZones.sort.each do |thermal_zone|
          next if thermal_zone.canBePlenum
          next if thermal_zone.exteriorSurfaceArea < 0.01

          # check actual against target
          query = "SELECT Value FROM tabulardatawithstrings WHERE ReportName='#{report_name}' and TableName='#{table_name}' and RowName= '#{thermal_zone.name.get.upcase}' and ColumnName= '#{column_name}'"
          results = @sql.execAndReturnFirstDouble(query)
          model_zone_heating_capacity_ip = OpenStudio.convert(results.to_f, 'W/m^2', units_ip).get
          if model_zone_heating_capacity_ip < min_error
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :error,
              message: "Heating Capacity of #{model_zone_heating_capacity_ip.round(2)} Btu/ft^2*h for #{thermal_zone.name.get} is below #{min_error.round(1)} Btu/ft^2*h.",
              object_type: 'ThermalZone',
              object_name: thermal_zone.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_zone_heating_capacity_ip,
              expected_value: min_error
            )
          elsif model_zone_heating_capacity_ip < min_warning
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Heating Capacity of #{model_zone_heating_capacity_ip.round(2)} Btu/ft^2*h for #{thermal_zone.name.get} is below #{min_warning.round(1)} Btu/ft^2*h.",
              object_type: 'ThermalZone',
              object_name: thermal_zone.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_zone_heating_capacity_ip,
              expected_value: min_warning
            )
          elsif model_zone_heating_capacity_ip > max_warning
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Heating Capacity of #{model_zone_heating_capacity_ip.round(2)} Btu/ft^2*h for #{thermal_zone.name.get} is above #{max_warning.round(1)} Btu/ft^2*h.",
              object_type: 'ThermalZone',
              object_name: thermal_zone.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_zone_heating_capacity_ip,
              expected_value: max_warning
            )
          elsif model_zone_heating_capacity_ip > max_error
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :error,
              message: "Heating Capacity of #{model_zone_heating_capacity_ip.round(2)} Btu/ft^2*h for #{thermal_zone.name.get} is above #{max_error.round(1)} Btu/ft^2*h.",
              object_type: 'ThermalZone',
              object_name: thermal_zone.name.get,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_zone_heating_capacity_ip,
              expected_value: max_error
            )
          end
        end
      rescue StandardError => e
        # brief description of ruby error
        result.fail!(e)

        # backtrace of ruby error for diagnostic use
        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end

    # Compare mechanical system efficiencies with a standard-derived reference.
    #
    # @note Relative comparisons are warnings; strict comparisons screen for matching values.
    #   Neither mode is a compliance determination.
    # @standards_reference ASHRAE 90.1-2013, Section 6.8.1 "Minimum Efficiency Requirements" (the
    #   code's existing "Tables 6.8.1 A-K" notation refers to the per-equipment-type subtables in
    #   this section, e.g. chillers, unitary/split-system AC and heat pumps, boilers, fans, and pumps)
    # @param category [String] category to bin this check into
    # @param target_standard [String] standard template, e.g. '90.1-2013'; see ASHRAE 90.1
    #   Tables 6.8.1 A-K for the component minimum efficiency requirements this check uses
    # @param standard_comparison [Boolean] explicitly screen against a 90.1 target
    # @param comparison_mode [Symbol] :relative or :strict for ASHRAE 90.1
    # @param strict_tolerance [Numeric] allowed fractional difference for strict matching
    # @param min_pass_pct [Double] allowed fractional decrease from the reference
    # @param max_pass_pct [Double] allowed fractional increase from the reference
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_hvac_efficiency(category, target_standard, standard_comparison: false, min_pass_pct: 0.3, max_pass_pct: 0.3,
                                   comparison_mode: :relative, strict_tolerance: StandardComparison::DEFAULT_STRICT_TOLERANCE, name_only: false)
      component_type_array = ['ChillerElectricEIR', 'CoilCoolingDXSingleSpeed', 'CoilCoolingDXTwoSpeed', 'CoilHeatingDXSingleSpeed', 'BoilerHotWater', 'FanConstantVolume', 'FanVariableVolume', 'PumpConstantSpeed', 'PumpVariableSpeed']

      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Mechanical System Efficiency'
      result.category = category
      result.reference_basis = if standard_comparison || comparison_mode == :strict
                                 "Standard screening (#{target_standard})"
                               else
                                 "Standard-derived reference (#{target_standard}; reasonableness screen)"
                               end

      if target_standard.include?('90.1-2013')
        result.description = "Compare with #{target_standard} Tables 6.8.1 A-K for the following component types: #{component_type_array.join(', ')}. This is not a compliance determination."
      else
        result.description = "Compare with #{target_standard} reference values for the following component types: #{component_type_array.join(', ')}. This is not a compliance determination."
      end

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      check_method = 'check_hvac_efficiency'

      begin
        StandardComparison.validate!(comparison_mode, strict_tolerance)
        if comparison_mode == :strict && !StandardComparison.ashrae_90_1?(target_standard)
          raise ArgumentError, 'Strict matching requires an ASHRAE 90.1 vintage.'
        end
        if standard_comparison && !(target_standard.is_a?(String) && /\A90\.1-\d{4}\z/.match?(target_standard) && Standard::STANDARDS_LIST.key?(target_standard))
          raise ArgumentError, 'Explicit standard comparison requires a registered ASHRAE 90.1 vintage.'
        end

        if StandardComparison.ashrae_90_1?(target_standard)
          result.reference_basis += " - #{StandardComparison.label(comparison_mode, strict_tolerance)}"
        end
        std = Standard.build(target_standard)
        comparison_severity = comparison_mode == :strict ? :error : :warning
        reference_word = standard_comparison || comparison_mode == :strict ? 'expected' : 'typical'
        min_pass_pct = max_pass_pct = strict_tolerance if comparison_mode == :strict
        # check ChillerElectricEIR objects (will also have curve check in different script)
        with_available_capacity(
          @model.getChillerElectricEIRs.sort, :chiller_electric_get_capacity, 'ChillerElectricEIR',
          result, check_method, target_standard
        ).each do |component|
          # eff values from model
          reference_cop = component.referenceCOP

          # get eff values from standards (if name doesn't have expected strings find object returns first object of multiple)
          standard_minimum_full_load_efficiency = std.chiller_electric_eir_standard_minimum_full_load_efficiency(component)

          # check actual against target
          if standard_minimum_full_load_efficiency.nil?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Can't find target full-load efficiency for #{component.name}.",
              object_type: 'ChillerElectricEIR',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard
            )
          elsif reference_cop < standard_minimum_full_load_efficiency * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "COP of #{StandardComparison.display(reference_cop, comparison_mode, digits: 2)} for #{component.name} is more than #{min_pass_pct * 100} % below the #{reference_word} value of #{StandardComparison.display(standard_minimum_full_load_efficiency, comparison_mode, digits: 2)}.",
              object_type: 'ChillerElectricEIR',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: reference_cop,
              expected_value: standard_minimum_full_load_efficiency
            )
          elsif reference_cop > standard_minimum_full_load_efficiency * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "COP of #{StandardComparison.display(reference_cop, comparison_mode, digits: 2)} for #{component.name} is more than #{max_pass_pct * 100} % above the #{reference_word} value of #{StandardComparison.display(standard_minimum_full_load_efficiency, comparison_mode, digits: 2)}.",
              object_type: 'ChillerElectricEIR',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: reference_cop,
              expected_value: standard_minimum_full_load_efficiency
            )
          end
        end

        # check CoilCoolingDXSingleSpeed objects (will also have curve check in different script)
        with_available_capacity(
          @model.getCoilCoolingDXSingleSpeeds, :coil_cooling_dx_single_speed_get_capacity, 'CoilCoolingDXSingleSpeed',
          result, check_method, target_standard
        ).each do |component|
          # eff values from model
          rated_cop = component.ratedCOP

          # get eff values from standards
          standard_minimum_cop = if packaged_terminal_90_1?(component, target_standard)
                                   std.coil_cooling_dx_single_speed_standard_minimum_cop(component, false, false, true)
                                 else
                                   std.coil_cooling_dx_single_speed_standard_minimum_cop(component)
                                 end

          # check actual against target
          if !standard_minimum_cop
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Can't find target COP for #{component.name}.",
              object_type: 'CoilCoolingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              fix: 'Verify the affected equipment\'s type, fuel, capacity, and reference-standard lookup inputs so a target COP can be found before assessing efficiency.'
            )
          elsif rated_cop < standard_minimum_cop * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "The COP of #{StandardComparison.display(rated_cop, comparison_mode, digits: 2)} for #{component.name} is more than #{min_pass_pct * 100} % below the #{reference_word} value of #{StandardComparison.display(standard_minimum_cop, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'CoilCoolingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: rated_cop,
              expected_value: standard_minimum_cop
            )
          elsif rated_cop > standard_minimum_cop * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "The COP of #{StandardComparison.display(rated_cop, comparison_mode, digits: 2)} for #{component.name} is more than #{max_pass_pct * 100} % above the #{reference_word} value of #{StandardComparison.display(standard_minimum_cop, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'CoilCoolingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: rated_cop,
              expected_value: standard_minimum_cop
            )
          end
        end

        # check CoilCoolingDXTwoSpeed objects (will also have curve check in different script)
        with_available_capacity(
          @model.getCoilCoolingDXTwoSpeeds.sort, :coil_cooling_dx_two_speed_get_capacity, 'CoilCoolingDXTwoSpeed',
          result, check_method, target_standard
        ).each do |component|
          # eff values from model
          rated_high_speed_cop = component.ratedHighSpeedCOP
          rated_low_speed_cop = component.ratedLowSpeedCOP

          # get eff values from standards
          standard_minimum_cop = std.coil_cooling_dx_two_speed_standard_minimum_cop(component)

          # check actual against target
          if !standard_minimum_cop
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Can't find target COP for #{component.name}.",
              object_type: 'CoilCoolingDXTwoSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              fix: 'Verify the affected equipment\'s type, fuel, capacity, and reference-standard lookup inputs so a target COP can be found before assessing efficiency.'
            )
            next
          elsif rated_high_speed_cop < standard_minimum_cop * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "The high-speed COP of #{StandardComparison.display(rated_high_speed_cop, comparison_mode, digits: 2)} for #{component.name} is more than #{min_pass_pct * 100} % below the #{reference_word} value of #{StandardComparison.display(standard_minimum_cop, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'CoilCoolingDXTwoSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: rated_high_speed_cop,
              expected_value: standard_minimum_cop
            )
          elsif rated_high_speed_cop > standard_minimum_cop * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "The high-speed COP of #{StandardComparison.display(rated_high_speed_cop, comparison_mode, digits: 2)} for #{component.name} is more than #{max_pass_pct * 100} % above the #{reference_word} value of #{StandardComparison.display(standard_minimum_cop, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'CoilCoolingDXTwoSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: rated_high_speed_cop,
              expected_value: standard_minimum_cop
            )
          end
          if rated_low_speed_cop < standard_minimum_cop * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "The low-speed COP of #{StandardComparison.display(rated_low_speed_cop, comparison_mode, digits: 2)} for #{component.name} is more than #{min_pass_pct * 100} % below the #{reference_word} value of #{StandardComparison.display(standard_minimum_cop, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'CoilCoolingDXTwoSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: rated_low_speed_cop,
              expected_value: standard_minimum_cop
            )
          elsif rated_low_speed_cop > standard_minimum_cop * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "The low-speed COP of #{StandardComparison.display(rated_low_speed_cop, comparison_mode, digits: 2)} for #{component.name} is more than #{max_pass_pct * 100} % above the #{reference_word} value of #{StandardComparison.display(standard_minimum_cop, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'CoilCoolingDXTwoSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: rated_low_speed_cop,
              expected_value: standard_minimum_cop
            )
          end
        end

        # check CoilHeatingDXSingleSpeed objects
        # @todo need to test this once json file populated for this data
        with_available_capacity(
          @model.getCoilHeatingDXSingleSpeeds.sort, :coil_heating_get_paired_coil_cooling_capacity, 'CoilHeatingDXSingleSpeed',
          result, check_method, target_standard
        ).each do |component|
          # eff values from model
          rated_cop = component.ratedCOP

          # get eff values from standards
          standard_minimum_cop = if packaged_terminal_90_1?(component, target_standard)
                                   std.coil_heating_dx_single_speed_standard_minimum_cop(component, false, false, true)
                                 else
                                   std.coil_heating_dx_single_speed_standard_minimum_cop(component)
                                 end

          # check actual against target
          if !standard_minimum_cop
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Can't find target COP for #{component.name}.",
              object_type: 'CoilHeatingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              fix: 'Verify the affected equipment\'s type, fuel, capacity, and reference-standard lookup inputs so a target COP can be found before assessing efficiency.'
            )
          elsif rated_cop < standard_minimum_cop * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "The COP of #{StandardComparison.display(rated_cop, comparison_mode, digits: 2)} for #{component.name} is more than #{min_pass_pct * 100} % below the #{reference_word} value of #{StandardComparison.display(standard_minimum_cop, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'CoilHeatingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: rated_cop,
              expected_value: standard_minimum_cop
            )
          elsif rated_cop > standard_minimum_cop * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "The COP of #{StandardComparison.display(rated_cop, comparison_mode, digits: 2)} for #{component.name} is more than #{max_pass_pct * 100} % above the #{reference_word} value of #{StandardComparison.display(standard_minimum_cop, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'CoilHeatingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: rated_cop,
              expected_value: standard_minimum_cop
            )
          end
        end

        # check BoilerHotWater
        with_available_capacity(
          @model.getBoilerHotWaters.sort, :boiler_hot_water_get_capacity, 'BoilerHotWater',
          result, check_method, target_standard
        ).each do |component|
          # eff values from model
          nominal_thermal_efficiency = component.nominalThermalEfficiency

          # get eff values from standards
          standard_minimum_thermal_efficiency = std.boiler_hot_water_standard_minimum_thermal_efficiency(component)

          # check actual against target
          if !standard_minimum_thermal_efficiency
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Can't find target thermal efficiency for #{component.name}.",
              object_type: 'BoilerHotWater',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              fix: 'Verify heating fuel, equipment type, and capacity against the selected reference dataset before comparing thermal efficiency.'
            )
          elsif nominal_thermal_efficiency < standard_minimum_thermal_efficiency * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "Nominal thermal efficiency of #{StandardComparison.display(nominal_thermal_efficiency, comparison_mode, digits: 2)} for #{component.name} is more than #{min_pass_pct * 100} % below the #{reference_word} value of #{StandardComparison.display(standard_minimum_thermal_efficiency, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'BoilerHotWater',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: nominal_thermal_efficiency,
              expected_value: standard_minimum_thermal_efficiency
            )
          elsif nominal_thermal_efficiency > standard_minimum_thermal_efficiency * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "Nominal thermal efficiency of #{StandardComparison.display(nominal_thermal_efficiency, comparison_mode, digits: 2)} for #{component.name} is more than #{max_pass_pct * 100} % above the #{reference_word} value of #{StandardComparison.display(standard_minimum_thermal_efficiency, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'BoilerHotWater',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: nominal_thermal_efficiency,
              expected_value: standard_minimum_thermal_efficiency
            )
          end
        end

        # check FanConstantVolume
        with_available_fan_airflow(
          @model.getFanConstantVolumes.sort, 'FanConstantVolume', result, check_method, target_standard
        ).each do |component|
          # eff values from model
          motor_eff = component.motorEfficiency

          # get eff values from standards
          motor_bhp = OpenstudioStandards::HVAC.fan_brake_horsepower(component)
          standard_minimum_motor_efficiency_and_size = std.fan_standard_minimum_motor_efficiency_and_size(component, motor_bhp)[0]

          # check actual against target
          if standard_minimum_motor_efficiency_and_size.nil?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Can't find target motor efficiency for #{component.name}.",
              object_type: 'FanConstantVolume',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard
            )
          elsif motor_eff < standard_minimum_motor_efficiency_and_size * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "Motor efficiency of #{StandardComparison.display(motor_eff, comparison_mode, digits: 2)} for #{component.name} is more than #{min_pass_pct * 100} % below the #{reference_word} value of #{StandardComparison.display(standard_minimum_motor_efficiency_and_size, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'FanConstantVolume',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: motor_eff,
              expected_value: standard_minimum_motor_efficiency_and_size
            )
          elsif motor_eff > standard_minimum_motor_efficiency_and_size * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "Motor efficiency of #{StandardComparison.display(motor_eff, comparison_mode, digits: 2)} for #{component.name} is more than #{max_pass_pct * 100} % above the #{reference_word} value of #{StandardComparison.display(standard_minimum_motor_efficiency_and_size, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'FanConstantVolume',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: motor_eff,
              expected_value: standard_minimum_motor_efficiency_and_size
            )
          end
        end

        # check FanVariableVolume
        with_available_fan_airflow(
          @model.getFanVariableVolumes.sort, 'FanVariableVolume', result, check_method, target_standard
        ).each do |component|
          # eff values from model
          motor_eff = component.motorEfficiency

          # get eff values from standards
          motor_bhp = OpenstudioStandards::HVAC.fan_brake_horsepower(component)
          standard_minimum_motor_efficiency_and_size = std.fan_standard_minimum_motor_efficiency_and_size(component, motor_bhp)[0]

          # check actual against target
          if standard_minimum_motor_efficiency_and_size.nil?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Can't find target motor efficiency for #{component.name}.",
              object_type: 'FanVariableVolume',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard
            )
          elsif motor_eff < standard_minimum_motor_efficiency_and_size * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "Motor efficiency of #{StandardComparison.display(motor_eff, comparison_mode, digits: 2)} for #{component.name} is more than #{min_pass_pct * 100} % below the #{reference_word} value of #{StandardComparison.display(standard_minimum_motor_efficiency_and_size, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'FanVariableVolume',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: motor_eff,
              expected_value: standard_minimum_motor_efficiency_and_size
            )
          elsif motor_eff > standard_minimum_motor_efficiency_and_size * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "Motor efficiency of #{StandardComparison.display(motor_eff, comparison_mode, digits: 2)} for #{component.name} is more than #{max_pass_pct * 100} % above the #{reference_word} value of #{StandardComparison.display(standard_minimum_motor_efficiency_and_size, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'FanVariableVolume',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: motor_eff,
              expected_value: standard_minimum_motor_efficiency_and_size
            )
          end
        end

        # check PumpConstantSpeed
        with_available_pump_flow(
          @model.getPumpConstantSpeeds.sort, 'PumpConstantSpeed', result, check_method, target_standard
        ).each do |component|
          # eff values from model
          motor_eff = component.motorEfficiency

          # get eff values from standards
          motor_bhp = OpenstudioStandards::HVAC.pump_get_brake_horsepower(component)
          next if motor_bhp < 0.0001 # less than 1 watt

          standard_minimum_motor_efficiency_and_size = std.pump_standard_minimum_motor_efficiency_and_size(component, motor_bhp)[0]

          # check actual against target
          if standard_minimum_motor_efficiency_and_size.nil?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Can't find target motor efficiency for #{component.name}.",
              object_type: 'PumpConstantSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard
            )
          elsif motor_eff < standard_minimum_motor_efficiency_and_size * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "Motor efficiency of #{StandardComparison.display(motor_eff, comparison_mode, digits: 2)} for #{component.name} is more than #{min_pass_pct * 100} % below the #{reference_word} value of #{StandardComparison.display(standard_minimum_motor_efficiency_and_size, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'PumpConstantSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: motor_eff,
              expected_value: standard_minimum_motor_efficiency_and_size
            )
          elsif motor_eff > standard_minimum_motor_efficiency_and_size * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "Motor efficiency of #{StandardComparison.display(motor_eff, comparison_mode, digits: 2)} for #{component.name} is more than #{max_pass_pct * 100} % above the #{reference_word} value of #{StandardComparison.display(standard_minimum_motor_efficiency_and_size, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'PumpConstantSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: motor_eff,
              expected_value: standard_minimum_motor_efficiency_and_size
            )
          end
        end

        # check PumpVariableSpeed
        with_available_pump_flow(
          @model.getPumpVariableSpeeds.sort, 'PumpVariableSpeed', result, check_method, target_standard
        ).each do |component|
          # eff values from model
          motor_eff = component.motorEfficiency

          # get eff values from standards
          motor_bhp = OpenstudioStandards::HVAC.pump_get_brake_horsepower(component)
          next if motor_bhp < 0.0001 # less than 1 watt

          standard_minimum_motor_efficiency_and_size = std.pump_standard_minimum_motor_efficiency_and_size(component, motor_bhp)[0]

          # check actual against target
          if standard_minimum_motor_efficiency_and_size.nil?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Can't find target motor efficiency for #{component.name}.",
              object_type: 'PumpVariableSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard
            )
          elsif motor_eff < standard_minimum_motor_efficiency_and_size * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "Motor efficiency of #{StandardComparison.display(motor_eff, comparison_mode, digits: 2)} for #{component.name} is more than #{min_pass_pct * 100} % below the #{reference_word} value of #{StandardComparison.display(standard_minimum_motor_efficiency_and_size, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'PumpVariableSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: motor_eff,
              expected_value: standard_minimum_motor_efficiency_and_size
            )
          elsif motor_eff > standard_minimum_motor_efficiency_and_size * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: comparison_severity,
              message: "Motor efficiency of #{StandardComparison.display(motor_eff, comparison_mode, digits: 2)} for #{component.name} is more than #{max_pass_pct * 100} % above the #{reference_word} value of #{StandardComparison.display(standard_minimum_motor_efficiency_and_size, comparison_mode, digits: 2)} for #{target_standard}.",
              object_type: 'PumpVariableSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: motor_eff,
              expected_value: standard_minimum_motor_efficiency_and_size
            )
          end
        end
      rescue StandardError => e
        # brief description of ruby error
        result.fail!(e)

        # backtrace of ruby error for diagnostic use
        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end

    def self.add_capacity_unavailable_flag(result, component, object_type, check_method, target_standard)
      result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
        severity: :info,
        message: "Cannot complete #{check_method} for #{component.name} against #{target_standard} because rated or autosized capacity is unavailable. Set a rated capacity or connect simulation SQL to retrieve the autosized capacity.",
        object_type: object_type,
        object_name: component.name.to_s,
        check_method: check_method,
        standard: target_standard
      )
    end
    private_class_method :add_capacity_unavailable_flag

    def self.packaged_terminal_90_1?(component, target_standard)
      return false unless StandardComparison.ashrae_90_1?(target_standard)

      zone_hvac = component.containingZoneHVACComponent
      return false if zone_hvac.empty?

      zone_hvac.get.to_ZoneHVACPackagedTerminalHeatPump.is_initialized ||
        zone_hvac.get.to_ZoneHVACPackagedTerminalAirConditioner.is_initialized
    end
    private_class_method :packaged_terminal_90_1?

    def self.with_available_capacity(components, capacity_method, object_type, result, check_method, target_standard)
      components.reject do |component|
        capacity = OpenstudioStandards::HVAC.public_send(capacity_method, component)
        next false unless capacity.nil?

        add_capacity_unavailable_flag(result, component, object_type, check_method, target_standard)
        true
      end
    end
    private_class_method :with_available_capacity

    def self.with_available_fan_airflow(fans, object_type, result, check_method, target_standard)
      fans.reject do |fan|
        next false if fan.maximumFlowRate.is_initialized || fan.autosizedMaximumFlowRate.is_initialized

        result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
          severity: :info,
          message: "Cannot complete #{check_method} for #{fan.name} against #{target_standard} because design airflow is unavailable. Set a maximum flow rate or connect simulation SQL to retrieve the autosized airflow.",
          object_type: object_type,
          object_name: fan.name.to_s,
          check_method: check_method,
          standard: target_standard
        )
        true
      end
    end
    private_class_method :with_available_fan_airflow

    def self.with_available_pump_flow(pumps, object_type, result, check_method, target_standard)
      pumps.reject do |pump|
        headered = pump.to_HeaderedPumpsConstantSpeed.is_initialized || pump.to_HeaderedPumpsVariableSpeed.is_initialized
        flow = headered ? pump.totalRatedFlowRate : pump.ratedFlowRate
        flow = headered ? pump.autosizedTotalRatedFlowRate : pump.autosizedRatedFlowRate if flow.empty?
        next false if flow.is_initialized && flow.get > 0

        reason = flow.empty? ? 'unavailable' : 'not positive'

        result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
          severity: :info,
          message: "Cannot complete #{check_method} for #{pump.name} because rated or autosized pump flow is #{reason}.",
          object_type: object_type, object_name: pump.name.to_s,
          check_method: check_method, standard: target_standard,
          fix: 'Set a positive rated pump flow or complete a valid sizing run so autosized flow is available, then rerun the pump comparison.'
        )
        true
      end
    end
    private_class_method :with_available_pump_flow

    # Check the mechanical system part load efficiencies against a standard
    #
    # @note This check raises :warning severity flags, since part-load curve deviations are a
    #   reasonableness signal to review rather than a direct standards violation.
    # @note This check compares the model's performance curves against the Standard's prototype
    #   equipment curve (e.g. EIR-FPLR) for the same equipment, looked up from the standards
    #   dataset rather than a published numeric table, since ASHRAE 90.1 does not publish part-load
    #   curve coefficients directly (only full-load/IPLV minimum values in Section 6.8.1).
    # @param category [String] category to bin this check into
    # @param target_standard [String] standard template, e.g. '90.1-2013'
    # @param min_pass_pct [Double] threshold for throwing an error for percent difference
    # @param max_pass_pct [Double] threshold for throwing an error for percent difference
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_hvac_part_load_efficiency(category, target_standard, min_pass_pct: 0.3, max_pass_pct: 0.3, name_only: false)
      component_type_array = ['ChillerElectricEIR', 'CoilCoolingDXSingleSpeed', 'CoilCoolingDXTwoSpeed', 'CoilHeatingDXSingleSpeed']

      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Mechanical System Part Load Efficiency'
      result.category = category
      result.description = "Check efficiency at 40% and 80% part-load against #{target_standard} for the following component types: #{component_type_array.join(', ')}. Check the EIR-versus-part-load-ratio curve for chillers and the EIR-versus-flow-fraction curve for DX coils."

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      std = Standard.build(target_standard)
      check_method = 'check_hvac_part_load_efficiency'

      # @todo add in check for VAV fan
      begin
        # @todo dynamically generate a list of possible options from the standards json
        chiller_air_cooled_condenser_types = ['WithCondenser', 'WithoutCondenser']
        chiller_water_cooled_compressor_types = ['Reciprocating', 'Scroll', 'Rotary Screw', 'Centrifugal']
        absorption_types = ['Single Effect', 'Double Effect Indirect Fired', 'Double Effect Direct Fired']

        # check getChillerElectricEIRs objects (will also have curve check in different script)
        with_available_capacity(
          @model.getChillerElectricEIRs.sort, :chiller_electric_get_capacity, 'ChillerElectricEIR',
          result, check_method, target_standard
        ).each do |component|
          # get curve and evaluate
          electric_input_to_cooling_output_ratio_function_of_plr = component.electricInputToCoolingOutputRatioFunctionOfPLR
          curve_40_pct = electric_input_to_cooling_output_ratio_function_of_plr.evaluate(0.4)
          curve_80_pct = electric_input_to_cooling_output_ratio_function_of_plr.evaluate(0.8)

          # find ac properties
          search_criteria = std.chiller_electric_eir_find_search_criteria(component)

          # extend search_criteria for absorption_type
          absorption_types.each do |absorption_type|
            if component.name.to_s.include?(absorption_type)
              search_criteria['absorption_type'] = absorption_type
              next
            end
          end
          # extend search_criteria for condenser type or compressor type
          if search_criteria['cooling_type'] == 'AirCooled'
            chiller_air_cooled_condenser_types.each do |condenser_type|
              if component.name.to_s.include?(condenser_type)
                search_criteria['condenser_type'] = condenser_type
                next
              end
            end
            # if no match and also no absorption_type then issue warning
            if (!search_criteria.key?('condenser_type') || search_criteria['condenser_type'].nil?) &&
               (!search_criteria.key?('absorption_type') || search_criteria['absorption_type'].nil?)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Can't find unique search criteria for #{component.name}. #{search_criteria}.",
                object_type: 'ChillerElectricEIR',
                object_name: component.name.to_s,
                check_method: check_method,
                standard: target_standard,
                fix: 'Provide unambiguous chiller classification, compressor, cooling-type, and capacity inputs for the reference lookup before comparing part-load curves.'
              )
              next # don't go past here
            end
          elsif search_criteria['cooling_type'] == 'WaterCooled'
            chiller_water_cooled_compressor_types.each do |compressor_type|
              if component.name.to_s.include?(compressor_type)
                search_criteria['compressor_type'] = compressor_type
                next
              end
            end
            # if no match and also no absorption_type then issue warning
            if (!search_criteria.key?('compressor_type') || search_criteria['compressor_type'].nil?) &&
               (!search_criteria.key?('absorption_type') || search_criteria['absorption_type'].nil?)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Can't find unique search criteria for #{component.name}. #{search_criteria}.",
                object_type: 'ChillerElectricEIR',
                object_name: component.name.to_s,
                check_method: check_method,
                standard: target_standard,
                fix: 'Provide unambiguous chiller classification, compressor, cooling-type, and capacity inputs for the reference lookup before comparing part-load curves.'
              )
              next # don't go past here
            end
          end

          # lookup chiller
          capacity_w = OpenstudioStandards::HVAC.chiller_electric_get_capacity(component)
          capacity_tons = OpenStudio.convert(capacity_w, 'W', 'ton').get
          chlr_props = std.model_find_object(std.standards_data['chillers'], search_criteria, capacity_tons, Date.today)
          if chlr_props.nil? && search_criteria.key?('compliance_path')
            search_criteria.delete('compliance_path')
            chlr_props = std.model_find_object(std.standards_data['chillers'], search_criteria, capacity_tons, Date.today)
          end
          if chlr_props.nil?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Didn't find chiller for #{component.name}. #{search_criteria}.",
              object_type: 'ChillerElectricEIR',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              fix: 'Verify the chiller classification and capacity against the selected standard\'s supported records before selecting a reference curve.'
            )
            next # don't go past here in loop if can't find curve
          end

          # temp model to hold temp curve
          model_temp = OpenStudio::Model::Model.new

          # create temp curve
          target_curve_name = chlr_props['eirfplr']
          if target_curve_name.nil? && std.is_a?(ASHRAE901)
            target_curve_name = std.chiller_electric_eir_get_eir_f_plr_curve_name(
              component, search_criteria['compressor_type'], search_criteria['cooling_type'],
              capacity_tons, search_criteria['compliance_path']
            )
          end
          if target_curve_name.nil?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Can't find target eirfplr curve for #{component.name}.",
              object_type: 'ChillerElectricEIR',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              fix: 'Verify the chiller reference record and its EIR-versus-part-load curve definition before comparing part-load performance.'
            )
            next # don't go past here in loop if can't find curve
          end
          temp_curve = part_load_reference_curve(std, model_temp, target_curve_name, component, 'ChillerElectricEIR', result, target_standard)
          next if temp_curve.nil?

          target_curve_40_pct = temp_curve.evaluate(0.4)
          target_curve_80_pct = temp_curve.evaluate(0.8)

          # check curve at two points
          if curve_40_pct < target_curve_40_pct * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 40% of #{curve_40_pct.round(2)} for #{component.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_curve_40_pct.round(2)} for #{target_standard}.",
              object_type: 'ChillerElectricEIR',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_40_pct,
              expected_value: target_curve_40_pct
            )
          elsif curve_40_pct > target_curve_40_pct * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 40% of #{curve_40_pct.round(2)} for #{component.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_curve_40_pct.round(2)} for #{target_standard}.",
              object_type: 'ChillerElectricEIR',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_40_pct,
              expected_value: target_curve_40_pct
            )
          end
          if curve_80_pct < target_curve_80_pct * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 80% of #{curve_80_pct.round(2)} for #{component.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_curve_80_pct.round(2)} for #{target_standard}.",
              object_type: 'ChillerElectricEIR',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_80_pct,
              expected_value: target_curve_80_pct
            )
          elsif curve_80_pct > target_curve_80_pct * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 80% of #{curve_80_pct.round(2)} for #{component.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_curve_80_pct.round(2)} for #{target_standard}.",
              object_type: 'ChillerElectricEIR',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_80_pct,
              expected_value: target_curve_80_pct
            )
          end
        end

        # check getCoilCoolingDXSingleSpeeds objects (will also have curve check in different script)
        with_available_capacity(
          @model.getCoilCoolingDXSingleSpeeds.sort, :coil_cooling_dx_single_speed_get_capacity, 'CoilCoolingDXSingleSpeed',
          result, check_method, target_standard
        ).each do |component|
          # get curve and evaluate
          eir_function_of_flow_fraction_curve = component.energyInputRatioFunctionOfFlowFractionCurve
          curve_40_pct = eir_function_of_flow_fraction_curve.evaluate(0.4)
          curve_80_pct = eir_function_of_flow_fraction_curve.evaluate(0.8)

          # find ac properties
          search_criteria = std.coil_dx_find_search_criteria(component)
          capacity_w = OpenstudioStandards::HVAC.coil_cooling_dx_single_speed_get_capacity(component)
          capacity_btu_per_hr = OpenStudio.convert(capacity_w, 'W', 'Btu/hr').get
          if OpenstudioStandards::HVAC.coil_dx_heat_pump?(component)
            ac_props = std.model_find_object(std.standards_data['heat_pumps'], search_criteria, capacity_btu_per_hr, Date.today)
          else
            ac_props = std.model_find_object(std.standards_data['unitary_acs'], search_criteria, capacity_btu_per_hr, Date.today)
          end

          # temp model to hold temp curve
          model_temp = OpenStudio::Model::Model.new

          # create temp curve
          target_curve_name = ac_props.nil? ? nil : ac_props['cool_eir_fflow']
          if target_curve_name.nil?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Can't find target cool_eir_fflow curve for #{component.name}.",
              object_type: 'CoilCoolingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              fix: 'Verify the cooling-coil reference record and its EIR-versus-flow curve definition before comparing part-load performance.'
            )
            next # don't go past here in loop if can't find curve
          end
          temp_curve = part_load_reference_curve(std, model_temp, target_curve_name, component, 'CoilCoolingDXSingleSpeed', result, target_standard)
          next if temp_curve.nil?

          target_curve_40_pct = temp_curve.evaluate(0.4)
          target_curve_80_pct = temp_curve.evaluate(0.8)

          # check curve at two points
          if curve_40_pct < target_curve_40_pct * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 40% of #{curve_40_pct.round(2)} for #{component.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_curve_40_pct.round(2)} for #{target_standard}.",
              object_type: 'CoilCoolingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_40_pct,
              expected_value: target_curve_40_pct
            )
          elsif curve_40_pct > target_curve_40_pct * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 40% of #{curve_40_pct.round(2)} for #{component.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_curve_40_pct.round(2)} for #{target_standard}.",
              object_type: 'CoilCoolingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_40_pct,
              expected_value: target_curve_40_pct
            )
          end
          if curve_80_pct < target_curve_80_pct * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 80% of #{curve_80_pct.round(2)} for #{component.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_curve_80_pct.round(2)} for #{target_standard}.",
              object_type: 'CoilCoolingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_80_pct,
              expected_value: target_curve_80_pct
            )
          elsif curve_80_pct > target_curve_80_pct * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 80% of #{curve_80_pct.round(2)} for #{component.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_curve_80_pct.round(2)} for #{target_standard}.",
              object_type: 'CoilCoolingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_80_pct,
              expected_value: target_curve_80_pct
            )
          end
        end

        # check CoilCoolingDXTwoSpeed objects (will also have curve check in different script)
        with_available_capacity(
          @model.getCoilCoolingDXTwoSpeeds.sort, :coil_cooling_dx_two_speed_get_capacity, 'CoilCoolingDXTwoSpeed',
          result, check_method, target_standard
        ).each do |component|
          # get curve and evaluate
          eir_function_of_flow_fraction_curve = component.energyInputRatioFunctionOfFlowFractionCurve
          curve_40_pct = eir_function_of_flow_fraction_curve.evaluate(0.4)
          curve_80_pct = eir_function_of_flow_fraction_curve.evaluate(0.8)

          # find ac properties
          search_criteria = std.coil_dx_find_search_criteria(component)
          capacity_w = OpenstudioStandards::HVAC.coil_cooling_dx_two_speed_get_capacity(component)
          capacity_btu_per_hr = OpenStudio.convert(capacity_w, 'W', 'Btu/hr').get
          ac_props = std.model_find_object(std.standards_data['unitary_acs'], search_criteria, capacity_btu_per_hr, Date.today)

          # temp model to hold temp curve
          model_temp = OpenStudio::Model::Model.new

          # create temp curve
          target_curve_name = ac_props.nil? ? nil : ac_props['cool_eir_fflow']
          if target_curve_name.nil?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Can't find target cool_eir_flow curve for #{component.name}.",
              object_type: 'CoilCoolingDXTwoSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              fix: 'Verify the cooling-coil reference record and its EIR-versus-flow curve definition before comparing part-load performance.'
            )
            next # don't go past here in loop if can't find curve
          end
          temp_curve = part_load_reference_curve(std, model_temp, target_curve_name, component, 'CoilCoolingDXTwoSpeed', result, target_standard)
          next if temp_curve.nil?

          target_curve_40_pct = temp_curve.evaluate(0.4)
          target_curve_80_pct = temp_curve.evaluate(0.8)

          # check curve at two points
          if curve_40_pct < target_curve_40_pct * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 40% of #{curve_40_pct.round(2)} for #{component.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_curve_40_pct.round(2)} for #{target_standard}.",
              object_type: 'CoilCoolingDXTwoSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_40_pct,
              expected_value: target_curve_40_pct
            )
          elsif curve_40_pct > target_curve_40_pct * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 40% of #{curve_40_pct.round(2)} for #{component.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_curve_40_pct.round(2)} for #{target_standard}.",
              object_type: 'CoilCoolingDXTwoSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_40_pct,
              expected_value: target_curve_40_pct
            )
          end
          if curve_80_pct < target_curve_80_pct * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 80% of #{curve_80_pct.round(2)} for #{component.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_curve_80_pct.round(2)} for #{target_standard}.",
              object_type: 'CoilCoolingDXTwoSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_80_pct,
              expected_value: target_curve_80_pct
            )
          elsif curve_80_pct > target_curve_80_pct * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 80% of #{curve_80_pct.round(2)} for #{component.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_curve_80_pct.round(2)} for #{target_standard}.",
              object_type: 'CoilCoolingDXTwoSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_80_pct,
              expected_value: target_curve_80_pct
            )
          end
        end

        # check CoilCoolingDXTwoSpeed objects (will also have curve check in different script)
        with_available_capacity(
          @model.getCoilHeatingDXSingleSpeeds.sort, :coil_heating_get_paired_coil_cooling_capacity, 'CoilHeatingDXSingleSpeed',
          result, check_method, target_standard
        ).each do |component|
          # get curve and evaluate
          eir_function_of_flow_fraction_curve = component.energyInputRatioFunctionofFlowFractionCurve # why lowercase of here but not in CoilCoolingDX objects
          curve_40_pct = eir_function_of_flow_fraction_curve.evaluate(0.4)
          curve_80_pct = eir_function_of_flow_fraction_curve.evaluate(0.8)

          # find ac properties
          search_criteria = std.coil_dx_find_search_criteria(component)
          capacity_w = OpenstudioStandards::HVAC.coil_heating_get_paired_coil_cooling_capacity(component)
          capacity_btu_per_hr = OpenStudio.convert(capacity_w, 'W', 'Btu/hr').get
          ac_props = std.model_find_object(std.standards_data['heat_pumps_heating'], search_criteria, capacity_btu_per_hr, Date.today)
          if ac_props.nil?
            target_curve_name = nil
          else
            target_curve_name = ac_props['heat_eir_fflow']
          end

          # temp model to hold temp curve
          model_temp = OpenStudio::Model::Model.new

          # create temp curve
          if target_curve_name.nil?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Can't find target curve for #{component.name}.",
              object_type: 'CoilHeatingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              fix: 'Verify the affected equipment\'s reference record and assigned performance-curve definition before comparing part-load performance.'
            )
            next # don't go past here in loop if can't find curve
          end
          temp_curve = part_load_reference_curve(std, model_temp, target_curve_name, component, 'CoilHeatingDXSingleSpeed', result, target_standard)
          next if temp_curve.nil?

          target_curve_40_pct = temp_curve.evaluate(0.4)
          target_curve_80_pct = temp_curve.evaluate(0.8)

          # check curve at two points
          if curve_40_pct < target_curve_40_pct * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 40% of #{curve_40_pct.round(2)} for #{component.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_curve_40_pct.round(2)} for #{target_standard}.",
              object_type: 'CoilHeatingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_40_pct,
              expected_value: target_curve_40_pct
            )
          elsif curve_40_pct > target_curve_40_pct * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 40% of #{curve_40_pct.round(2)} for #{component.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_curve_40_pct.round(2)} for #{target_standard}.",
              object_type: 'CoilHeatingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_40_pct,
              expected_value: target_curve_40_pct
            )
          end
          if curve_80_pct < target_curve_80_pct * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 80% of #{curve_80_pct.round(2)} for #{component.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_curve_80_pct.round(2)} for #{target_standard}.",
              object_type: 'CoilHeatingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_80_pct,
              expected_value: target_curve_80_pct
            )
          elsif curve_80_pct > target_curve_80_pct * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 80% of #{curve_80_pct.round(2)} for #{component.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_curve_80_pct.round(2)} for #{target_standard}.",
              object_type: 'CoilHeatingDXSingleSpeed',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_80_pct,
              expected_value: target_curve_80_pct
            )
          end
        end

        # check
        @model.getFanVariableVolumes.sort.each do |component|
          # skip if not on multi-zone system.
          if component.airLoopHVAC.is_initialized
            airloop = component.airLoopHVAC.get

            next unless airloop.thermalZones.size > 1.0
          end

          next if with_available_fan_airflow([component], 'FanVariableVolume', result, check_method, target_standard).empty?

          # skip of brake horsepower is 0
          next if OpenstudioStandards::HVAC.fan_brake_horsepower(component) < 0.0001 # less than 1 wat

          # temp model for use by temp model and target curve
          model_temp = OpenStudio::Model::Model.new

          # get coeficents for fan
          coefficients = (1..5).map { |number| component.public_send("fanPowerCoefficient#{number}") }
          unless coefficients.all?(&:is_initialized)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :info,
              message: "Fan part-load coefficients for #{component.name} are unavailable; comparison was not assessed.",
              object_type: 'FanVariableVolume', object_name: component.name.to_s,
              check_method: check_method, standard: target_standard,
              fix: 'Provide the fan\'s part-load polynomial coefficients or verify its supported fan representation before comparing performance.'
            )
            next
          end
          model_fan_coefs = coefficients.map(&:get)

          # make model curve
          model_curve = OpenStudio::Model::CurveQuartic.new(model_temp)
          model_curve.setCoefficient1Constant(model_fan_coefs[0])
          model_curve.setCoefficient2x(model_fan_coefs[1])
          model_curve.setCoefficient3xPOW2(model_fan_coefs[2])
          model_curve.setCoefficient4xPOW3(model_fan_coefs[3])
          model_curve.setCoefficient5xPOW4(model_fan_coefs[4])
          curve_40_pct = model_curve.evaluate(0.4)
          curve_80_pct = model_curve.evaluate(0.8)

          # get target coefs
          target_fan = OpenStudio::Model::FanVariableVolume.new(model_temp)
          target_set = OpenstudioStandards::HVAC.fan_variable_volume_set_control_type(target_fan, control_type: 'Multi Zone VAV with Static Pressure Setpoint Reset')
          target_coefficients = (1..5).map { |number| target_fan.public_send("fanPowerCoefficient#{number}") }
          unless target_set && target_coefficients.all?(&:is_initialized)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :info,
              message: "Fan part-load reference coefficients for #{component.name} are unavailable; comparison was not assessed.",
              object_type: 'FanVariableVolume', object_name: component.name.to_s,
              check_method: check_method, standard: target_standard,
              fix: 'Verify the selected fan reference and its part-load polynomial coefficients before comparing performance.'
            )
            next
          end
          target_fan_coefs = target_coefficients.map(&:get)

          # make model curve
          target_curve = OpenStudio::Model::CurveQuartic.new(model_temp)
          target_curve.setCoefficient1Constant(target_fan_coefs[0])
          target_curve.setCoefficient2x(target_fan_coefs[1])
          target_curve.setCoefficient3xPOW2(target_fan_coefs[2])
          target_curve.setCoefficient4xPOW3(target_fan_coefs[3])
          target_curve.setCoefficient5xPOW4(target_fan_coefs[4])
          target_curve_40_pct = target_curve.evaluate(0.4)
          target_curve_80_pct = target_curve.evaluate(0.8)

          # check curve at two points
          if curve_40_pct < target_curve_40_pct * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 40% of #{curve_40_pct.round(2)} for #{component.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_curve_40_pct.round(2)} for #{target_standard}.",
              object_type: 'FanVariableVolume',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_40_pct,
              expected_value: target_curve_40_pct
            )
          elsif curve_40_pct > target_curve_40_pct * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 40% of #{curve_40_pct.round(2)} for #{component.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_curve_40_pct.round(2)} for #{target_standard}.",
              object_type: 'FanVariableVolume',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_40_pct,
              expected_value: target_curve_40_pct
            )
          end
          if curve_80_pct < target_curve_80_pct * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 80% of #{curve_80_pct.round(2)} for #{component.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_curve_80_pct.round(2)} for #{target_standard}.",
              object_type: 'FanVariableVolume',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_80_pct,
              expected_value: target_curve_80_pct
            )
          elsif curve_80_pct > target_curve_80_pct * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The curve value at 80% of #{curve_80_pct.round(2)} for #{component.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_curve_80_pct.round(2)} for #{target_standard}.",
              object_type: 'FanVariableVolume',
              object_name: component.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: curve_80_pct,
              expected_value: target_curve_80_pct
            )
          end
        end
      rescue StandardError => e
        # brief description of ruby error
        result.fail!(e)

        # backtrace of ruby error for diagnostic use
        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end

    # @api private
    def self.part_load_reference_curve(standard, model, name, component, object_type, result, target_standard)
      curve = standard.model_add_curve(model, name)
      if curve.nil?
        result.flags << QAQCFlag.new(
          severity: :warning, check_method: result.check_method, standard: target_standard,
          object_type: object_type, object_name: component.name.to_s,
          message: "Can't find coefficients of curve called #{name} for #{component.name}; cannot check part-load performance.",
          fix: 'Restore the referenced curve definition and required coefficients in the applicable reference dataset, then rerun the comparison.'
        )
      end
      curve
    end
    private_class_method :part_load_reference_curve

    # Check primary plant loop heating and cooling equipment capacity against coil loads to find equipment that is significantly oversized or undersized.
    #
    # @note This check raises :warning severity flags, since a capacity mismatch is a reasonableness
    #   signal to review rather than a direct standards violation.
    # @note This check compares plant equipment capacity against modeled coil loads within the
    #   model itself, not a published ASHRAE 90.1 (or other standard) sizing table, so no standards
    #   reference applies.
    # @param category [String] category to bin this check into
    # @param target_standard [String] standard template, e.g. '90.1-2013'
    # @param max_pct_delta [Double] threshold for throwing an error for percent difference
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_plant_loop_capacity(category, target_standard, max_pct_delta: 0.3, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Plant Capacity'
      result.category = category
      result.description = 'Check that plant equipment capacity matches loads.'

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      std = Standard.build(target_standard)
      check_method = 'check_plant_loop_capacity'

      begin
        # Check the heating and cooling capacity of the plant loops against their coil loads
        @model.getPlantLoops.sort.each do |plant_loop|
          # Heating capacity
          htg_cap_w = OpenstudioStandards::HVAC.plant_loop_total_heating_capacity(plant_loop)

          # Cooling capacity
          clg_cap_w = OpenstudioStandards::HVAC.plant_loop_total_cooling_capacity(plant_loop)

          # Sum the load for each coil on the loop
          htg_load_w = 0.0
          clg_load_w = 0.0
          plant_loop.demandComponents.each do |dc|
            obj_type = dc.iddObjectType.valueName.to_s
            case obj_type
            when 'OS_Coil_Heating_Water'
              coil = dc.to_CoilHeatingWater.get
              if coil.ratedCapacity.is_initialized
                htg_load_w += coil.ratedCapacity.get
              elsif coil.autosizedRatedCapacity.is_initialized
                htg_load_w += coil.autosizedRatedCapacity.get
              end
            when 'OS_Coil_Cooling_Water'
              coil = dc.to_CoilCoolingWater.get
              if coil.autosizedDesignCoilLoad.is_initialized
                clg_load_w += coil.autosizedDesignCoilLoad.get
              end
            end
          end

          # Don't check loops with no loads.  These are probably SWH or non-typical loops that can't be checked by simple methods.
          # Heating
          missing_heater_capacities = []
          if htg_load_w > 0
            missing_heater_capacities = plant_loop.supplyComponents.filter_map do |component|
              heater = component.to_WaterHeaterStratified
              next if heater.empty?

              heater = heater.get
              next if heater.heater1Capacity.is_initialized || heater.autosizedHeater1Capacity.is_initialized

              heater
            end
          end
          if htg_load_w > 0 && !missing_heater_capacities.empty?
            missing_heater_capacities.each do |heater|
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :info,
                message: "Heating capacity for #{plant_loop.name} could not be assessed because heater 1 capacity for #{heater.name} is unavailable.",
                object_type: 'WaterHeaterStratified', object_name: heater.name.to_s,
                check_method: check_method, standard: target_standard,
                fix: 'Set heater 1 capacity explicitly or complete sizing so its autosized capacity is available before assessing plant capacity.'
              )
            end
          elsif htg_load_w > 0
            htg_cap_kbtu_per_hr = OpenStudio.convert(htg_cap_w, 'W', 'kBtu/hr').get.round(1)
            htg_load_kbtu_per_hr = OpenStudio.convert(htg_load_w, 'W', 'kBtu/hr').get.round(1)
            if ((htg_cap_w - htg_load_w) / htg_cap_w).abs > max_pct_delta
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "For #{plant_loop.name}, the total heating capacity of #{htg_cap_kbtu_per_hr} kBtu/hr is more than #{(max_pct_delta * 100.0).round(2)}% different from the combined coil load of #{htg_load_kbtu_per_hr} kBtu/hr. This could indicate significantly oversized or undersized equipment.",
                object_type: 'PlantLoop',
                object_name: plant_loop.name.to_s,
                check_method: check_method,
                standard: target_standard,
                actual_value: htg_cap_kbtu_per_hr,
                expected_value: htg_load_kbtu_per_hr
              )
            end
          end

          # Cooling
          if clg_load_w > 0
            clg_cap_tons = OpenStudio.convert(clg_cap_w, 'W', 'ton').get.round(1)
            clg_load_tons = OpenStudio.convert(clg_load_w, 'W', 'ton').get.round(1)
            if ((clg_cap_w - clg_load_w) / clg_cap_w).abs > max_pct_delta
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "For #{plant_loop.name}, the total cooling capacity of #{clg_load_tons} tons is more than #{(max_pct_delta * 100.0).round(2)}% different from the combined coil load of #{clg_load_tons} tons. This could indicate significantly oversized or undersized equipment.",
                object_type: 'PlantLoop',
                object_name: plant_loop.name.to_s,
                check_method: check_method,
                standard: target_standard,
                actual_value: clg_cap_tons,
                expected_value: clg_load_tons
              )
            end
          end
        end
      rescue StandardError => e
        # brief description of ruby error
        result.fail!(e)

        # backtrace of ruby error for diagnostic use
        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end

    # Check the plant loop operational vs. sizing temperatures and make sure everything is coordinated.
    # This identifies problems caused by sizing to one set of conditions and operating at a different set.
    #
    # @note Severity is derived per-flag from this check's existing Minor Error/Warning/Major Error
    #   classification (minor sizing mismatches vs. major out-of-bounds operating temperatures),
    #   rather than a single default severity.
    # @note This is a general modeling consistency check, not a direct code compliance check:
    #   it compares sizing inputs against operating setpoints/schedules within the model itself,
    #   so no ASHRAE 90.1 (or other standard) section or table applies.
    # @param category [String] category to bin this check into
    # @param max_sizing_temp_delta [Double] threshold for throwing an error for design sizing temperatures
    # @param max_operating_temp_delta [Double] threshold for throwing an error on operating temperatures
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_plant_loop_temperatures(category, max_sizing_temp_delta: 2.0, max_operating_temp_delta: 5.0, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Plant Loop Temperatures'
      result.category = category
      result.description = 'Check that plant-loop sizing and operating temperatures are coordinated.'

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      check_method = 'check_plant_loop_temperatures'

      begin
        # get the weather file run period (as opposed to design day run period)
        ann_env_pd = nil
        @sql.availableEnvPeriods.each do |env_pd|
          env_type = @sql.environmentType(env_pd)
          if env_type.is_initialized && (env_type.get == OpenStudio::EnvironmentType.new('WeatherRunPeriod'))
            ann_env_pd = env_pd
            break
          end
        end

        # only try to get the annual timeseries if an annual simulation was run
        if ann_env_pd.nil?
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :warning,
            message: 'Cannot find the annual simulation run period; cannot check equipment part-load ratios.',
            object_type: 'Model',
            object_name: @model.getBuilding.name.to_s,
            check_method: check_method
          )
          return result
        end

        # Check each plant loop in the model
        @model.getPlantLoops.sort.each do |plant_loop|
          supply_outlet_node_name = plant_loop.supplyOutletNode.name.to_s
          design_supply_temperature = plant_loop.sizingPlant.designLoopExitTemperature
          design_supply_temperature = OpenStudio.convert(design_supply_temperature, 'C', 'F').get
          design_temperature_difference = plant_loop.sizingPlant.loopDesignTemperatureDifference
          design_temperature_difference = OpenStudio.convert(design_temperature_difference, 'K', 'R').get

          # get min and max temperatures from setpoint manager
          spm_name = ''
          spm_type = '<unspecified>'
          spm_min_temp_f = nil
          spm_max_temp_f = nil
          spms = plant_loop.supplyOutletNode.setpointManagers
          unless spms.empty?
            spm = spms[0] # assume first setpoint manager is only setpoint manager
            spm_name = spm.name
            spm_type = spm.iddObjectType.valueName.to_s
            spm_temps_f = OpenstudioStandards::HVAC.setpoint_manager_min_max_temperature(spm)
            spm_min_temp_f = spm_temps_f['min_temp']
            spm_max_temp_f = spm_temps_f['max_temp']
          end

          # check setpoint manager temperatures against design temperatures
          case plant_loop.sizingPlant.loopType
          when 'Heating'
            if spm_max_temp_f && ((spm_max_temp_f - design_supply_temperature).abs > max_sizing_temp_delta)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{plant_loop.name} sizing uses a #{design_supply_temperature.round(1)}F supply water temperature, but the setpoint manager operates up to #{spm_max_temp_f.round(1)}F.",
                object_type: 'PlantLoop',
                object_name: plant_loop.name.to_s,
                check_method: check_method,
                actual_value: spm_max_temp_f,
                expected_value: design_supply_temperature
              )
            end
          when 'Cooling'
            if spm_min_temp_f && ((spm_min_temp_f - design_supply_temperature).abs > max_sizing_temp_delta)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{plant_loop.name} sizing uses a #{design_supply_temperature.round(1)}F supply water temperature, but the setpoint manager operates down to #{spm_min_temp_f.round(1)}F.",
                object_type: 'PlantLoop',
                object_name: plant_loop.name.to_s,
                check_method: check_method,
                actual_value: spm_min_temp_f,
                expected_value: design_supply_temperature
              )
            end
          end

          # get supply water temperatures for supply outlet node
          supply_temp_timeseries = @sql.timeSeries(ann_env_pd, 'Timestep', 'System Node Temperature', supply_outlet_node_name)
          if supply_temp_timeseries.empty?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "No supply-node temperature time series was found for '#{plant_loop.name}'.",
              object_type: 'PlantLoop',
              object_name: plant_loop.name.to_s,
              check_method: check_method,
              fix: 'Prepare the QAQC simulation outputs, rerun the model, and connect SQL containing supply-node temperature time series before reviewing plant temperatures.'
            )
            next
          else
            # convert to ruby array
            supply_temp_vector = supply_temp_timeseries.get.values
            temperatures = (0...supply_temp_vector.size).map { |i| supply_temp_vector[i] }
          end

          # get supply water flow rates for supply outlet node
          supply_flow_timeseries = @sql.timeSeries(ann_env_pd, 'Timestep', 'System Node Standard Density Volume Flow Rate', supply_outlet_node_name)
          if supply_flow_timeseries.empty?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "No supply-node flow-rate time series was found for '#{plant_loop.name}'.",
              object_type: 'PlantLoop',
              object_name: plant_loop.name.to_s,
              check_method: check_method,
              fix: 'Prepare the QAQC simulation outputs, rerun the model, and connect SQL containing supply-node flow time series before reviewing plant temperatures.'
            )
            next
          else
            # convert to ruby array
            supply_flow_vector = supply_flow_timeseries.get.values
            flowrates = (0...supply_flow_vector.size).map { |i| supply_flow_vector[i].to_f }
          end

          # check reasonableness of supply water temperatures when supply water flow rate is operating
          operating_temperatures = temperatures.select.with_index { |_t, k| flowrates[k] > 1e-8 }
          operating_temperatures = operating_temperatures.map { |t| ((t * 1.8) + 32.0) }

          if operating_temperatures.empty?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Flow rates are all zero in supply node time series for '#{plant_loop.name}'.",
              object_type: 'PlantLoop',
              object_name: plant_loop.name.to_s,
              check_method: check_method
            )
            next
          end

          runtime_fraction = operating_temperatures.size / temperatures.size.to_f
          temps_out_of_bounds = []
          case plant_loop.sizingPlant.loopType
          when 'Heating'
            design_return_temperature = design_supply_temperature - design_temperature_difference
            expected_max = spm_max_temp_f.nil? ? design_supply_temperature : [design_supply_temperature, spm_max_temp_f].max
            expected_min = spm_min_temp_f.nil? ? design_return_temperature : [design_return_temperature, spm_min_temp_f].min
            temps_out_of_bounds = operating_temperatures.select { |t| ((t + max_operating_temp_delta) < expected_min) || ((t - max_operating_temp_delta) > expected_max) }
          when 'Cooling'
            design_return_temperature = design_supply_temperature + design_temperature_difference
            expected_max = spm_max_temp_f.nil? ? design_return_temperature : [design_return_temperature, spm_max_temp_f].max
            expected_min = spm_min_temp_f.nil? ? design_supply_temperature : [design_supply_temperature, spm_min_temp_f].min
            temps_out_of_bounds = operating_temperatures.select { |t| ((t + max_operating_temp_delta) < expected_min) || ((t - max_operating_temp_delta) > expected_max) }
          when 'Condenser'
            design_return_temperature = design_supply_temperature + design_temperature_difference
            expected_max = spm_max_temp_f.nil? ? design_return_temperature : [design_return_temperature, spm_max_temp_f].max
            temps_out_of_bounds = operating_temperatures.select { |t| (t < 35.0) || (t > 100.0) || ((t - max_operating_temp_delta) > expected_max) }
          end

          next if temps_out_of_bounds.empty?

          min_op_temp_f = temps_out_of_bounds.min
          max_op_temp_f = temps_out_of_bounds.max
          # avg_F = temps_out_of_bounds.inject(:+).to_f / temps_out_of_bounds.size
          spm_min_temp_f = spm_min_temp_f.round(1) unless spm_min_temp_f.nil?
          spm_max_temp_f = spm_max_temp_f.round(1) unless spm_max_temp_f.nil?
          err = []
          err << 'Expected supply water temperatures out of bounds for'
          err << "#{plant_loop.sizingPlant.loopType} plant loop '#{plant_loop.name}'"
          err << "with a #{design_supply_temperature.round(1)}F design supply temperature and"
          err << "#{design_return_temperature.round(1)}F design return temperature and"
          err << "a setpoint manager '#{spm_name}' of type '#{spm_type}' with a"
          err << "#{spm_min_temp_f}F minimum setpoint temperature and"
          err << "#{spm_max_temp_f}F maximum setpoint temperature."
          err << "Out of #{operating_temperatures.size}/#{temperatures.size} (#{(runtime_fraction * 100.0).round(1)}%) operating supply water temperatures"
          err << "#{temps_out_of_bounds.size}/#{operating_temperatures.size} (#{((temps_out_of_bounds.size.to_f / operating_temperatures.size) * 100.0).round(1)}%)"
          err << "are out of bounds with #{min_op_temp_f.round(1)}F min and #{max_op_temp_f.round(1)}F max."
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :error,
            message: err.join(' ').gsub("\n", ''),
            object_type: 'PlantLoop',
            object_name: plant_loop.name.to_s,
            check_method: check_method
          )
        end
      rescue StandardError => e
        # brief description of ruby error
        result.fail!(e)

        # backtrace of ruby error for diagnostic use
        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end

    # Check the pumping power (W/gpm) for each pump in the model to identify unrealistically sized pumps.
    #
    # @note This check raises :warning severity flags, since pump power outside the expected
    #   range is a reasonableness signal to review rather than a direct standards violation.
    # @note This check compares against typical design W/gpm values, not a published ASHRAE 90.1
    #   table: Section 6.5.4 governs pump system design (e.g. variable flow/VSD requirements) but
    #   does not publish a pump power density limit table, so no standards reference applies.
    # @param category [String] category to bin this check into
    # @param target_standard [String] standard template, e.g. '90.1-2013'
    # @param max_pct_delta [Double] threshold for throwing an error for percent difference
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_pump_power(category, target_standard, max_pct_delta: 0.3, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Pump Power'
      result.category = category
      result.description = 'Check that pump power is reasonable for its flow rate.'

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      std = Standard.build(target_standard)
      check_method = 'check_pump_power'

      begin
        # Check each plant loop
        @model.getPlantLoops.sort.each do |plant_loop|
          # Set the expected/typical W/gpm
          loop_type = plant_loop.sizingPlant.loopType
          case loop_type
          when 'Heating', 'Condenser'
            expected_w_per_gpm = 19.0
          when 'Cooling'
            expected_w_per_gpm = 22.0
          end

          # Check the W/gpm for each pump on each plant loop
          plant_loop.supplyComponents.each do |component|
            # Get the W/gpm for the pump
            obj_type = component.iddObjectType.valueName.to_s
            pump = case obj_type
                   when 'OS_Pump_ConstantSpeed' then component.to_PumpConstantSpeed.get
                   when 'OS_Pump_VariableSpeed' then component.to_PumpVariableSpeed.get
                   when 'OS_HeaderedPumps_ConstantSpeed' then component.to_HeaderedPumpsConstantSpeed.get
                   when 'OS_HeaderedPumps_VariableSpeed' then component.to_HeaderedPumpsVariableSpeed.get
                   else
                     next # Skip non-pump objects
                   end
            next if with_available_pump_flow([pump], obj_type, result, check_method, target_standard).empty?

            if pump.ratedPowerConsumption.empty? && pump.autosizedRatedPowerConsumption.empty?
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :info,
                message: "Rated or autosized pump power for #{pump.name} is unavailable; comparison was not assessed.",
                object_type: obj_type, object_name: pump.name.to_s,
                check_method: check_method, standard: target_standard,
                fix: 'Set rated pump power explicitly or complete a valid sizing run so autosized power is available before comparing pump power per flow.'
              )
              next
            end
            actual_w_per_gpm = OpenstudioStandards::HVAC.pump_get_rated_w_per_gpm(pump)

            # Compare W/gpm to expected/typical values
            if ((expected_w_per_gpm - actual_w_per_gpm) / actual_w_per_gpm).abs > max_pct_delta
              if plant_loop.name.get.to_s.downcase.include? 'service water loop'
                # some service water loops use just water main pressure and have a dummy pump
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :warning,
                  message: "For #{component.name} on #{plant_loop.name}, the pumping power is #{actual_w_per_gpm.round(1)} W/gpm.",
                  object_type: obj_type,
                  object_name: component.name.to_s,
                  check_method: check_method,
                  standard: target_standard,
                  actual_value: actual_w_per_gpm
                )
              else
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :warning,
                  message: "For #{component.name} on #{plant_loop.name}, the actual pumping power of #{actual_w_per_gpm.round(1)} W/gpm is more than #{(max_pct_delta * 100.0).round(2)}% different from the typical #{expected_w_per_gpm} W/gpm for a #{loop_type} plant loop.",
                  object_type: obj_type,
                  object_name: component.name.to_s,
                  check_method: check_method,
                  standard: target_standard,
                  actual_value: actual_w_per_gpm,
                  expected_value: expected_w_per_gpm
                )
              end
            end
          end
        end
      rescue StandardError => e
        # brief description of ruby error
        result.fail!(e)

        # backtrace of ruby error for diagnostic use
        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end

    # Check for excess simulataneous heating and cooling
    #
    # @note The overcool-reheat threshold violation raises an :error severity flag, since it
    #   indicates a control or design problem; missing-data flags (e.g. timeseries not found)
    #   raise :warning severity since they only prevent that terminal from being checked.
    # @standards_reference ASHRAE 90.1-2013, Section 6.5.2 "Simultaneous Heating and Cooling
    #   Limitation", Section 6.5.2.1 "Zone Controls" (zone thermostatic controls shall prevent
    #   reheating, recooling, mixing of previously heated and cooled air, or other simultaneous
    #   operation of heating and cooling systems to the same zone)
    # @param category [String] category to bin this check into
    # @param max_pass_pct [Double] threshold for throwing an error for percent difference
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_simultaneous_heating_and_cooling(category, max_pass_pct: 0.1, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Simultaneous Heating and Cooling'
      result.category = category
      result.description = 'Check for simultaneous heating and cooling in single-duct VAV reheat terminals by analyzing hourly data when there is a cooling load.'

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      check_method = 'check_simultaneous_heating_and_cooling'

      begin
        # get the weather file run period (as opposed to design day run period)
        ann_env_pd = nil
        @sql.availableEnvPeriods.each do |env_pd|
          env_type = @sql.environmentType(env_pd)
          if env_type.is_initialized && (env_type.get == OpenStudio::EnvironmentType.new('WeatherRunPeriod'))
            ann_env_pd = env_pd
            break
          end
        end

        # only try to get the annual timeseries if an annual simulation was run
        if ann_env_pd.nil?
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :warning,
            message: 'Cannot find the annual simulation run period; cannot determine simultaneous heating and cooling.',
            object_type: 'Model',
            object_name: @model.getBuilding.name.to_s,
            check_method: check_method
          )
          return result
        end

        # For each VAV reheat terminal, calculate
        # the annual total % reheat hours.
        @model.getAirTerminalSingleDuctVAVReheats.sort.each do |term|
          # Reheat coil heating rate
          rht_coil = term.reheatCoil
          key_value = rht_coil.name.get.to_s.upcase # must be in all caps.
          time_step = 'Hourly' # "Zone Timestep", "Hourly", "HVAC System Timestep"
          variable_name = 'Heating Coil Heating Rate'
          variable_name_alt = 'Heating Coil Air Heating Rate'
          rht_rate_ts = @sql.timeSeries(ann_env_pd, time_step, variable_name, key_value) # key value would go at the end if we used it.

          # try and alternate variable name
          if rht_rate_ts.empty?
            rht_rate_ts = @sql.timeSeries(ann_env_pd, time_step, variable_name_alt, key_value) # key value would go at the end if we used it.
          end

          if rht_rate_ts.empty?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Heating-coil heating-rate time series was not found for #{key_value}.",
              object_type: 'AirTerminalSingleDuctVAVReheat',
              object_name: term.name.to_s,
              check_method: check_method
            )
          else

            rht_rate_ts = rht_rate_ts.get.values
            # Put timeseries into array
            rht_rate_vals = []
            for i in 0..(rht_rate_ts.size - 1)
              rht_rate_vals << rht_rate_ts[i]
            end

            # Zone Air Terminal Sensible Heating Rate
            key_value = "ADU #{term.name.get.to_s.upcase}" # must be in all caps.
            time_step = 'Hourly' # "Zone Timestep", "Hourly", "HVAC System Timestep"
            variable_name = 'Zone Air Terminal Sensible Cooling Rate'
            clg_rate_ts = @sql.timeSeries(ann_env_pd, time_step, variable_name, key_value) # key value would go at the end if we used it.
            if clg_rate_ts.empty?
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Zone air terminal sensible cooling-rate time series was not found for #{key_value}.",
                object_type: 'AirTerminalSingleDuctVAVReheat',
                object_name: term.name.to_s,
                check_method: check_method
              )
            else

              clg_rate_ts = clg_rate_ts.get.values
              # Put timeseries into array
              clg_rate_vals = []
              for i in 0..(clg_rate_ts.size - 1)
                clg_rate_vals << clg_rate_ts[i]
              end

              # Loop through each timestep and calculate the hourly
              # % reheat value.
              ann_rht_hrs = 0
              ann_clg_hrs = 0
              ann_pcts = []
              rht_rate_vals.zip(clg_rate_vals).each do |rht_w, clg_w|
                # Skip hours with no cooling (in heating mode)
                next if clg_w == 0

                pct_overcool_rht = rht_w / (rht_w + clg_w)
                ann_rht_hrs += pct_overcool_rht # implied * 1hr b/c hrly results
                ann_clg_hrs += 1
                ann_pcts << pct_overcool_rht.round(3)
              end

              # Calculate annual % reheat hours
              ann_pct_reheat = ((ann_rht_hrs / ann_clg_hrs) * 100).round(1)

              # Compare to limit
              if ann_pct_reheat > max_pass_pct * 100.0
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :error,
                  message: "#{term.name} has #{ann_pct_reheat}% overcool-reheat, which is greater than the limit of #{max_pass_pct * 100.0}%. This terminal is in cooling mode for #{ann_clg_hrs} hours of the year.",
                  object_type: 'AirTerminalSingleDuctVAVReheat',
                  object_name: term.name.to_s,
                  check_method: check_method,
                  actual_value: ann_pct_reheat,
                  expected_value: max_pass_pct * 100.0
                )
              end

            end

          end
        end
      rescue StandardError => e
        # brief description of ruby error
        result.fail!(e)

        # backtrace of ruby error for diagnostic use
        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end

    # Bin the hourly part load ratios into 10% bins
    #
    # @param hourly_part_load_ratios
    # @return [Array<Integer>] Array of 11 integers for each bin
    def self.hourly_part_load_ratio_bins(hourly_part_load_ratios)
      bins = Array.new(11, 0)
      hourly_part_load_ratios.each do |plr|
        if plr <= 0
          bins[0] += 1
        elsif plr > 0 && plr <= 0.1
          bins[1] += 1
        elsif plr > 0.1 && plr <= 0.2
          bins[2] += 1
        elsif plr > 0.2 && plr <= 0.3
          bins[3] += 1
        elsif plr > 0.3 && plr <= 0.4
          bins[4] += 1
        elsif plr > 0.4 && plr <= 0.5
          bins[5] += 1
        elsif plr > 0.5 && plr <= 0.6
          bins[6] += 1
        elsif plr > 0.6 && plr <= 0.7
          bins[7] += 1
        elsif plr > 0.7 && plr <= 0.8
          bins[8] += 1
        elsif plr > 0.8 && plr <= 0.9
          bins[9] += 1
        elsif plr > 0.9 # add over-100% PLRs to final bin
          bins[10] += 1
        end
      end

      # Convert bins from hour counts to % of operating hours.
      bins.each_with_index do |bin, i|
        bins[i] = bins[i] * 1.0 / hourly_part_load_ratios.size
      end

      return bins
    end

    # Checks part loads ratios for a piece of equipment using the part load timeseries
    #
    # @param sql [OpenStudio::SqlFile] OpenStudio SqlFile
    # @param ann_env_pd [String] EnvPeriod, typically 'WeatherRunPeriod'
    # @param time_step [String] timestep, typically 'Hourly'
    # @param variable_name [String] part load ratio variable name
    # @param equipment [OpenStudio::Model::ModelObject] OpenStudio ModelObject, usually an HVACComponent
    # @param design_power [Double] equipment design power, typically in watts
    # @param units [String] design_power units, typically 'W', default ''
    # @param expect_low_plr [Boolean] toggle for whether to expect very low part load ratios and not report a message if found
    # @return [String] string with error message, or nil if none
    def self.hvac_equipment_part_load_ratio_message(sql, ann_env_pd, time_step, variable_name, equipment, design_power, units: '', expect_low_plr: false)
      msg = nil
      key_value = equipment.name.get.to_s.upcase # must be in all caps
      ts = sql.timeSeries(ann_env_pd, time_step, variable_name, key_value)
      if ts.empty?
        msg = "Warning: #{variable_name} Time series not found for #{key_value}."
        return msg
      end

      if design_power.zero?
        return msg
      end

      # Convert to array
      ts = ts.get.values
      plrs = []
      for i in 0..(ts.size - 1)
        plrs << (ts[i] / design_power.to_f)
      end

      # Bin part load ratios
      bins = hourly_part_load_ratio_bins(plrs)
      frac_hrs_above_90 = bins[10]
      frac_hrs_above_80 = frac_hrs_above_90 + bins[9]
      frac_hrs_above_70 = frac_hrs_above_80 + bins[8]
      frac_hrs_above_60 = frac_hrs_above_70 + bins[7]
      frac_hrs_above_50 = frac_hrs_above_60 + bins[6]
      frac_hrs_zero = bins[0]

      pretty_bins = bins.map { |x| (x * 100).round(2) }
      sizing_context = 'Percentages include all sampled hours, including hours off. Review design capacity, staging, schedules, and operating conditions before concluding equipment is incorrectly sized.'

      # Check top-end part load ratio bins
      if expect_low_plr
        msg = "Warning: #{equipment.name} with design size #{design_power.round(2)} #{units} is expected to have a low part-load ratio. Bins of PLR [0%,0%-10%,...]: #{pretty_bins}."
      elsif frac_hrs_zero >= 1.0 - 1.0e-6
        msg = "Warning: For #{equipment.name}, all sampled hours have zero load; equipment never runs."
      elsif frac_hrs_above_50 < 0.01
        msg = "Major Error: For #{equipment.name} with design size #{design_power.round(2)} #{units}, #{(frac_hrs_above_50 * 100).round(2)}% of hours are above 50% part-load. This may indicate significantly oversized equipment. Bins of PLR [0%,0%-10%,...]: #{pretty_bins}. #{sizing_context}."
      elsif frac_hrs_above_60 < 0.01
        msg = "Minor Error: For #{equipment.name} with design size #{design_power.round(2)} #{units}, #{(frac_hrs_above_60 * 100).round(2)}% of hours are above 60% part-load. This may indicate significantly oversized equipment. Bins of PLR [0%,0%-10%,...]: #{pretty_bins}. #{sizing_context}."
      elsif frac_hrs_above_80 < 0.01
        msg = "Warning: For #{equipment.name} with design size #{design_power.round(2)} #{units}, #{(frac_hrs_above_80 * 100).round(2)}% of hours are above 80% part-load. This may indicate oversized equipment. Bins of PLR [0%,0%-10%,...]: #{pretty_bins}. #{sizing_context}."
      elsif frac_hrs_above_90 > 0.05
        msg = "Warning: For #{equipment.name} with design size #{design_power.round(2)} #{units}, #{(frac_hrs_above_90 * 100).round(2)}% of hours are above 90% part-load. This may indicate undersized equipment. Bins of PLR [0%,0%-10%,...]: #{pretty_bins}. #{sizing_context}."
      elsif frac_hrs_above_90 > 0.1
        msg = "Minor Error: For #{equipment.name} with design size #{design_power.round(2)} #{units}, #{(frac_hrs_above_90 * 100).round(2)}% of hours are above 90% part-load. This may indicate significantly undersized equipment. Bins of PLR [0%,0%-10%,...]: #{pretty_bins}. #{sizing_context}."
      elsif frac_hrs_above_90 > 0.2
        msg = "Major Error: For #{equipment.name} with design size #{design_power.round(2)} #{units}, #{(frac_hrs_above_90 * 100).round(2)}% of hours are above 90% part-load. This may indicate significantly undersized equipment. Bins of PLR [0%,0%-10%,...]: #{pretty_bins}. #{sizing_context}."
      end
      return msg
    end

    # Converts a legacy "Warning: "/"Minor Error: "/"Major Error: " prefixed message (as returned by
    # {.hvac_equipment_part_load_ratio_message}) into a QAQCFlag, mapping Major Error to
    # :error severity and Warning/Minor Error to :warning severity, with the legacy prefix stripped.
    #
    # @param msg [String, nil] message as returned by hvac_equipment_part_load_ratio_message, or nil
    # @param object_type [String] the OpenStudio object class name affected
    # @param object_name [String] the name of the affected object
    # @param check_method [String] the name of the check method raising this flag
    # @return [QAQCFlag, nil] a finding, or nil if msg is nil
    def self.flag_from_legacy_prefixed_message(msg, object_type: nil, object_name: nil, check_method: nil)
      return nil if msg.nil?

      severity = :warning
      stripped_msg = msg
      if msg.start_with?('Major Error: ')
        severity = :error
        stripped_msg = msg.sub('Major Error: ', '')
      elsif msg.start_with?('Minor Error: ')
        stripped_msg = msg.sub('Minor Error: ', '')
      elsif msg.start_with?('Warning: ')
        stripped_msg = msg.sub('Warning: ', '')
      end

      OpenstudioStandards::QAQC::QAQCFlag.new(
        severity: severity,
        message: stripped_msg,
        object_type: object_type,
        object_name: object_name,
        check_method: check_method
      )
    end

    # Check primary heating and cooling equipment part load ratios to find equipment that is significantly oversized or undersized.
    #
    # @note Severity is derived per-flag from the legacy Warning/Minor Error/Major Error classification
    #   embedded in messages returned by {.hvac_equipment_part_load_ratio_message}, via
    #   {.flag_from_legacy_prefixed_message}, rather than a single default severity.
    # @note This check compares equipment part load ratios against internal reasonableness
    #   thresholds, not a published ASHRAE 90.1 (or other standard) table, so no standards
    #   reference applies.
    # @param category [String] category to bin this check into
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_hvac_equipment_part_load_ratios(category, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Part Load'
      result.category = category
      result.description = 'Check that equipment operates at reasonable part-load ratios.'

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      check_method = 'check_hvac_equipment_part_load_ratios'

      begin
        # Establish limits for % of operating hrs expected above 90% part load
        expected_pct_hrs_above_90 = 0.1

        # get the weather file run period (as opposed to design day run period)
        ann_env_pd = nil
        @sql.availableEnvPeriods.each do |env_pd|
          env_type = @sql.environmentType(env_pd)
          if env_type.is_initialized && (env_type.get == OpenStudio::EnvironmentType.new('WeatherRunPeriod'))
            ann_env_pd = env_pd
            break
          end
        end

        # only try to get the annual timeseries if an annual simulation was run
        if ann_env_pd.nil?
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :warning,
            message: 'Cannot find the annual simulation run period; cannot check equipment part-load ratios.',
            object_type: 'Model',
            object_name: @model.getBuilding.name.to_s,
            check_method: check_method
          )
          return result
        end

        # Boilers
        @model.getBoilerHotWaters.sort.each do |boiler|
          msg = hvac_equipment_part_load_ratio_message(@sql, ann_env_pd, 'Hourly', 'Boiler Part Load Ratio', boiler, 1.0)
          flag = OpenstudioStandards::QAQC.flag_from_legacy_prefixed_message(msg, object_type: 'BoilerHotWater', object_name: boiler.name.to_s, check_method: check_method)
          result.flags << flag unless flag.nil?
        end

        # Chillers
        @model.getChillerElectricEIRs.sort.each do |chiller|
          msg = hvac_equipment_part_load_ratio_message(@sql, ann_env_pd, 'Hourly', 'Chiller Part Load Ratio', chiller, 1.0)
          flag = OpenstudioStandards::QAQC.flag_from_legacy_prefixed_message(msg, object_type: 'ChillerElectricEIR', object_name: chiller.name.to_s, check_method: check_method)
          result.flags << flag unless flag.nil?
        end

        # Cooling Towers (Single Speed)
        @model.getCoolingTowerSingleSpeeds.sort.each do |cooling_tower|
          # Get the design fan power
          if cooling_tower.fanPoweratDesignAirFlowRate.is_initialized
            design_power = cooling_tower.fanPoweratDesignAirFlowRate.get
          elsif cooling_tower.autosizedFanPoweratDesignAirFlowRate.is_initialized
            design_power = cooling_tower.autosizedFanPoweratDesignAirFlowRate.get
          else
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Could not determine peak power for #{cooling_tower.name}; cannot check part-load ratios.",
              object_type: 'CoolingTowerSingleSpeed',
              object_name: cooling_tower.name.to_s,
              check_method: check_method
            )
            next
          end

          msg = hvac_equipment_part_load_ratio_message(@sql, ann_env_pd, 'Hourly', 'Cooling Tower Fan Electric Power', cooling_tower, design_power, units: 'W')
          flag = OpenstudioStandards::QAQC.flag_from_legacy_prefixed_message(msg, object_type: 'CoolingTowerSingleSpeed', object_name: cooling_tower.name.to_s, check_method: check_method)
          result.flags << flag unless flag.nil?
        end

        # Cooling Towers (Two Speed)
        @model.getCoolingTowerTwoSpeeds.sort.each do |cooling_tower|
          # Get the design fan power
          if cooling_tower.highFanSpeedFanPower.is_initialized
            design_power = cooling_tower.highFanSpeedFanPower.get
          elsif cooling_tower.autosizedHighFanSpeedFanPower.is_initialized
            design_power = cooling_tower.autosizedHighFanSpeedFanPower.get
          else
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Could not determine peak power for #{cooling_tower.name}; cannot check part-load ratios.",
              object_type: 'CoolingTowerTwoSpeed',
              object_name: cooling_tower.name.to_s,
              check_method: check_method
            )
            next
          end

          msg = hvac_equipment_part_load_ratio_message(@sql, ann_env_pd, 'Hourly', 'Cooling Tower Fan Electric Power', cooling_tower, design_power, units: 'W')
          flag = OpenstudioStandards::QAQC.flag_from_legacy_prefixed_message(msg, object_type: 'CoolingTowerTwoSpeed', object_name: cooling_tower.name.to_s, check_method: check_method)
          result.flags << flag unless flag.nil?
        end

        # Cooling Towers (Variable Speed)
        @model.getCoolingTowerVariableSpeeds.sort.each do |cooling_tower|
          # Get the design fan power
          if cooling_tower.designFanPower.is_initialized
            design_power = cooling_tower.designFanPower.get
          elsif cooling_tower.autosizedDesignFanPower.is_initialized
            design_power = cooling_tower.autosizedDesignFanPower.get
          else
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Could not determine peak power for #{cooling_tower.name}; cannot check part-load ratios.",
              object_type: 'CoolingTowerVariableSpeed',
              object_name: cooling_tower.name.to_s,
              check_method: check_method
            )
            next
          end

          msg = hvac_equipment_part_load_ratio_message(@sql, ann_env_pd, 'Hourly', 'Cooling Tower Fan Electric Power', cooling_tower, design_power, units: 'W')
          flag = OpenstudioStandards::QAQC.flag_from_legacy_prefixed_message(msg, object_type: 'CoolingTowerVariableSpeed', object_name: cooling_tower.name.to_s, check_method: check_method)
          result.flags << flag unless flag.nil?
        end

        # DX Cooling Coils (Single Speed)
        @model.getCoilCoolingDXSingleSpeeds.sort.each do |dx_coil|
          # Get the design coil capacity
          if dx_coil.ratedTotalCoolingCapacity.is_initialized
            design_power = dx_coil.ratedTotalCoolingCapacity.get
          elsif dx_coil.autosizedRatedTotalCoolingCapacity.is_initialized
            design_power = dx_coil.autosizedRatedTotalCoolingCapacity.get
          else
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Could not determine capacity for #{dx_coil.name}; cannot check part-load ratios.",
              object_type: 'CoilCoolingDXSingleSpeed',
              object_name: dx_coil.name.to_s,
              check_method: check_method
            )
            next
          end

          msg = hvac_equipment_part_load_ratio_message(@sql, ann_env_pd, 'Hourly', 'Cooling Coil Total Cooling Rate', dx_coil, design_power, units: 'W')
          flag = OpenstudioStandards::QAQC.flag_from_legacy_prefixed_message(msg, object_type: 'CoilCoolingDXSingleSpeed', object_name: dx_coil.name.to_s, check_method: check_method)
          result.flags << flag unless flag.nil?
        end

        # DX Cooling Coils (Two Speed)
        @model.getCoilCoolingDXTwoSpeeds.sort.each do |dx_coil|
          # Get the design coil capacity
          if dx_coil.ratedHighSpeedTotalCoolingCapacity.is_initialized
            design_power = dx_coil.ratedHighSpeedTotalCoolingCapacity.get
          elsif dx_coil.autosizedRatedHighSpeedTotalCoolingCapacity.is_initialized
            design_power = dx_coil.autosizedRatedHighSpeedTotalCoolingCapacity.get
          else
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Could not determine capacity for #{dx_coil.name}; cannot check part-load ratios.",
              object_type: 'CoilCoolingDXTwoSpeed',
              object_name: dx_coil.name.to_s,
              check_method: check_method
            )
            next
          end

          msg = hvac_equipment_part_load_ratio_message(@sql, ann_env_pd, 'Hourly', 'Cooling Coil Total Cooling Rate', dx_coil, design_power, units: 'W')
          flag = OpenstudioStandards::QAQC.flag_from_legacy_prefixed_message(msg, object_type: 'CoilCoolingDXTwoSpeed', object_name: dx_coil.name.to_s, check_method: check_method)
          result.flags << flag unless flag.nil?
        end

        # DX Cooling Coils (Variable Speed)
        @model.getCoilCoolingDXVariableSpeeds.sort.each do |dx_coil|
          # Get the design coil capacity
          if dx_coil.grossRatedTotalCoolingCapacityAtSelectedNominalSpeedLevel.is_initialized
            design_power = dx_coil.grossRatedTotalCoolingCapacityAtSelectedNominalSpeedLevel.get
          elsif dx_coil.autosizedGrossRatedTotalCoolingCapacityAtSelectedNominalSpeedLevel.is_initialized
            design_power = dx_coil.autosizedGrossRatedTotalCoolingCapacityAtSelectedNominalSpeedLevel.get
          else
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Could not determine capacity for #{dx_coil.name}; cannot check part-load ratios.",
              object_type: 'CoilCoolingDXVariableSpeed',
              object_name: dx_coil.name.to_s,
              check_method: check_method
            )
            next
          end

          msg = hvac_equipment_part_load_ratio_message(@sql, ann_env_pd, 'Hourly', 'Cooling Coil Total Cooling Rate', dx_coil, design_power, units: 'W')
          flag = OpenstudioStandards::QAQC.flag_from_legacy_prefixed_message(msg, object_type: 'CoilCoolingDXVariableSpeed', object_name: dx_coil.name.to_s, check_method: check_method)
          result.flags << flag unless flag.nil?
        end

        # Gas Heating Coils
        @model.getCoilHeatingGass.sort.each do |gas_coil|
          # Get the design coil capacity
          if gas_coil.nominalCapacity.is_initialized
            design_power = gas_coil.nominalCapacity.get
          elsif gas_coil.autosizedNominalCapacity.is_initialized
            design_power = gas_coil.autosizedNominalCapacity.get
          else
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Could not determine capacity for #{gas_coil.name}; cannot check part-load ratios.",
              object_type: 'CoilHeatingGas',
              object_name: gas_coil.name.to_s,
              check_method: check_method
            )
            next
          end

          if (gas_coil.name.to_s.include? 'Backup') || (gas_coil.name.to_s.include? 'Supplemental')
            msg = hvac_equipment_part_load_ratio_message(@sql, ann_env_pd, 'Hourly', 'Heating Coil Heating Rate', gas_coil, design_power, units: 'W', expect_low_plr: true)
          else
            msg = hvac_equipment_part_load_ratio_message(@sql, ann_env_pd, 'Hourly', 'Heating Coil Heating Rate', gas_coil, design_power, units: 'W')
          end
          flag = OpenstudioStandards::QAQC.flag_from_legacy_prefixed_message(msg, object_type: 'CoilHeatingGas', object_name: gas_coil.name.to_s, check_method: check_method)
          result.flags << flag unless flag.nil?
        end

        # Electric Heating Coils
        @model.getCoilHeatingElectrics.sort.each do |electric_coil|
          # Get the design coil capacity
          if electric_coil.nominalCapacity.is_initialized
            design_power = electric_coil.nominalCapacity.get
          elsif electric_coil.autosizedNominalCapacity.is_initialized
            design_power = electric_coil.autosizedNominalCapacity.get
          else
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Could not determine capacity for #{electric_coil.name}; cannot check part-load ratios.",
              object_type: 'CoilHeatingElectric',
              object_name: electric_coil.name.to_s,
              check_method: check_method
            )
            next
          end

          if (electric_coil.name.to_s.include? 'Backup') || (electric_coil.name.to_s.include? 'Supplemental')
            msg = hvac_equipment_part_load_ratio_message(@sql, ann_env_pd, 'Hourly', 'Heating Coil Heating Rate', electric_coil, design_power, units: 'W', expect_low_plr: true)
          else
            msg = hvac_equipment_part_load_ratio_message(@sql, ann_env_pd, 'Hourly', 'Heating Coil Heating Rate', electric_coil, design_power, units: 'W')
          end
          flag = OpenstudioStandards::QAQC.flag_from_legacy_prefixed_message(msg, object_type: 'CoilHeatingElectric', object_name: electric_coil.name.to_s, check_method: check_method)
          result.flags << flag unless flag.nil?
        end

        # DX Heating Coils (Single Speed)
        @model.getCoilHeatingDXSingleSpeeds.sort.each do |dx_coil|
          # Get the design coil capacity
          if dx_coil.ratedTotalHeatingCapacity.is_initialized
            design_power = dx_coil.ratedTotalHeatingCapacity.get
          elsif dx_coil.autosizedRatedTotalHeatingCapacity.is_initialized
            design_power = dx_coil.autosizedRatedTotalHeatingCapacity.get
          else
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Could not determine capacity for #{dx_coil.name}; cannot check part-load ratios.",
              object_type: 'CoilHeatingDXSingleSpeed',
              object_name: dx_coil.name.to_s,
              check_method: check_method
            )
            next
          end

          msg = hvac_equipment_part_load_ratio_message(@sql, ann_env_pd, 'Hourly', 'Heating Coil Heating Rate', dx_coil, design_power, units: 'W')
          flag = OpenstudioStandards::QAQC.flag_from_legacy_prefixed_message(msg, object_type: 'CoilHeatingDXSingleSpeed', object_name: dx_coil.name.to_s, check_method: check_method)
          result.flags << flag unless flag.nil?
        end
      rescue StandardError => e
        # brief description of ruby error
        result.fail!(e)

        # backtrace of ruby error for diagnostic use
        if @error_backtrace
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          )
        end
      end

      return result
    end
  end
end
