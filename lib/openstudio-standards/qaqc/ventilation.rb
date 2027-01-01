module OpenstudioStandards
  module QAQC
    # Reviews assigned infiltration inputs and schedules without assuming a leakage target.
    # @note No universal standard applies. Optional reference comparisons use the pressure
    #   conversions in OpenstudioStandards::Infiltration (Gowri et al., 2009, doi:10.2172/968203)
    #   or the nominal 4 Pa basis of NIST TN 2221. They are not airtightness-test compliance.
    #   Design-flow findings for spaces without an outdoor boundary are informational.
    # @param category [String] reporting category
    # @param reference [Hash, nil] explicit symbol-keyed reference: :method ('nist' or
    #   'prototype'), :airtightness_value (m3/h/m2), :pressure (Pa), :area_basis
    #   ('4-sided', '5-sided', or '6-sided'). The method declares the nominal input convention;
    #   weather coefficients and HVAC-on/off schedules are not inferred from object names.
    # @param tolerance [Numeric] allowed relative departure from supplied nominal reference
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_infiltration_inputs(category, reference: nil, tolerance: 0.2, name_only: false)
      controls_check(__method__, 'Infiltration Inputs', category,
                     'Review infiltration coverage, active flow inputs, weather coefficients, and schedules; compare only with an explicit reference.', name_only) do |result|
        controls_validate_number!('tolerance', tolerance, maximum: 1.0)
        reference_rate = ventilation_infiltration_reference(reference) unless reference.nil?
        if reference_rate
          envelope = @model.getSurfaces.select { |surface| surface.outsideBoundaryCondition == 'Outdoors' && ['Wall', 'RoofCeiling'].include?(surface.surfaceType) }.sum(&:grossArea)
          reference_area = @model.getSpaces.sum { |space| ventilation_infiltration_area(space, reference[:area_basis]) }
          reference_rate = envelope > 0 ? reference_rate * reference_area / envelope : nil
        end
        afn = !@model.getAirflowNetworkSurfaces.empty?
        schedules = {}
        @model.getSpaces.sort.each do |space|
          exterior = space.surfaces.any? { |surface| surface.outsideBoundaryCondition == 'Outdoors' }
          flow_severity = exterior ? :warning : :info
          loads = space.spaceInfiltrationDesignFlowRates.to_a
          loads += space.spaceType.get.spaceInfiltrationDesignFlowRates.to_a if space.spaceType.is_initialized
          loads.uniq! { |load| load.handle.to_s }
          alternative = afn || !space.spaceInfiltrationEffectiveLeakageAreas.empty? || !space.spaceInfiltrationFlowCoefficients.empty?
          if space.spaceType.is_initialized
            type = space.spaceType.get
            alternative ||= !type.spaceInfiltrationEffectiveLeakageAreas.empty? || !type.spaceInfiltrationFlowCoefficients.empty?
          end
          if alternative
            controls_flag(result, space, :info, 'AirflowNetwork or a leakage-area/flow-coefficient model is present; its infiltration magnitude was not assessed.')
          elsif loads.empty? && space.exteriorArea > 0 && (reference_rate.nil? || !reference_rate.zero?)
            controls_flag(result, space, :warning, 'Exterior space has no assigned infiltration model; confirm intentional airtightness or another modeled airflow path.')
          end
          next if loads.empty?

          expected = reference_rate * space.exteriorArea if reference_rate
          loads.each do |load|
            flow = load.getDesignFlowRate(space.floorArea, space.exteriorArea, space.exteriorWallArea, space.volume)
            coefficients = [load.constantTermCoefficient, load.temperatureTermCoefficient,
                            load.velocityTermCoefficient, load.velocitySquaredTermCoefficient]
            if !flow.finite? || flow < 0 || coefficients.any? { |value| !value.finite? }
              controls_flag(result, load, :error, "#{space.name}: infiltration flow or weather coefficients are invalid.", actual: flow)
              next
            end
            if (flow.zero? && (reference_rate.nil? || !reference_rate.zero?)) || coefficients.all?(&:zero?)
              controls_flag(result, load, flow_severity, "#{space.name}: infiltration design flow or all weather coefficients are zero.")
            elsif coefficients.any? { |value| value < 0 }
              controls_flag(result, load, :info, "#{space.name}: negative weather coefficients require review of the correlation's validity range; they are not automatically invalid.")
            end
            if load.schedule.empty?
              controls_flag(result, load, :info, "#{space.name}: infiltration schedule is defaulted/unavailable; schedule operation was not assessed.")
            else
              ventilation_fraction_schedule(load.schedule.get, result, schedules)
            end
            next if reference_rate.nil? || alternative

            if (flow - expected).abs > (expected.abs * tolerance) + 1.0e-9
              controls_flag(result, load, flow_severity,
                            "#{space.name}: nominal infiltration #{flow.round(6)} m3/s differs from the declared #{reference[:method]} reference #{expected.round(6)} m3/s by more than #{tolerance * 100}%. HVAC-on/off objects are compared separately, not added.",
                            actual: flow, expected: expected,
                            fix: 'Confirm the declared nominal method, leakage pressure, area normalization, and intentional door/process infiltration.')
            end
          end
          if reference_rate.nil?
            reason = reference.nil? ? 'No airtightness reference supplied' : 'Reference envelope normalization area is unavailable'
            controls_flag(result, space, :info, "#{reason}; infiltration configuration was reviewed, but rate magnitude was not assessed.")
          end
        end
      end
    end

    # Reviews DCV configuration and implemented template-specific applicability.
    # @standards_reference For example ASHRAE 90.1-2013, Section 6.4.3.8.
    #   Uses the selected Standard's DCV predicates; their documented exception coverage applies.
    # @note This is not a complete compliance determination. Missing sizing inputs are
    #   informational, not evidence that DCV is unnecessary. No sizing run is launched.
    # @param category [String] reporting category
    # @param target_standard [String] registered standards template
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_demand_controlled_ventilation(category, target_standard, name_only: false)
      controls_check(__method__, 'Demand-Controlled Ventilation', category,
                     'Review DCV controls and requirements implemented for the target standard and climate zone.', name_only) do |result|
        standard = Standard.build(target_standard)
        schedules = {}
        ventilation_air_loops.each do |air_loop, controller|
          mechanical = controller.controllerMechanicalVentilation
          if mechanical.demandControlledVentilation
            loops = air_loop.to_AirLoopHVAC.is_initialized ? [air_loop] : air_loop.airLoops.to_a
            spaces = loops.flat_map { |loop| loop.thermalZones.flat_map { |zone| zone.spaces.to_a } }
            if spaces.any? { |space| space.numberOfPeople > 0 } &&
               spaces.none? { |space| space.designSpecificationOutdoorAir.is_initialized && space.designSpecificationOutdoorAir.get.outdoorAirFlowperPerson > 0 }
              controls_flag(result, mechanical, :warning, 'DCV is enabled, but served spaces have no per-person outdoor-air component to modulate.',
                            standard: target_standard)
            end
            ventilation_fraction_schedule(mechanical.availabilitySchedule, result, schedules)
          end
          climate = ventilation_requirement_climate(air_loop, standard, :dcv, result)
          next if climate.nil? || ventilation_minimum_oa(air_loop, controller, result).nil?

          required = standard.air_loop_hvac_demand_control_ventilation_required?(air_loop, climate)
          if required && !mechanical.demandControlledVentilation
            controls_flag(result, air_loop, :warning, "DCV is required by the implemented #{target_standard} applicability rules but is disabled; review standards exceptions.",
                          actual: false, expected: true, standard: target_standard)
          end
        end
      end
    end

    # Reviews installed recovery devices and implemented template-specific ERV applicability.
    # @standards_reference For example ASHRAE 90.1-2013, Section 6.5.6.1 and
    #   Tables 6.5.6.1-1/6.5.6.1-2. Uses the selected Standard's applicability predicate.
    # @note Exception coverage is limited to the existing Standard implementation.
    #   Effectiveness sanity checks are not a rated enthalpy-recovery compliance test.
    # @param category [String] reporting category
    # @param target_standard [String] registered standards template
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_energy_recovery(category, target_standard, name_only: false)
      controls_check(__method__, 'Energy Recovery', category,
                     'Review recovery availability/effectiveness and requirements implemented for the target standard.', name_only) do |result|
        standard = Standard.build(target_standard)
        schedules = {}
        ventilation_air_loops.each do |air_loop, controller|
          system = air_loop.airLoopHVACOutdoorAirSystem
          system = system.get if system.respond_to?(:is_initialized)
          components = system.oaComponents
          exchangers = components.filter_map do |component|
            typed = component.to_HeatExchangerAirToAirSensibleAndLatent
            typed.get if typed.is_initialized
          end
          other_recovery = components.any? do |component|
            component.iddObjectType.valueName.include?('HeatExchanger') && component.to_HeatExchangerAirToAirSensibleAndLatent.empty?
          end
          exchangers.each do |exchanger|
            ventilation_fraction_schedule(exchanger.availabilitySchedule, result, schedules)
            values = [:sensibleEffectivenessat100HeatingAirFlow, :latentEffectivenessat100HeatingAirFlow,
                      :sensibleEffectivenessat75HeatingAirFlow, :latentEffectivenessat75HeatingAirFlow,
                      :sensibleEffectivenessat100CoolingAirFlow, :latentEffectivenessat100CoolingAirFlow,
                      :sensibleEffectivenessat75CoolingAirFlow, :latentEffectivenessat75CoolingAirFlow].map { |getter| exchanger.public_send(getter) }
            if values.any? { |value| !value.finite? || value < 0 || value > 1 }
              controls_flag(result, exchanger, :error, 'Recovery effectiveness inputs must be finite fractions between 0 and 1.')
            elsif values.all?(&:zero?)
              controls_flag(result, exchanger, :warning, 'All rated recovery effectiveness inputs are zero; confirm that the exchanger can recover energy.')
            end
          end
          if other_recovery
            controls_flag(result, air_loop, :info, 'A desiccant or flat-plate recovery device is present; its effectiveness and standards applicability were not assessed.')
            next
          end
          climate = ventilation_requirement_climate(air_loop, standard, :erv, result)
          next if climate.nil?

          flow = ventilation_flow(air_loop, :designSupplyAirFlowRate, :autosizedDesignSupplyAirFlowRate)
          minimum = ventilation_minimum_oa(air_loop, controller, result)
          if flow.nil?
            controls_flag(result, air_loop, :info, 'Positive design supply airflow is unavailable; energy-recovery requirement was not assessed.')
            next
          elsif !flow.finite? || flow <= 0 || (!minimum.nil? && minimum > flow)
            controls_flag(result, air_loop, :error, 'Design supply airflow must be positive and no less than minimum outdoor airflow; energy-recovery applicability was not assessed.')
            next
          end
          next if minimum.nil?

          schedule = air_loop.availabilitySchedule
          next if ventilation_fraction_schedule(schedule, result, schedules).nil?

          if standard.air_loop_hvac_energy_recovery_ventilator_required?(air_loop, climate) && exchangers.empty?
            controls_flag(result, air_loop, :warning, "Energy recovery is required by the implemented #{target_standard} applicability rules but no supported exchanger is present; review exceptions.",
                          actual: false, expected: true, standard: target_standard)
          end
        end
      end
    end

    # Compares effective space OA design flows with typical space-type targets.
    # @standards_reference ASHRAE 62.1 breathing-zone rates (for example 2013, Table 6.2.2.1)
    #   where applicable; curated ventilation data records health-care/exhaust-driven exceptions.
    # @note The 20% tolerance is a user-selected reasonableness policy, not a code allowance.
    #   Zone/system ventilation efficiency and actual delivered air are not assessed here.
    # @param category [String] reporting category
    # @param target_standard [String] registered standards template
    # @param tolerance [Numeric] acceptable relative departure from typical design flow
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_outdoor_air_rates(category, target_standard, tolerance: 0.2, name_only: false)
      controls_check(__method__, 'Outdoor Air Design Rates', category,
                     'Compare effective space outdoor-air inputs, including overrides, against typical space-type targets.', name_only) do |result|
        controls_validate_number!('tolerance', tolerance, maximum: 1.0)
        standard = Standard.build(target_standard)
        method = standard.model_ventilation_method(@model)
        schedules = {}
        @model.getSpaces.sort.each do |space|
          next if OpenstudioStandards::Space.space_plenum?(space)

          type = space.spaceType
          rates = type.is_initialized ? ventilation_target_rates(type.get, standard) : nil
          if rates.nil?
            controls_flag(result, space, :info, 'Applicable space-type ventilation targets are unavailable; outdoor-air rate comparison was not assessed.',
                          standard: target_standard,
                          fix: 'Verify space-type classifications, occupancy assumptions, and the selected ventilation reference dataset before comparing outdoor-air rates.')
            next
          end
          targets = [OpenStudio.convert(rates[:per_person], 'cfm', 'm^3/s').get * space.numberOfPeople,
                     OpenStudio.convert(rates[:per_area], 'cfm/ft^2', 'm^3/s*m^2').get * space.floorArea,
                     rates[:air_changes] * space.volume / 3600.0]
          expected = method == 'Maximum' ? targets.max : targets.sum
          optional = space.designSpecificationOutdoorAir
          if optional.empty?
            if expected > 0
              controls_flag(result, space, :warning, 'No effective outdoor-air specification is assigned although the space-type target is positive.',
                            actual: 0.0, expected: expected, standard: target_standard)
            end
            next
          end
          oa = optional.get
          components = [oa.outdoorAirFlowperPerson * space.numberOfPeople, oa.outdoorAirFlowperFloorArea * space.floorArea,
                        oa.outdoorAirFlowRate, oa.outdoorAirFlowAirChangesperHour * space.volume / 3600.0]
          actual = oa.outdoorAirMethod == 'Maximum' ? components.max : components.sum
          if components.any? { |value| !value.finite? || value < 0 }
            controls_flag(result, space, :error, 'Outdoor-air design inputs must be finite and nonnegative.', standard: target_standard)
            next
          end
          ventilation_fraction_schedule(oa.outdoorAirFlowRateFractionSchedule.get, result, schedules) if oa.outdoorAirFlowRateFractionSchedule.is_initialized
          next if (actual - expected).abs <= (expected.abs * tolerance) + 1.0e-9

          controls_flag(result, space, :warning,
                        "Outdoor-air design flow #{actual.round(6)} m3/s is outside #{tolerance * 100}% of #{expected.round(6)} m3/s (#{rates[:source]}); includes the effective space override and #{oa.outdoorAirMethod} method.",
                        actual: actual, expected: expected, standard: target_standard)
        end
      end
    end

    # Reports gross design-condition OA conditioning estimates on each OA air-loop path.
    # @note No standard or high-load acceptance limit applies. These are informational,
    #   steady-state estimates, not annual results or net coil loads. Recovery, economizers,
    #   schedules, fan heat, and zone/system ventilation efficiency are not credited.
    #   Uses pressure-adjusted dry-air density at 20 C, cp=1006 J/kg/K and hfg=2501000 J/kg.
    # @param category [String] reporting category
    # @param heating_temperature [Numeric] indoor heating reference, C
    # @param cooling_temperature [Numeric] indoor cooling reference, C
    # @param cooling_humidity_ratio [Numeric] indoor cooling reference, kg water/kg dry air
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_outdoor_air_loads(category, heating_temperature: 21.0, cooling_temperature: 24.0, cooling_humidity_ratio: 0.01, name_only: false)
      controls_check(__method__, 'Outdoor Air Design Load Estimates', category,
                     'Report gross OA heating and cooling estimates for conventional air loops and DOAS on their own load paths.', name_only) do |result|
        [heating_temperature, cooling_temperature].each do |temperature|
          raise ArgumentError, 'Indoor reference temperatures must be finite and above absolute zero.' unless temperature.is_a?(Numeric) && temperature.finite? && temperature > -273.15
        end
        controls_validate_number!('cooling_humidity_ratio', cooling_humidity_ratio, maximum: 1.0)
        supplied = @model.getAirLoopHVACDedicatedOutdoorAirSystems.flat_map { |system| system.airLoops.map { |loop| loop.handle.to_s } }
        ventilation_air_loops.each do |air_loop, controller|
          next if supplied.include?(air_loop.handle.to_s)

          flow = ventilation_minimum_oa(air_loop, controller, result)
          next if flow.nil?

          days = @model.getDesignDays.select { |day| ['WinterDesignDay', 'SummerDesignDay'].include?(day.dayType) }
          if days.empty?
            controls_flag(result, air_loop, :info, 'Heating/cooling design days are missing; OA conditioning loads were not estimated.')
            next
          end
          ['WinterDesignDay', 'SummerDesignDay'].each do |season|
            candidates = days.select { |day| day.dayType == season }
            if candidates.empty?
              controls_flag(result, air_loop, :info, "#{season} inputs are missing; that OA load estimate was not assessed.")
              next
            end
            candidates.each do |day|
              pressure = day.barometricPressure
              if !pressure.finite? || pressure <= 0
                controls_flag(result, day, :warning, 'Positive design-day pressure is required for the OA load estimate.')
                next
              end
              density = pressure / (287.055 * 293.15)
              temperature = day.maximumDryBulbTemperature
              if season == 'WinterDesignDay'
                temperature -= day.dailyDryBulbTemperatureRange
                heating = flow * density * 1006.0 * [heating_temperature - temperature, 0].max
                controls_flag(result, air_loop, :info,
                              "#{day.name}: gross OA sensible heating estimate #{(heating / 1000).round(2)} kW at #{flow.round(4)} m3/s, outdoors #{temperature} C, indoors #{heating_temperature} C; no recovery credit.",
                              actual: { outdoor_air_m3_s: flow, heating_sensible_w: heating, pressure_pa: pressure })
              else
                sensible = flow * density * 1006.0 * [temperature - cooling_temperature, 0].max
                humidity = ventilation_design_day_humidity(day)
                latent = humidity.nil? ? nil : flow * density * 2_501_000.0 * [humidity - cooling_humidity_ratio, 0].max
                latent_text = latent.nil? ? 'latent not assessed (humidity inputs unavailable/unsupported)' : "latent #{(latent / 1000).round(2)} kW"
                controls_flag(result, air_loop, :info,
                              "#{day.name}: gross OA cooling estimate sensible #{(sensible / 1000).round(2)} kW, #{latent_text}, at #{flow.round(4)} m3/s; indoors #{cooling_temperature} C / #{cooling_humidity_ratio} kg/kg; no recovery credit.",
                              actual: { outdoor_air_m3_s: flow, cooling_sensible_w: sensible, cooling_latent_w: latent, pressure_pa: pressure })
              end
            end
          end
        end
      end
    end

    # Review outdoor-air flow limits, simultaneous fraction schedules, and economizer limits.
    # @note This input-consistency screen is not a standards requirement. Autosized flow
    #   limits and unsupported schedule representations are not resolved by this check.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_outdoor_air_control_consistency(category, name_only: false)
      controls_check(__method__, 'Outdoor Air Control Consistency', category,
                     'Review outdoor-air flow limits, coincident minimum and maximum fraction schedules, and economizer temperature limits.', name_only) do |result|
        @model.getControllerOutdoorAirs.sort.each do |controller|
          minimum = controller.minimumOutdoorAirFlowRate
          maximum = controller.maximumOutdoorAirFlowRate
          if minimum.is_initialized && maximum.is_initialized
            if minimum.get > maximum.get
              controls_flag(result, controller, :error, 'The minimum outdoor-air flow exceeds the maximum outdoor-air flow.',
                            actual: minimum.get, expected: maximum.get,
                            fix: 'Correct the explicit minimum and maximum outdoor-air flow rates using the intended system design.')
            end
          else
            controls_flag(result, controller, :info, 'The minimum and maximum outdoor-air flow rates cannot both be compared before sizing.',
                          fix: 'Review the autosized or unspecified outdoor-air flow rates after sizing, together with the intended ventilation design.')
          end
          min_schedule = controller.minimumFractionofOutdoorAirSchedule
          max_schedule = controller.maximumFractionofOutdoorAirSchedule
          if min_schedule.is_initialized && max_schedule.is_initialized
            samples = controls_schedule_samples([min_schedule.get, max_schedule.get], result)
            if samples&.any? { |min_value, max_value| min_value > max_value }
              controls_flag(result, controller, :error, 'The minimum outdoor-air fraction schedule exceeds the maximum fraction schedule at an assessed time.',
                            fix: 'Correct the coincident minimum and maximum outdoor-air fraction schedules while preserving the intended ventilation and economizer operation.')
            end
          end
          next if controller.getEconomizerControlType == 'NoEconomizer'

          low = controller.getEconomizerMinimumLimitDryBulbTemperature
          high = controller.getEconomizerMaximumLimitDryBulbTemperature
          next unless low.is_initialized && high.is_initialized && low.get > high.get

          controls_flag(result, controller, :error, 'The economizer minimum dry-bulb limit exceeds its maximum dry-bulb limit.',
                        actual: low.get, expected: high.get,
                        fix: 'Correct the economizer minimum and maximum outdoor dry-bulb limits for the intended control strategy.')
        end
      end
    end

    # @api private
    def self.ventilation_air_loops
      paths = @model.getAirLoopHVACs.sort.filter_map do |air_loop|
        system = air_loop.airLoopHVACOutdoorAirSystem
        [air_loop, system.get.getControllerOutdoorAir] if system.is_initialized
      end
      paths + @model.getAirLoopHVACDedicatedOutdoorAirSystems.sort.map { |system| [system, system.airLoopHVACOutdoorAirSystem.getControllerOutdoorAir] }
    end

    # @api private
    def self.ventilation_flow(object, explicit, autosized)
      value = object.public_send(explicit)
      sql = @model.sqlFile
      value = object.public_send(autosized) if value.empty? && sql.is_initialized && sql.get.connectionOpen
      value.get if value.is_initialized
    end

    # @api private
    def self.ventilation_minimum_oa(air_loop, controller, result)
      flow = ventilation_flow(controller, :minimumOutdoorAirFlowRate, :autosizedMinimumOutdoorAirFlowRate)
      if flow.nil?
        controls_flag(result, air_loop, :info, 'Minimum outdoor airflow is unavailable before sizing; this assessment was not completed.')
      elsif !flow.finite? || flow < 0
        controls_flag(result, controller, :error, 'Minimum outdoor airflow must be finite and nonnegative.', actual: flow)
        flow = nil
      end
      flow
    end

    # @api private
    def self.ventilation_fraction_schedule(schedule, result, cache)
      key = schedule.handle.to_s
      return cache[key] if cache.key?(key)

      cache[key] = nil
      samples = controls_schedule_samples([schedule], result)
      return nil if samples.nil?

      values = samples.flatten
      if values.any? { |value| !value.finite? || value < 0 || value > 1 }
        controls_flag(result, schedule, :error, 'Ventilation/infiltration schedule values must be finite fractions between 0 and 1.')
        return nil
      end
      controls_flag(result, schedule, :warning, 'Ventilation/infiltration availability schedule is zero throughout the assessed annual profiles.') if values.max.zero?
      cache[key] = values
    end

    # @api private
    def self.ventilation_requirement_climate(air_loop, standard, kind, result)
      if air_loop.to_AirLoopHVAC.empty?
        controls_flag(result, air_loop, :info, 'Native dedicated-OA-system configuration was reviewed, but the air-loop standards predicate does not support its requirement assessment.', standard: standard.template)
        return nil
      end
      predicate = kind == :dcv ? :air_loop_hvac_demand_control_ventilation_required? : :air_loop_hvac_energy_recovery_ventilator_required?
      limits = kind == :dcv ? :air_loop_hvac_demand_control_ventilation_limits : :air_loop_hvac_energy_recovery_ventilator_flow_limit
      if standard.method(predicate).owner == Standard && standard.method(limits).owner == Standard
        controls_flag(result, air_loop, :info, "#{standard.template} has no implemented #{kind.upcase} applicability rule; requirement was not assessed.", standard: standard.template)
        return nil
      end
      zones = @model.climateZones
      if zones.empty? || zones.get.climateZones.empty?
        controls_flag(result, air_loop, :info, 'Model climate zone is missing; standards applicability was not assessed.', standard: standard.template)
        return nil
      end
      climate = OpenstudioStandards::Weather.model_get_climate_zone(@model)
      if climate.empty? || (standard.template.include?('90.1') && !climate.start_with?('ASHRAE'))
        controls_flag(result, air_loop, :info, 'Model climate zone is incompatible with the selected standards rule; applicability was not assessed.', standard: standard.template)
        return nil
      end
      climate
    end

    # @api private
    def self.ventilation_target_rates(space_type, standard)
      rates = OpenstudioStandards::Ventilation.space_type_get_typical_ventilation_rates(space_type, template: standard.template)
      return rates if !rates.nil? || space_type.additionalProperties.hasFeature('ventilation_space_type')

      data = standard.space_type_get_standards_data(space_type)
      keys = ['ventilation_per_person', 'ventilation_per_area', 'ventilation_air_changes']
      return nil if data.nil? || keys.any? { |key| data[key].nil? }

      { per_person: data[keys[0]], per_area: data[keys[1]], air_changes: data[keys[2]], source: "#{standard.template} space-type assumptions" }
    end

    # @api private
    def self.ventilation_infiltration_reference(reference)
      keys = [:method, :airtightness_value, :pressure, :area_basis]
      unless reference.is_a?(Hash) && (keys - reference.keys).empty? && (reference.keys - keys).empty? &&
             ['nist', 'prototype'].include?(reference[:method]) && ['4-sided', '5-sided', '6-sided'].include?(reference[:area_basis])
        raise ArgumentError, 'Reference must specify method (nist/prototype), airtightness_value, pressure, and area_basis (4-/5-/6-sided), with no unknown keys.'
      end

      controls_validate_number!('airtightness_value', reference[:airtightness_value])
      controls_validate_number!('pressure', reference[:pressure])
      raise ArgumentError, 'Reference pressure must be positive.' unless reference[:pressure] > 0

      rate = reference[:airtightness_value] / 3600.0
      if reference[:method] == 'nist'
        OpenstudioStandards::Infiltration.adjust_infiltration_to_new_pressure(rate, initial_pressure: reference[:pressure], final_pressure: 4.0)
      else
        OpenstudioStandards::Infiltration.adjust_infiltration_to_prototype_building_conditions(rate, initial_pressure: reference[:pressure])
      end
    end

    # @api private
    def self.ventilation_infiltration_area(space, basis)
      space.surfaces.sum do |surface|
        next 0.0 unless ['Outdoors', 'Ground'].include?(surface.outsideBoundaryCondition)
        next 0.0 if basis == '4-sided' && surface.surfaceType != 'Wall'
        next 0.0 if basis == '5-sided' && surface.surfaceType == 'Floor'

        surface.grossArea
      end
    end

    # @api private
    def self.ventilation_design_day_humidity(day)
      case day.humidityConditionType
      when 'HumidityRatio'
        value = day.humidityRatioAtMaximumDryBulb
        return value.get if value.is_initialized && value.get.finite? && value.get >= 0
      when 'Dewpoint'
        value = day.wetBulbOrDewPointAtMaximumDryBulb
        if value.is_initialized && value.get <= day.maximumDryBulbTemperature
          state = OpenStudio::AirState.fromDryBulbDewPointPressure(day.maximumDryBulbTemperature, value.get, day.barometricPressure)
          return state.get.humidityRatio if state.is_initialized
        end
      when 'Wetbulb'
        value = day.wetBulbOrDewPointAtMaximumDryBulb
        return nil if value.empty? || value.get > day.maximumDryBulbTemperature

        # The SDK exposes RH/dewpoint constructors, but no wet-bulb constructor. Invert
        # its own wet-bulb calculation; RH is in percent, not a fraction.
        lower = 0.0001
        upper = 100.0
        low_state = OpenStudio::AirState.fromDryBulbRelativeHumidityPressure(day.maximumDryBulbTemperature, lower, day.barometricPressure)
        return nil if low_state.empty? || value.get < low_state.get.wetbulb

        state = nil
        35.times do
          middle = (lower + upper) / 2.0
          state = OpenStudio::AirState.fromDryBulbRelativeHumidityPressure(day.maximumDryBulbTemperature, middle, day.barometricPressure)
          return nil if state.empty?

          if state.get.wetbulb < value.get
            lower = middle
          else
            upper = middle
          end
        end
        return state.get.humidityRatio
      end
      nil
    end
  end
end
