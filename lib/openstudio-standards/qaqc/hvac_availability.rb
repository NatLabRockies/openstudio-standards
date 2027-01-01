module OpenstudioStandards
  module QAQC
    # Screen serving equipment availability against occupancy.
    # @note No standard applies. Availability-manager overrides may supersede these schedules.
    # @param category [String] reporting category
    # @param minimum_hours [Numeric] mismatch duration required before reporting
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_equipment_availability(category, minimum_hours: 1.0, name_only: false)
      controls_check(__method__, 'Equipment Availability Coordination', category,
                     'Screen occupied periods against air-loop, zone-equipment, and mapped plant availability schedules; distinguish schedule conflicts from actual equipment operation.', name_only) do |result|
        controls_validate_number!('minimum_hours', minimum_hours)
        context = operation_context(result)
        operation_availability_targets(result).each do |target|
          people = context[:entries].select { |entry| entry[:kind] == :people && !entry[:space].thermalZone.empty? && target[:zones].include?(entry[:space].thermalZone.get) }
          occupancy = operation_sum_profiles(people, context)
          values = operation_availability_profile(target, context)
          next if occupancy.nil? || values.nil?

          off = values.each_index.count { |index| occupancy[index] > 0 && values[index] <= 0 }
          operation_mismatch(result, target[:object], off, context, minimum_hours, 'Serving equipment has an unavailable schedule during occupied periods; alternate equipment or manager overrides may satisfy the load.',
                             'Review equipment availability, occupied schedules, alternate conditioning paths, and availability-manager overrides. Align unintended shutdowns without assuming that each individual device must run whenever a zone is occupied.')
        end
      end
    end

    # Compare simulated thermostat demand with simulated availability-schedule values.
    # @note Demand and schedule coincidence does not prove unmet load; no standard applies.
    # @param category [String] reporting category
    # @param minimum_hours [Numeric] mismatch duration required before reporting
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_thermostat_demand_availability(category, minimum_hours: 1.0, name_only: false)
      controls_check(__method__, 'Thermostat Demand and Availability', category,
                     'Compare timestamp-aligned simulated thermostat demand with serving air-loop, zone-equipment, and mapped plant availability-schedule values; do not infer unmet load.', name_only) do |result|
        controls_validate_number!('minimum_hours', minimum_hours)
        periods = @sql.availableEnvPeriods.select do |period|
          type = @sql.environmentType(period)
          type.is_initialized && type.get == OpenStudio::EnvironmentType.new('WeatherRunPeriod')
        end
        if periods.empty?
          simulation_flag(result, :info, 'Weather-run results are unavailable; thermostat-demand coordination was not assessed.',
                          fix: 'Connect results for the intended weather-run period; preserve intentional short or design-day-only simulations and assess their scope separately.')
          next
        end
        operation_availability_targets(result).each do |target|
          next if target[:schedules].empty?

          periods.each do |period|
            schedules = target[:schedules].map { |schedule, _mode| operation_sql_series(period, 'Schedule Value', schedule.nameString) }
            demand = target[:zones].map { |zone| operation_sql_series(period, 'Zone Predicted Sensible Load to Setpoint Heat Transfer Rate', zone.nameString) }
            series = schedules + demand
            if series.any?(&:nil?)
              controls_flag(result, target[:object], :info, "Required demand or availability time series are unavailable in #{period}; thermostat-demand coordination was not assessed.",
                            fix: 'Call prepare_simulation_outputs before simulation, rerun the model, and connect matching SQL with timestep zone predicted loads and availability Schedule Value outputs.')
              next
            end
            times = series.first[:times]
            unless series.all? { |item| item[:times] == times && item[:values].size == times.size }
              controls_flag(result, target[:object], :info, 'Demand and availability timestamps do not align; thermostat-demand coordination was not assessed.',
                            fix: 'Use demand and availability outputs from the same simulation, environment period, and reporting frequency; do not compare unrelated samples.')
              next
            end
            hours = times.each_index.sum do |index|
              unavailable = target[:schedules].each_index.any? do |position|
                value = schedules[position][:values][index]
                target[:schedules][position][1] == :off ? value > 0 : value <= 0
              end
              demanded = demand.any? { |item| item[:values][index].abs > 1.0 }
              unavailable && demanded ? series.first[:durations][index] : 0.0
            end
            next unless hours > 0 && hours >= minimum_hours

            controls_flag(result, target[:object], :warning, "Thermostat demand coincides with an unavailable equipment schedule for #{hours.round(2)} hours in #{period}; this does not establish unmet load.",
                          actual: hours, expected: minimum_hours,
                          fix: 'Review thermostat demand, availability schedules, manager overrides, and alternate equipment at the reported times. Change only unintended conflicts and verify actual zone conditions separately.')
          end
        end
      end
    end

    # @api private
    def self.operation_availability_targets(result = nil, model: @model)
      targets = model.getAirLoopHVACs.map { |loop| { object: loop, zones: loop.thermalZones.to_a, schedules: [[loop.availabilitySchedule, :on]] } }
      model.getThermalZones.each do |zone|
        zone.equipment.each do |equipment|
          type = equipment.iddObjectType.valueName.sub(/\AOS_/, '').delete('_')
          object = equipment.public_send("to_#{type}").get
          unless object.respond_to?(:availabilitySchedule)
            if result
              controls_flag(result, object, :info, 'This zone-equipment type has no supported availability-schedule interface; its availability was not assessed.',
                            fix: 'Review the equipment-specific controls and serving-system availability separately; do not assume that an unsupported interface means the equipment is unavailable.')
            end
            next
          end

          schedule = object.availabilitySchedule
          if schedule.is_a?(OpenStudio::Model::OptionalSchedule)
            next if schedule.empty?

            schedule = schedule.get
          end
          targets << { object: object, zones: [zone], schedules: [[schedule, :on]] }
        end
      end
      model.getPlantLoops.each do |loop|
        zones = loop.demandComponents.flat_map { |component| operation_component_zones(component) }.uniq
        schedules = loop.availabilityManagers.filter_map do |manager|
          scheduled = manager.to_AvailabilityManagerScheduled
          off = manager.to_AvailabilityManagerScheduledOff
          if scheduled.is_initialized
            [scheduled.get.schedule, :on]
          elsif off.is_initialized
            [off.get.schedule, :off]
          end
        end
        if result && !loop.availabilityManagers.empty? && (zones.empty? || schedules.size != loop.availabilityManagers.size)
          controls_flag(result, loop, :info, 'Plant service or availability-manager logic is not fully mapped; only supported mapped schedule conflicts can be assessed.',
                        fix: 'Review plant service connections and non-scheduled availability controls separately; do not infer plant operation solely from zone occupancy or one manager.')
        end
        targets << { object: loop, zones: zones, schedules: schedules } unless zones.empty? || schedules.empty?
      end
      targets
    end
    private_class_method :operation_availability_targets

    # @api private
    def self.operation_component_zones(component, seen = [])
      object = component.to_HVACComponent.get
      return [] if seen.include?(object.handle.to_s)

      seen += [object.handle.to_s]
      zone = OpenstudioStandards::HVAC.hvac_component_get_thermal_zone(object)
      return [zone] unless zone.nil?

      if object.respond_to?(:airLoopHVAC) && object.airLoopHVAC.is_initialized
        return object.airLoopHVAC.get.thermalZones.to_a
      end

      [:containingZoneHVACComponent, :containingHVACComponent].each do |getter|
        next unless object.respond_to?(getter)

        parent = object.public_send(getter)
        return operation_component_zones(parent.get, seen) if parent.is_initialized
      end
      []
    end
    private_class_method :operation_component_zones

    # @api private
    def self.operation_availability_profile(target, context)
      profiles = target[:schedules].map { |schedule, _mode| operation_profile(schedule, context) }
      return nil if profiles.empty? || profiles.any?(&:nil?)

      profiles.first.each_index.map do |index|
        available = target[:schedules].each_index.all? do |position|
          target[:schedules][position][1] == :off ? profiles[position][index] <= 0 : profiles[position][index] > 0
        end
        available ? 1.0 : 0.0
      end
    end
    private_class_method :operation_availability_profile

    # @api private
    def self.operation_sql_series(period, variable, key)
      series = @sql.timeSeries(period, 'Zone Timestep', variable, key)
      return nil if series.empty?

      series = series.get
      times = series.dateTimes.to_a
      previous = series.startDateTime
      durations = times.map do |time|
        duration = (time - previous).totalHours
        previous = time
        duration
      end
      { times: times.map(&:to_s), values: series.values.to_a, durations: durations }
    end
    private_class_method :operation_sql_series
  end
end
