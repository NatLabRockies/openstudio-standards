# Module to apply QAQC checks to a model
module OpenstudioStandards
  module QAQC
    # @!group Schedules

    # Check that the lighting, equipment, and HVAC setpoint schedules coordinate with the occupancy schedules.
    # This is defined as having start and end times within the specified number of hours away from the occupancy schedule.
    #
    # @note This check raises :warning severity flags, since schedule mismatches are a reasonableness
    #   signal rather than a direct standards violation.
    # @note This is a general modeling consistency check comparing schedules within the model
    #   itself, not tied to a specific ASHRAE 90.1 (or other standard) section or table.
    # @param category [String] category to bin this check into
    # @param target_standard [String, nil] optional standard template for compatibility
    # @param max_hrs [Double] threshold for throwing an error for schedule coordination
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_schedule_coordination(category, target_standard = nil, max_hrs: 2.0, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Schedule Coordination'
      result.category = category
      result.description = 'Check that lighting, equipment, and HVAC schedules coordinate with occupancy.'

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      check_method = 'check_schedule_coordination'

      begin
        # Convert max hr limit to OpenStudio Time
        max_hrs = OpenStudio::Time.new(0, max_hrs.to_i, 0, 0)

        # Check schedules in each space
        @model.getSpaces.sort.each do |space|
          # Occupancy, Lighting, and Equipment Schedules
          coord_schs = []
          occ_schs = []
          # Get the space type (optional)
          space_type = space.spaceType

          # Occupancy
          occs = []
          occs += space.people # From space directly
          occs += space_type.get.people if space_type.is_initialized # Inherited from space type
          occs.each do |occ|
            occ_schs << occ.numberofPeopleSchedule.get if occ.numberofPeopleSchedule.is_initialized
          end

          # Lights
          lts = []
          lts += space.lights # From space directly
          lts += space_type.get.lights if space_type.is_initialized # Inherited from space type
          lts.each do |lt|
            coord_schs << lt.schedule.get if lt.schedule.is_initialized
          end

          # Equip
          plugs = []
          plugs += space.electricEquipment # From space directly
          plugs += space_type.get.electricEquipment if space_type.is_initialized # Inherited from space type
          plugs.each do |plug|
            coord_schs << plug.schedule.get if plug.schedule.is_initialized
          end

          # HVAC Schedule (airloop-served zones only)
          if space.thermalZone.is_initialized
            zone = space.thermalZone.get
            if zone.airLoopHVAC.is_initialized
              coord_schs << zone.airLoopHVAC.get.availabilitySchedule
            end
          end

          # Cannot check spaces with no occupancy schedule to compare against
          next if occ_schs.empty?

          # Get start and end occupancy times from the first occupancy schedule
          times = OpenstudioStandards::Schedules.schedule_get_start_and_end_times(occ_schs[0])
          occ_start_time = times['start_time']
          occ_end_time = times['end_time']

          # Cannot check a space where the occupancy start time or end time cannot be determined
          if occ_start_time.nil? || occ_end_time.nil?
            result.flags << QAQCFlag.new(
              severity: :info,
              message: "Could not determine occupancy operating times for #{occ_schs[0].name} in #{space.name}; schedule coordination was not checked for this space.",
              report_group: 'Could not determine occupancy operating times; schedule coordination was not checked for these spaces.',
              object_type: 'Schedule', object_name: occ_schs[0].name.to_s, check_method: check_method
            )
            next
          end

          # Check all schedules against occupancy

          # Lights should have a start and end within X hrs of the occupancy start and end
          coord_schs.each do |coord_sch|
            # Get start and end time of load/HVAC schedule
            times = OpenstudioStandards::Schedules.schedule_get_start_and_end_times(coord_sch)
            start_time = times['start_time']
            end_time = times['end_time']

            if start_time.nil?
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Could not determine start time of a schedule called #{coord_sch.name}, cannot determine if schedule coordinates with occupancy schedule.",
                report_group: 'Could not determine schedule start times; coordination with occupancy could not be checked.',
                object_type: 'Schedule',
                object_name: coord_sch.name.to_s,
                check_method: check_method
              )
              next
            elsif end_time.nil?
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Could not determine end time of a schedule called #{coord_sch.name}, cannot determine if schedule coordinates with occupancy schedule.",
                report_group: 'Could not determine schedule end times; coordination with occupancy could not be checked.',
                object_type: 'Schedule',
                object_name: coord_sch.name.to_s,
                check_method: check_method
              )
              next
            end

            # Check start time
            if (occ_start_time - start_time) > max_hrs || (start_time - occ_start_time) > max_hrs
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "The start time of #{coord_sch.name} is #{start_time}, which is more than #{max_hrs} away from the occupancy schedule start time of #{occ_start_time} for #{occ_schs[0].name} in #{space.name}.  Schedules do not coordinate.",
                report_group: "Schedule start times differ from occupancy start times by more than #{max_hrs}.",
                object_type: 'Schedule',
                object_name: coord_sch.name.to_s,
                check_method: check_method,
                actual_value: start_time.to_s,
                expected_value: occ_start_time.to_s
              )
            end

            # Check end time
            if (occ_end_time - end_time) > max_hrs || (end_time - occ_end_time) > max_hrs
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "The end time of #{coord_sch.name} is #{end_time}, which is more than #{max_hrs} away from the occupancy schedule end time of #{occ_end_time} for #{occ_schs[0].name} in #{space.name}.  Schedules do not coordinate.",
                report_group: "Schedule end times differ from occupancy end times by more than #{max_hrs}.",
                object_type: 'Schedule',
                object_name: coord_sch.name.to_s,
                check_method: check_method,
                actual_value: end_time.to_s,
                expected_value: occ_end_time.to_s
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
  end
end
