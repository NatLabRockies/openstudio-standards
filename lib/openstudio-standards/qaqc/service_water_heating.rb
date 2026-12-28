# Module to apply QAQC checks to a model
module OpenstudioStandards
  module QAQC
    # @!group Service Water Heating

    # Review fixture paths, heater connections, and required mixed-heater controls.
    # @note No standard applies. Standalone fixtures, storage tanks, and heat-pump
    #   tanks can be intentional; a connection alone does not establish performance.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_service_water_connectivity(category, name_only: false)
      controls_check(__method__, 'Service Water Connectivity', category,
                     'Review fixture supply paths, disconnected water heaters, and required heater setpoint schedules.', name_only) do |result|
        @model.getWaterUseEquipments.sort.each do |fixture|
          next if fixture.waterUseEquipmentDefinition.peakFlowRate <= 0
          next if fixture.waterUseEquipmentDefinition.targetTemperatureSchedule.empty?

          connection = fixture.waterUseConnections
          if connection.empty?
            controls_flag(result, fixture, :info, 'This fixture has a target temperature but no water-use connection; its standalone hot-water supply defaults to cold water unless otherwise represented.',
                          fix: 'Connect the intended hot-water supply, or verify that the standalone fixture and its cold-water-only supply are intentional.')
          elsif connection.get.plantLoop.empty? && connection.get.hotWaterSupplyTemperatureSchedule.empty?
            controls_flag(result, fixture, :info, 'The fixture connection has neither a plant loop nor a hot-water supply schedule; its hot-water supply defaults to cold water.',
                          fix: 'Connect the intended plant loop or assign the standalone connection hot-water supply schedule; retain the cold-water default when intentional.')
          end
        end
        heat_pump_tanks = service_water_heat_pump_tanks
        (@model.getWaterHeaterMixeds + @model.getWaterHeaterStratifieds).sort.each do |heater|
          if heater.to_WaterHeaterMixed.is_initialized && heater.to_WaterHeaterMixed.get.setpointTemperatureSchedule.empty?
            controls_flag(result, heater, :warning, 'The mixed water heater has no setpoint temperature schedule.',
                          fix: 'Assign the intended water-heater setpoint temperature schedule, including for a storage tank or heat-pump tank.')
          end
          if heater.sourceSidePlantLoop.is_initialized && heater.sourceSideFlowControlMode == 'IndirectHeatAlternateSetpoint' &&
             heater.indirectAlternateSetpointTemperatureSchedule.empty?
            controls_flag(result, heater, :warning, 'The connected indirect heater uses alternate-setpoint control but has no alternate setpoint schedule.',
                          fix: 'Assign the intended indirect alternate setpoint schedule, or select the intended source-side flow control mode.')
          end
          next if heater.useSidePlantLoop.is_initialized || heater.sourceSidePlantLoop.is_initialized ||
                  heat_pump_tanks.include?(heater.handle.to_s)
          next if heater.peakUseFlowRate.is_initialized && heater.peakUseFlowRate.get > 0

          controls_flag(result, heater, :info, 'This water heater has no plant connection or standalone draw and is not an identified heat-pump tank.',
                        fix: 'Connect the heater to its intended water system or configure its standalone draw; retain or remove it according to its intended use.')
        end
      end
    end

    # Review explicitly modeled mixed and stratified water-heater inputs.
    # @note No standard applies. Zero heater capacity can represent storage or
    #   heat-pump tanks; autosized capacities are not evaluated.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_water_heater_inputs(category, name_only: false)
      controls_check(__method__, 'Water Heater Input Consistency', category,
                     'Review mixed and stratified heater capacities, thermal efficiency, deadbands, and setpoints against temperature limits.', name_only) do |result|
        (@model.getWaterHeaterMixeds + @model.getWaterHeaterStratifieds).sort.each do |heater|
          mixed = heater.to_WaterHeaterMixed
          if mixed.is_initialized
            heater = mixed.get
            capacities = [['Maximum heater capacity', service_water_value(heater.heaterMaximumCapacity), true]]
            if heater.heaterControlType == 'Modulate'
              capacities << ['Minimum heater capacity', service_water_value(heater.heaterMinimumCapacity), false]
            end
            controls = [['Heater', service_water_value(heater.setpointTemperatureSchedule), heater.deadbandTemperatureDifference]]
            limit = service_water_value(heater.maximumTemperatureLimit)
            efficiency = service_water_value(heater.heaterThermalEfficiency)
            if capacities.size == 2 && capacities.all? { |_, value, _| !value.nil? } && capacities[1][1] > capacities[0][1]
              controls_flag(result, heater, :error, 'The minimum modulating heater capacity exceeds the maximum heater capacity.',
                            actual: capacities[1][1], expected: capacities[0][1],
                            fix: 'Correct the modulating heater minimum and maximum capacities, or select the intended heater control type.')
            end
          else
            heater = heater.to_WaterHeaterStratified.get
            capacities = [['Heater 1 capacity', service_water_value(heater.heater1Capacity), true],
                          ['Heater 2 capacity', heater.heater2Capacity, false]]
            controls = [['Heater 1', heater.heater1SetpointTemperatureSchedule, heater.heater1DeadbandTemperatureDifference],
                        ['Heater 2', heater.heater2SetpointTemperatureSchedule, heater.heater2DeadbandTemperatureDifference]]
            limit = heater.maximumTemperatureLimit
            efficiency = heater.heaterThermalEfficiency
          end
          if heater.sourceSidePlantLoop.is_initialized && heater.sourceSideFlowControlMode == 'IndirectHeatAlternateSetpoint' &&
             heater.indirectAlternateSetpointTemperatureSchedule.is_initialized
            controls << ['Indirect heater', heater.indirectAlternateSetpointTemperatureSchedule.get, nil]
          end
          capacities.each do |label, value, report_missing|
            if value.nil?
              next unless report_missing

              controls_flag(result, heater, :info, "#{label} is autosized or unspecified and was not assessed.",
                            fix: 'Review the final sized capacity or the intended default after sizing; retain zero capacity for intentional storage or externally heated tanks.')
            elsif !value.finite? || value < 0
              controls_flag(result, heater, :error, "#{label} must be finite and nonnegative.",
                            actual: value, fix: 'Correct the explicit heater capacity; zero is permitted for an intentional storage or externally heated tank.')
            end
          end
          if efficiency.nil? || !efficiency.finite? || efficiency <= 0
            controls_flag(result, heater, :error, 'The heater thermal efficiency is missing or is not a positive finite value.',
                          actual: efficiency, fix: 'Enter the positive thermal efficiency appropriate to this water-heater model and fuel.')
          elsif efficiency > 1
            controls_flag(result, heater, :warning, 'The heater thermal efficiency exceeds 1.0; confirm the efficiency basis and equipment representation.',
                          actual: efficiency, fix: 'Verify the efficiency basis and heater model; retain a value above 1 only when justified by the equipment and fuel rating basis.')
          end
          controls.each do |label, schedule, deadband|
            if !deadband.nil? && (!deadband.finite? || deadband < 0)
              controls_flag(result, heater, :error, "#{label} deadband must be finite and nonnegative.",
                            actual: deadband, fix: 'Correct the heater deadband temperature difference to the intended nonnegative value.')
            end
            next if schedule.nil? || limit.nil?

            samples = controls_schedule_samples([schedule], result)
            next if samples.nil?

            if !limit.finite? || samples.any? { |values| !values.first.finite? }
              controls_flag(result, heater, :error, "#{label} setpoint or maximum temperature limit is not finite.",
                            fix: 'Correct the nonfinite setpoint schedule or maximum temperature limit before assessing heater controls.')
            elsif (maximum = samples.map(&:first).max) > limit
              controls_flag(result, heater, :warning, "#{label} setpoint reaches #{maximum.round(2)} C, above the maximum temperature limit of #{limit.round(2)} C.",
                            actual: maximum, expected: limit,
                            fix: 'Coordinate the heater setpoint schedule and maximum temperature limit, preserving the intended safety and operating controls.')
            end
          end
        end
      end
    end

    # Compare coincident fixture targets with explicit standalone supply schedules
    # or the setpoints of an otherwise uncomplicated plant water-heater supply.
    # @note No standard applies. Plant setpoints are not actual supply temperatures;
    #   indirect heating, heat-pump tanks, other sources, and unsupported schedules
    #   are explicitly unassessed. Annual schedule samples exclude special days.
    # @param category [String] reporting category
    # @param tolerance [Numeric] allowed temperature difference in C (default 1 C)
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_fixture_supply_temperatures(category, tolerance: 1.0, name_only: false)
      controls_check(__method__, 'Fixture and Supply Temperature Inputs', category,
                     'Compare coincident fixture targets and supply temperatures or heater setpoints while water is scheduled to flow.', name_only) do |result|
        controls_validate_number!('tolerance', tolerance)
        heat_pump_tanks = service_water_heat_pump_tanks
        @model.getWaterUseEquipments.sort.each do |fixture|
          definition = fixture.waterUseEquipmentDefinition
          target = definition.targetTemperatureSchedule
          next if definition.peakFlowRate <= 0 || target.empty?

          connection = fixture.waterUseConnections
          if connection.empty?
            controls_flag(result, fixture, :info, 'The standalone fixture supply temperatures are not represented by water-use connection schedules; the target was not compared with supply.',
                          fix: 'Review the fixture target against its actual standalone hot- and cold-water sources, or connect it to the intended water-use system.')
            next
          end
          connection = connection.get
          plant = connection.plantLoop
          hot = connection.hotWaterSupplyTemperatureSchedule
          cold = connection.coldWaterSupplyTemperatureSchedule
          if plant.empty?
            if hot.empty? || cold.empty? || connection.drainWaterHeatExchangerType != 'None'
              controls_flag(result, fixture, :info, 'Standalone supply schedules or drain-water heat recovery do not establish both fixture inlet temperatures; the target was not compared with supply.',
                            fix: 'Review the target against actual hot and cold inlet temperatures, water mains, and any drain-water heat recovery; use simulated mixed-water results where available.')
              next
            end
            supplies = [hot.get, cold.get]
            source = :standalone
          else
            supplies = service_water_plant_setpoints(plant.get, heat_pump_tanks)
            if supplies.nil? || supplies.empty?
              controls_flag(result, fixture, :info, 'Plant supply temperature cannot be inferred from the supported direct heater setpoints; the fixture target was not compared with supply.',
                            fix: 'Review the complete plant, indirect or alternative heat sources, mixing, and operating temperatures; compare the simulated fixture temperature with its target.')
              next
            end
            source = :plant
          end
          flow = fixture.flowRateFractionSchedule
          schedules = [target.get] + supplies
          schedules << flow.get if flow.is_initialized
          samples = controls_schedule_samples(schedules, result)
          next if samples.nil?

          if samples.any? { |values| values.any? { |value| !value.finite? } || (flow.is_initialized && values.last < 0) }
            controls_flag(result, fixture, :info, 'A fixture temperature or flow schedule contains nonfinite values or a negative flow fraction; the target was not compared with supply.',
                          fix: 'Correct invalid temperature or flow schedule values, then compare the coincident fixture target and inlet temperatures.')
            next
          end
          active = samples.select { |values| flow.empty? || values.last > 0 }
          next if active.empty?

          if source == :standalone
            excess = active.map { |values| [values[0] - [values[1], values[2]].max, [values[1], values[2]].min - values[0]].max }.max
            next unless excess > tolerance

            controls_flag(result, fixture, :warning, "During scheduled flow, the fixture target is up to #{excess.round(2)} C outside the range of its hot and cold supply schedules.",
                          actual: excess, expected: tolerance,
                          fix: 'Coordinate the fixture target and both inlet-temperature schedules, allowing for intentional mixing and the required delivered temperature.')
          else
            excess = active.map { |values| values[0] - values[1, supplies.size].max }.max
            next unless excess > tolerance

            controls_flag(result, fixture, :warning, "During scheduled flow, the fixture target is up to #{excess.round(2)} C above every direct water-heater setpoint; actual plant supply may differ.",
                          actual: excess, expected: tolerance,
                          fix: 'Review coincident fixture targets, all heater controls, mixing, and actual supply temperatures before changing the setpoint or target.')
          end
        end
      end
    end

    # Compare simulated mixed fixture water with the simulated target during flow.
    # @note No standard applies. Zone-timestep averages can hide shorter excursions;
    #   reported hours count full timesteps with nonzero average water flow.
    # @param category [String] reporting category
    # @param tolerance [Numeric] allowed absolute temperature difference in C (default 1 C)
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_simulated_fixture_temperatures(category, tolerance: 1.0, name_only: false)
      controls_check(__method__, 'Simulated Fixture Temperature', category,
                     'Compare simulated mixed-water and target temperatures during water use in each weather-run period.', name_only) do |result|
        controls_validate_number!('tolerance', tolerance)
        periods = @sql.availableEnvPeriods.select do |period|
          type = @sql.environmentType(period)
          type.is_initialized && type.get == OpenStudio::EnvironmentType.new('WeatherRunPeriod')
        end
        if periods.empty?
          simulation_flag(result, :info, 'Weather-run results are unavailable; simulated fixture temperatures were not assessed.',
                          fix: 'Connect simulation results for the intended weather-run period, or assess an intentional sizing-only simulation separately.')
          next
        end
        variables = ['Water Use Equipment Mixed Water Temperature', 'Water Use Equipment Target Water Temperature',
                     'Water Use Equipment Total Mass Flow Rate']
        @model.getWaterUseEquipments.sort.each do |fixture|
          periods.each do |period|
            flow = operation_sql_series(period, variables.last, fixture.nameString)
            if flow.nil?
              controls_flag(result, fixture, :info, "Fixture flow results are unavailable in #{period}; simulated temperatures were not assessed.",
                            fix: 'Call prepare_simulation_outputs before simulation, rerun the model, and connect matching SQL with fixture mixed temperature, target temperature, and total mass flow at timestep frequency.')
              next
            end
            unless !flow[:times].empty? && flow[:times].size == flow[:values].size &&
                   flow[:times].size == flow[:durations].size && flow[:values].all?(&:finite?) &&
                   flow[:durations].all? { |duration| duration.finite? && duration > 0 } && flow[:values].all? { |value| value >= 0 }
              controls_flag(result, fixture, :info, "Fixture flow or timestep results are invalid in #{period}; simulated temperatures were not assessed.",
                            fix: 'Investigate the invalid simulation output and rerun before interpreting fixture temperatures; do not treat invalid values as zero flow.')
              next
            end
            next unless flow[:values].any?(&:positive?)

            temperatures = variables.first(2).map { |variable| operation_sql_series(period, variable, fixture.nameString) }
            if temperatures.any?(&:nil?)
              controls_flag(result, fixture, :info, "Fixture temperature results are unavailable in #{period}; simulated temperatures were not assessed.",
                            fix: 'Call prepare_simulation_outputs before simulation, rerun the model, and connect matching SQL with fixture mixed temperature, target temperature, and total mass flow at timestep frequency.')
              next
            end
            series = temperatures + [flow]
            times = series.first[:times]
            unless series.all? { |item| item[:times] == times && item[:values].size == times.size && item[:durations] == series.first[:durations] && item[:durations].size == times.size }
              controls_flag(result, fixture, :info, "Fixture temperature and flow timestamps do not align in #{period}; simulated temperatures were not assessed.",
                            fix: 'Use fixture temperature and flow outputs from the same simulation, weather-run period, and reporting frequency.')
              next
            end
            unless !times.empty? && series.all? { |item| item[:values].all?(&:finite?) && item[:durations].all? { |duration| duration.finite? && duration > 0 } } &&
                   series.last[:values].all? { |value| value >= 0 }
              controls_flag(result, fixture, :info, "Fixture temperature, flow, or timestep results are invalid in #{period}; simulated temperatures were not assessed.",
                            fix: 'Investigate the invalid simulation output and rerun before interpreting fixture temperatures; do not treat invalid values as zero flow.')
              next
            end
            mixed, target, flow = series.map { |item| item[:values] }
            differences = times.each_index.select { |index| flow[index] > 0 && (mixed[index] - target[index]).abs > tolerance }
            next if differences.empty?

            hours = differences.sum { |index| series.first[:durations][index] }
            low = differences.map { |index| mixed[index] - target[index] }.min
            high = differences.map { |index| mixed[index] - target[index] }.max
            controls_flag(result, fixture, :warning, "In #{period}, mixed water differs from its target by more than #{tolerance} C for #{hours.round(2)} timestep-hours with nonzero average flow; mixed minus target ranges from #{low.round(2)} to #{high.round(2)} C.",
                          actual: [low, high], expected: [-tolerance, tolerance],
                          fix: 'Review the fixture target, inlet temperatures, mixing, heater and plant controls, and coincident flow at the affected times; correct unintended temperature shortfalls or excesses.')
          end
        end
      end
    end

    # @api private
    def self.service_water_value(value)
      return value unless value.respond_to?(:is_initialized)

      value.is_initialized ? value.get : nil
    end
    private_class_method :service_water_value

    # @api private
    def self.service_water_heat_pump_tanks
      (@model.getWaterHeaterHeatPumps + @model.getWaterHeaterHeatPumpWrappedCondensers).map { |heat_pump| heat_pump.tank.handle.to_s }
    end
    private_class_method :service_water_heat_pump_tanks

    # @api private
    def self.service_water_plant_setpoints(plant, heat_pump_tanks)
      components = plant.supplyComponents.reject do |component|
        component.iddObjectType.valueName.match?(/\AOS_(Node|Connector_|Pipe_|Pump_|HeaderedPumps_)/)
      end
      return nil if components.empty?

      schedules = []
      components.each do |component|
        mixed = component.to_WaterHeaterMixed
        stratified = component.to_WaterHeaterStratified
        return nil if mixed.empty? && stratified.empty?

        heater = mixed.is_initialized ? mixed.get : stratified.get
        return nil if heat_pump_tanks.include?(heater.handle.to_s) || heater.sourceSidePlantLoop.is_initialized

        if mixed.is_initialized
          schedule = service_water_value(heater.setpointTemperatureSchedule)
          return nil if schedule.nil? || service_water_value(heater.heaterMaximumCapacity) == 0

          schedules << schedule
        else
          return nil if service_water_value(heater.heater1Capacity) == 0 && heater.heater2Capacity == 0

          schedules.push(heater.heater1SetpointTemperatureSchedule, heater.heater2SetpointTemperatureSchedule)
        end
      end
      schedules
    end
    private_class_method :service_water_plant_setpoints

    # Checks the hot water use in a model for typical values
    #
    # @note This check raises :warning severity flags, since hot water consumption outside the
    #   expected range is a reasonableness signal rather than a direct standards violation.
    # @standards_reference 2011 ASHRAE Handbook - HVAC Applications, Chapter 50, Table 7: Service
    #   Water Heating Loads for Various Types of Buildings (ICC IECC 2015, Table R405.5.2(1) for
    #   residential)
    # @param category [String] category to bin this check into
    # @param target_standard [String] standard template, e.g. '90.1-2013'; see the 2011 ASHRAE
    #   Handbook - HVAC Applications, Table 7 Section 50.14 (or ICC IECC 2015 Table R405.5.2(1)
    #   for residential) for the typical consumption values this check uses
    # @param min_pass_pct [Double] threshold for throwing an error for percent difference
    # @param max_pass_pct [Double] threshold for throwing an error for percent difference
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_service_hot_water(category, target_standard, min_pass_pct: 0.25, max_pass_pct: 0.25, name_only: false)
      # @todo could expose meal turnover and people per unit for res and hotel into arguments

      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Domestic Hot Water'
      result.category = category
      if target_standard == 'ICC IECC 2015'
        result.description = 'Check service water heating consumption against Table R405.5.2(1) in ICC IECC 2015 Residential Provisions.'
      else
        result.description = 'Check against the 2011 ASHRAE Handbook - HVAC Applications, Table 7, Section 50.14.'
      end

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      std = Standard.build(target_standard)
      check_method = 'check_service_hot_water'

      begin
        # loop through water_use_equipment
        service_water_consumption_daily_avg_gal = 0.0
        @model.getWaterUseEquipments.each do |water_use_equipment|
          # get peak flow rate from def
          peak_flow_rate_si = water_use_equipment.waterUseEquipmentDefinition.peakFlowRate
          source_units = 'm^3/s'
          target_units = 'gal/min'
          peak_flow_rate_ip = OpenStudio.convert(peak_flow_rate_si, source_units, target_units).get

          # get value from flow rate schedule
          if water_use_equipment.flowRateFractionSchedule.is_initialized
            # get annual equiv for model schedule
            schedule_inst = water_use_equipment.flowRateFractionSchedule.get
            annual_equiv_flow_rate = OpenstudioStandards::Schedules.schedule_get_equivalent_full_load_hours(schedule_inst)
            if annual_equiv_flow_rate.nil?
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{schedule_inst.name} is not a ScheduleRuleset or ScheduleConstant; annual equivalent full-load hours could not be calculated.",
                object_type: 'Schedule',
                object_name: schedule_inst.name.to_s,
                check_method: check_method
              )
              next
            end
          else
            # issue flag
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "#{water_use_equipment.name} has no schedule; hot-water consumption could not be determined.",
              object_type: 'WaterUseEquipment',
              object_name: water_use_equipment.name.to_s,
              check_method: check_method
            )
            next
          end

          # add to global service water consumpiton value
          service_water_consumption_daily_avg_gal += 60.0 * peak_flow_rate_ip * annual_equiv_flow_rate / 365.0
        end

        if target_standard == 'ICC IECC 2015'

          num_people = 0.0
          @model.getSpaceTypes.each do |space_type|
            next if !space_type.standardsSpaceType.is_initialized
            next if space_type.standardsSpaceType.get != 'Apartment' # currently only supports midrise apt space type

            space_type_floor_area = space_type.floorArea
            space_type_num_people = space_type.getNumberOfPeople(space_type_floor_area)
            num_people += space_type_num_people
          end

          # lookup target gal/day for the building
          bedrooms_per_unit = 2.0 # assumption
          num_units = num_people / 2.5 # Avg 2.5 units per person.
          target_consumption = std.model_find_icc_iecc_2015_hot_water_demand(@model, num_units, bedrooms_per_unit)
        else
          # only other path for now is 90.1-2013

          # get building type
          building_type = ''
          if @model.getBuilding.standardsBuildingType.is_initialized
            building_type = @model.getBuilding.standardsBuildingType.get
          end

          # lookup data from standards
          ashrae_hot_water_demand = std.model_find_ashrae_hot_water_demand(@model)

          # building type specific logic for water consumption
          # todo - update test to exercise various building types
          if ashrae_hot_water_demand.empty?
            # do nothing
          else

            if building_type == 'FullServiceRestaurant'
              num_people_hours = 0.0
              @model.getSpaceTypes.each do |space_type|
                next if !space_type.standardsSpaceType.is_initialized
                next if space_type.standardsSpaceType.get != 'Dining'

                space_type_floor_area = space_type.floorArea

                space_type_num_people_hours = 0.0
                # loop through peole instances
                space_type.peoples.each do |inst|
                  inst_num_people = inst.getNumberOfPeople(space_type_floor_area)
                  inst_schedule = inst.numberofPeopleSchedule.get # sim will fail prior to this if doesn't have it
                  annual_equivalent_people = OpenstudioStandards::Schedules.schedule_get_equivalent_full_load_hours(inst_schedule)
                  if annual_equivalent_people.nil?
                    result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                      severity: :warning,
                      message: "#{inst_schedule.name} is not a ScheduleRuleset or ScheduleConstant; annual equivalent full-load hours could not be calculated.",
                      object_type: 'Schedule',
                      object_name: inst_schedule.name.to_s,
                      check_method: check_method
                    )
                    annual_equivalent_people = 0.0
                  end
                  inst_num_people_hours = annual_equivalent_people * inst_num_people
                  space_type_num_people_hours += inst_num_people_hours
                end

                num_people_hours += space_type_num_people_hours
              end
              num_meals = num_people_hours / 365.0 * 1.5 # 90 minute meal
              target_consumption = num_meals * ashrae_hot_water_demand.first[:avg_day_unit]

            elsif ['LargeHotel', 'SmallHotel'].include? building_type
              num_people = 0.0
              @model.getSpaceTypes.each do |space_type|
                next if !space_type.standardsSpaceType.is_initialized
                next if space_type.standardsSpaceType.get != 'GuestRoom'

                space_type_floor_area = space_type.floorArea
                space_type_num_people = space_type.getNumberOfPeople(space_type_floor_area)
                num_people += space_type_num_people
              end

              # find best fit from returned results
              num_units = num_people / 2.0 # 2 people per room design load, not typical occupancy
              avg_day_unit = nil
              fit = nil
              ashrae_hot_water_demand.each do |block|
                if fit.nil?
                  avg_day_unit = block[:avg_day_unit]
                  fit = (avg_day_unit - block[:block]).abs
                elsif (avg_day_unit - block[:block]).abs - fit
                  avg_day_unit = block[:avg_day_unit]
                  fit = (avg_day_unit - block[:block]).abs
                end
              end
              target_consumption = num_units * avg_day_unit

            elsif building_type == 'MidriseApartment'
              num_people = 0.0
              @model.getSpaceTypes.each do |space_type|
                next if !space_type.standardsSpaceType.is_initialized
                next if space_type.standardsSpaceType.get != 'Apartment'

                space_type_floor_area = space_type.floorArea
                space_type_num_people = space_type.getNumberOfPeople(space_type_floor_area)
                num_people += space_type_num_people
              end

              # find best fit from returned results
              num_units = num_people / 2.5 # Avg 2.5 units per person.
              avg_day_unit = nil
              fit = nil
              ashrae_hot_water_demand.each do |block|
                if fit.nil?
                  avg_day_unit = block[:avg_day_unit]
                  fit = (avg_day_unit - block[:block]).abs
                elsif (avg_day_unit - block[:block]).abs - fit
                  avg_day_unit = block[:avg_day_unit]
                  fit = (avg_day_unit - block[:block]).abs
                end
              end
              target_consumption = num_units * avg_day_unit

            elsif ['Office', 'LargeOffice', 'MediumOffice', 'SmallOffice'].include? building_type
              num_people = @model.getBuilding.numberOfPeople
              target_consumption = num_people * ashrae_hot_water_demand.first[:avg_day_unit]
            elsif ['PrimarySchool', 'SecondarySchool'].include? building_type
              num_people = 0.0
              @model.getSpaceTypes.each do |space_type|
                next if !space_type.standardsSpaceType.is_initialized
                next if space_type.standardsSpaceType.get != 'Classroom'

                space_type_floor_area = space_type.floorArea
                space_type_num_people = space_type.getNumberOfPeople(space_type_floor_area)
                num_people += space_type_num_people
              end
              target_consumption = num_people * ashrae_hot_water_demand.first[:avg_day_unit]
            elsif building_type == 'QuickServiceRestaurant'
              num_people_hours = 0.0
              @model.getSpaceTypes.each do |space_type|
                next if !space_type.standardsSpaceType.is_initialized
                next if space_type.standardsSpaceType.get != 'Dining'

                space_type_floor_area = space_type.floorArea

                space_type_num_people_hours = 0.0
                # loop through peole instances
                space_type.peoples.each do |inst|
                  inst_num_people = inst.getNumberOfPeople(space_type_floor_area)
                  inst_schedule = inst.numberofPeopleSchedule.get # sim will fail prior to this if doesn't have it
                  annual_equivalent_people = OpenstudioStandards::Schedules.schedule_get_equivalent_full_load_hours(inst_schedule)
                  if annual_equivalent_people.nil?
                    result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                      severity: :warning,
                      message: "#{inst_schedule.name} is not a ScheduleRuleset or ScheduleConstant; annual equivalent full-load hours could not be calculated.",
                      object_type: 'Schedule',
                      object_name: inst_schedule.name.to_s,
                      check_method: check_method
                    )
                    annual_equivalent_people = 0.0
                  end
                  inst_num_people_hours = annual_equivalent_people * inst_num_people
                  space_type_num_people_hours += inst_num_people_hours
                end

                num_people_hours += space_type_num_people_hours
              end
              num_meals = num_people_hours / 365.0 * 0.5 # 30 minute leal
              # todo - add logic to address drive through traffic
              target_consumption = num_meals * ashrae_hot_water_demand.first[:avg_day_unit]

            else
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "No rule-of-thumb values are available for #{building_type}. Hot water consumption was not checked.",
                object_type: 'Building',
                object_name: building_type,
                check_method: check_method
              )
            end
          end
        end

        # check actual against target
        if service_water_consumption_daily_avg_gal < target_consumption * (1.0 - min_pass_pct)
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :warning,
            message: "An annual average of #{service_water_consumption_daily_avg_gal.round} gallons per day of hot water is more than #{min_pass_pct * 100} % below the typical value of #{target_consumption.round} gallons per day.",
            object_type: 'Building',
            object_name: @model.getBuilding.name.to_s,
            check_method: check_method,
            standard: target_standard,
            actual_value: service_water_consumption_daily_avg_gal,
            expected_value: target_consumption
          )
        elsif service_water_consumption_daily_avg_gal > target_consumption * (1.0 + max_pass_pct)
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :warning,
            message: "An annual average of #{service_water_consumption_daily_avg_gal.round} gallons per day of hot water is more than #{max_pass_pct * 100} % above the typical value of #{target_consumption.round} gallons per day.",
            object_type: 'Building',
            object_name: @model.getBuilding.name.to_s,
            check_method: check_method,
            standard: target_standard,
            actual_value: service_water_consumption_daily_avg_gal,
            expected_value: target_consumption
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
  end
end
