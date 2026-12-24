# Module to apply QAQC checks to a model
module OpenstudioStandards
  module QAQC
    # @!group Internal Loads

    # Compare interior lighting power density with typical space-type defaults or a selected standard.
    # @param category [String] reporting category
    # @param template [String] dataset template
    # @param standard_comparison [Boolean] identify the selected standard as the comparison basis
    # @param comparison_mode [Symbol] :relative or :strict for ASHRAE 90.1
    # @param strict_tolerance [Numeric] allowed fractional difference for strict matching
    # @param min_pass_pct [Numeric] allowed fractional decrease
    # @param max_pass_pct [Numeric] allowed fractional increase
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] check result or metadata
    # @standards_reference For ASHRAE 90.1-2013, lighting values are based on Table 9.6.1.
    # @note Uses space-type defaults, which may be standard-derived. This is a reasonableness
    #   screen, not a compliance determination.
    def self.check_interior_lighting(category, template = '90.1-2019', standard_comparison: false, min_pass_pct: 0.2, max_pass_pct: 0.2,
                                     comparison_mode: :relative, strict_tolerance: StandardComparison::DEFAULT_STRICT_TOLERANCE, name_only: false)
      internal_load_density_check(__method__, 'Interior Lighting Power Density', category, template, :lighting,
                                  standard_comparison, min_pass_pct, max_pass_pct, name_only,
                                  comparison_mode: comparison_mode, strict_tolerance: strict_tolerance)
    end

    # Compare electric equipment power density with typical space-type defaults.
    # @param category [String] reporting category
    # @param template [String] dataset template
    # @param min_pass_pct [Numeric] allowed fractional decrease
    # @param max_pass_pct [Numeric] allowed fractional increase
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] check result or metadata
    # @note No standard requirement applies.
    def self.check_electric_equipment(category, template = '90.1-2019', min_pass_pct: 0.2, max_pass_pct: 0.2, name_only: false)
      internal_load_density_check(__method__, 'Electric Equipment Power Density', category, template, :electric_equipment,
                                  false, min_pass_pct, max_pass_pct, name_only)
    end

    # Compare gas equipment power density with typical space-type defaults.
    # @param category [String] reporting category
    # @param template [String] dataset template
    # @param min_pass_pct [Numeric] allowed fractional decrease
    # @param max_pass_pct [Numeric] allowed fractional increase
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] check result or metadata
    # @note No standard requirement applies.
    def self.check_gas_equipment(category, template = '90.1-2019', min_pass_pct: 0.2, max_pass_pct: 0.2, name_only: false)
      internal_load_density_check(__method__, 'Gas Equipment Power Density', category, template, :gas_equipment,
                                  false, min_pass_pct, max_pass_pct, name_only)
    end

    # Compare occupant density with typical space-type defaults.
    # @param category [String] reporting category
    # @param template [String] dataset template
    # @param min_pass_pct [Numeric] allowed fractional decrease
    # @param max_pass_pct [Numeric] allowed fractional increase
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] check result or metadata
    # @note No standard requirement applies.
    def self.check_occupancy(category, template = '90.1-2019', min_pass_pct: 0.2, max_pass_pct: 0.2, name_only: false)
      internal_load_density_check(__method__, 'Occupant Density', category, template, :occupancy,
                                  false, min_pass_pct, max_pass_pct, name_only)
    end

    # @api private
    def self.internal_load_density_check(method, name, category, template, load_type, standard_comparison, min_pct, max_pct, name_only,
                                         comparison_mode: :relative, strict_tolerance: StandardComparison::DEFAULT_STRICT_TOLERANCE)
      description = "Compare #{name.downcase} with space-type reference values."
      return [name, category, description] if name_only

      basis = standard_comparison ? "Standard screening (#{template})" : "Typical building defaults (#{template} dataset)"
      result = CheckResult.new(check_method: method.to_s, name: name, category: category, description: description, reference_basis: basis)
      begin
        StandardComparison.validate!(comparison_mode, strict_tolerance)
        if comparison_mode == :strict && !(standard_comparison && StandardComparison.ashrae_90_1?(template))
          raise ArgumentError, 'Strict matching requires an explicit ASHRAE 90.1 comparison.'
        end
        raise ArgumentError, 'A dataset template is required.' if template.nil? || template.to_s.empty?

        unless [min_pct, max_pct].all? { |value| value.is_a?(Numeric) && value.finite? && value >= 0 }
          raise ArgumentError, 'Comparison tolerances must be finite nonnegative numbers.'
        end

        raise ArgumentError, "Unknown dataset template: #{template}." unless Standard::STANDARDS_LIST.key?(template)

        comparison_severity = :warning
        if standard_comparison && StandardComparison.ashrae_90_1?(template)
          result.reference_basis += " - #{StandardComparison.label(comparison_mode, strict_tolerance)}"
          if comparison_mode == :strict
            min_pct = max_pct = strict_tolerance
            comparison_severity = :error
          end
        end
        standard = Standard.build(template)
        if standard.standards_data['space_types'].nil?
          result.flags << QAQCFlag.new(severity: :info, check_method: method.to_s,
                                       message: "The #{template} dataset has no space-type reference values; #{name.downcase} was not assessed.",
                                       fix: 'Select a reference dataset that provides space-type density values, or document a separate reference; do not compare this density against missing reference data.')
          return result
        end
        definitions = {
          lighting: ['lighting_per_area', 'W/ft^2', 'W/m^2'],
          electric_equipment: ['electric_equipment_per_area', 'W/ft^2', 'W/m^2'],
          gas_equipment: ['gas_equipment_per_area', 'Btu/hr*ft^2', 'W/m^2'],
          occupancy: ['occupancy_per_area', 'People/1000 ft^2', '1/m^2']
        }
        key, units, source_units = definitions.fetch(load_type)
        @model.getSpaceTypes.sort.each do |space_type|
          spaces = space_type.spaces.reject { |space| OpenstudioStandards::Space.space_plenum?(space) }
          area = spaces.sum { |space| space.floorArea * space.multiplier }
          next if area <= 0

          data = standard.space_type_get_standards_data(space_type)
          if data.nil? || data.empty? || data[key].nil?
            result.flags << QAQCFlag.new(severity: :info, check_method: method.to_s, object_type: 'SpaceType',
                                         object_name: space_type.name.to_s,
                                         message: "No #{name.downcase} reference is available for #{space_type.name} in #{template}; comparison was not assessed.",
                                         fix: 'Verify the space type\'s standards building and space classifications and the selected dataset. Use an applicable density reference or document a separate comparison.')
            next
          end
          total = spaces.sum do |space|
            value = case load_type
                    when :lighting then space.lightingPower
                    when :electric_equipment then space.electricEquipmentPower
                    when :gas_equipment then space.gasEquipmentPower
                    when :occupancy then space.numberOfPeople
                    end
            value * space.multiplier
          end
          actual_si = total / area
          conversion_units = load_type == :occupancy ? '1/ft^2' : units
          actual = OpenStudio.convert(actual_si, source_units, conversion_units).get
          actual *= 1000.0 if load_type == :occupancy
          expected = Float(data[key])
          raise ArgumentError, "Invalid load or reference #{key} for #{space_type.name}." unless actual.finite? && actual >= 0 && expected.finite? && expected >= 0

          next if actual.between?(expected * (1.0 - min_pct), expected * (1.0 + max_pct))

          result.flags << QAQCFlag.new(
            severity: comparison_severity, check_method: method.to_s, object_type: 'SpaceType', object_name: space_type.name.to_s,
            standard: standard_comparison ? template : nil, actual_value: actual, expected_value: expected,
            fix: 'Review the affected space-type assignments and load densities; confirm that differences from the reference are intentional.',
            message: "#{name} for #{space_type.name} is #{StandardComparison.display(actual, comparison_mode, digits: 2)} #{units}, compared with #{StandardComparison.display(expected, comparison_mode, digits: 2)} #{units} from #{basis}."
          )
        end
        @model.getSpaces.sort.each do |space|
          next if OpenstudioStandards::Space.space_plenum?(space)

          next if space.spaceType.is_initialized

          result.flags << QAQCFlag.new(severity: :info, check_method: method.to_s, object_type: 'Space', object_name: space.name.to_s,
                                       message: "#{space.name} has no space type; #{name.downcase} was not assessed.",
                                       fix: 'Assign a SpaceType to the space.')
        end
      rescue StandardError => e
        result.fail!(e)
      end
      result
    end
    private_class_method :internal_load_density_check

    # Check the internal loads against a standard
    #
    # @note This check raises :warning severity flags, since internal loads outside the expected
    #   range are a reasonableness signal to review rather than a direct standards violation.
    # @standards_reference This check compares several metrics against different sources, per
    #   metric: lighting power density against ASHRAE 90.1-2013, Table 9.6.1 "Lighting Power
    #   Densities Using the Space-by-Space Method"; mechanical ventilation rate and default
    #   occupant density against ASHRAE 62.1-2013, Table 6.2.2.1 "Minimum Ventilation Rates in
    #   Breathing Zone". Electric and gas equipment (plug load) power densities are compared
    #   against DOE Commercial Reference Building assumptions only; ASHRAE 90.1 and 62.1 do not
    #   regulate plug loads, so no standard table applies to those two metrics.
    #   (For 'ICC IECC 2015', see Table R405.5.2(1) Residential Provisions instead.)
    # @param category [String] category to bin this check into
    # @param target_standard [String] standard template, e.g. '90.1-2013'
    # @param min_pass_pct [Double] threshold for throwing an error for percent difference
    # @param max_pass_pct [Double] threshold for throwing an error for percent difference
    # @param include_ventilation [Boolean] include legacy space-type OA comparisons for non-ICC
    #   templates; disable when using check_outdoor_air_rates to avoid duplicate findings
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_internal_loads(category, target_standard, min_pass_pct: 0.2, max_pass_pct: 0.2, include_ventilation: true, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Internal Loads'
      result.category = category
      if target_standard == 'ICC IECC 2015'
        result.description = 'Check internal loads against Table R405.5.2(1) in ICC IECC 2015 Residential Provisions.'
      else
        if target_standard.include?('90.1')
          display_standard = "ASHRAE #{target_standard}"
        else
          display_standard = target_standard
        end
        result.description = "Check LPD, #{'ventilation rates, ' if include_ventilation}occupant density, plug loads, and equipment loads against #{display_standard} and typical buildings."
      end

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      std = Standard.build(target_standard)
      check_method = 'check_internal_loads'

      begin
        if target_standard == 'ICC IECC 2015'

          num_people = 0.0
          @model.getSpaceTypes.each do |space_type|
            next if !space_type.standardsSpaceType.is_initialized
            next if space_type.standardsSpaceType.get != 'Apartment' # currently only supports midrise apt space type

            space_type_floor_area = space_type.floorArea
            space_type_num_people = space_type.getNumberOfPeople(space_type_floor_area)
            num_people += space_type_num_people
          end

          # lookup iecc internal loads for the building
          bedrooms_per_unit = 2.0 # assumption
          num_units = num_people / 2.5 # Avg 2.5 units per person.
          target_loads_hash = std.model_find_icc_iecc_2015_internal_loads(@model, num_units, bedrooms_per_unit)

          # get model internal gains for lights, elec equipment, and gas equipment
          model_internal_gains_si = 0.0
          query_eleint_lights = "SELECT Value FROM tabulardatawithstrings WHERE ReportName='AnnualBuildingUtilityPerformanceSummary' and TableName='End Uses' and RowName= 'Interior Lighting' and ColumnName= 'Electricity'"
          query_elec_equip = "SELECT Value FROM tabulardatawithstrings WHERE ReportName='AnnualBuildingUtilityPerformanceSummary' and TableName='End Uses' and RowName= 'Interior Equipment' and ColumnName= 'Electricity'"
          query_gas_equip = "SELECT Value FROM tabulardatawithstrings WHERE ReportName='AnnualBuildingUtilityPerformanceSummary' and TableName='End Uses' and RowName= 'Interior Equipment' and ColumnName= 'Natural Gas'"
          model_internal_gains_si += results_elec = @sql.execAndReturnFirstDouble(query_eleint_lights).get
          model_internal_gains_si += results_elec = @sql.execAndReturnFirstDouble(query_elec_equip).get
          model_internal_gains_si += results_elec = @sql.execAndReturnFirstDouble(query_gas_equip).get
          model_internal_gains_si_kbtu_per_day = OpenStudio.convert(model_internal_gains_si, 'GJ', 'kBtu').get / 365.0 # assumes annual run

          # get target internal loads
          target_igain_btu_per_day = target_loads_hash['igain_btu_per_day']
          target_igain_kbtu_per_day = OpenStudio.convert(target_igain_btu_per_day, 'Btu', 'kBtu').get

          # check internal loads
          if model_internal_gains_si_kbtu_per_day < target_igain_kbtu_per_day * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The model average of #{OpenStudio.toNeatString(model_internal_gains_si_kbtu_per_day, 2, true)} (kBtu/day) is more than #{min_pass_pct * 100} % below the typical value of #{OpenStudio.toNeatString(target_igain_kbtu_per_day, 2, true)} (kBtu/day) for #{target_standard}.",
              object_type: 'Building',
              object_name: @model.getBuilding.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_internal_gains_si_kbtu_per_day,
              expected_value: target_igain_kbtu_per_day
            )
          elsif model_internal_gains_si_kbtu_per_day > target_igain_kbtu_per_day * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The model average of #{OpenStudio.toNeatString(model_internal_gains_si_kbtu_per_day, 2, true)} (kBtu/day) is more than #{max_pass_pct * 100} % above the typical value of #{OpenStudio.toNeatString(target_igain_kbtu_per_day, 2, true)} (kBtu/day) for #{target_standard}.",
              object_type: 'Building',
              object_name: @model.getBuilding.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_internal_gains_si_kbtu_per_day,
              expected_value: target_igain_kbtu_per_day
            )
          end

          # get target mech vent
          target_mech_vent_cfm = target_loads_hash['mech_vent_cfm']

          # get model mech vent
          model_mech_vent_si = 0
          @model.getSpaceTypes.each do |space_type|
            next if space_type.floorArea <= 0

            # get necessary space type information
            floor_area = space_type.floorArea
            num_people = space_type.getNumberOfPeople(floor_area)

            # get volume for space type for use with ventilation and infiltration
            space_type_volume = 0.0
            space_type_exterior_area = 0.0
            space_type_exterior_wall_area = 0.0
            space_type.spaces.each do |space|
              space_type_volume += space.volume * space.multiplier
              space_type_exterior_area = space.exteriorArea * space.multiplier
              space_type_exterior_wall_area = space.exteriorWallArea * space.multiplier
            end

            # get design spec OA object
            if space_type.designSpecificationOutdoorAir.is_initialized
              oa = space_type.designSpecificationOutdoorAir.get
              oa_method = oa.outdoorAirMethod
              oa_per_person = oa.outdoorAirFlowperPerson * num_people
              oa_ach = oa.outdoorAirFlowAirChangesperHour * space_type_volume
              oa_per_area = oa.outdoorAirFlowperFloorArea * floor_area
              oa_flow_rate = oa.outdoorAirFlowRate
              oa_space_type_total = oa_per_person + oa_ach + oa_per_area + oa_flow_rate

              value_count = 0
              if oa_per_person > 0 then value_count += 1 end
              if oa_ach > 0 then value_count += 1 end
              if oa_per_area > 0 then value_count += 1 end
              if oa_flow_rate > 0 then value_count += 1 end
              if (oa_method != 'Sum') && (value_count > 1)
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :warning,
                  message: "Outdoor Air Method for #{space_type.name} was #{oa_method}. The typical method is Sum.",
                  object_type: 'SpaceType',
                  object_name: space_type.name.to_s,
                  check_method: check_method,
                  standard: target_standard
                )
              end
            else
              oa_space_type_total = 0.0
            end
            # add to building total oa
            model_mech_vent_si += oa_space_type_total
          end

          # check oa
          model_mech_vent_cfm = OpenStudio.convert(model_mech_vent_si, 'm^3/s', 'cfm').get
          if model_mech_vent_cfm < target_mech_vent_cfm * (1.0 - min_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The model mechanical ventilation of #{OpenStudio.toNeatString(model_mech_vent_cfm, 2, true)} cfm is more than #{min_pass_pct * 100} % below the typical value of #{OpenStudio.toNeatString(target_mech_vent_cfm, 2, true)} cfm for #{target_standard}.",
              object_type: 'Building',
              object_name: @model.getBuilding.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_mech_vent_cfm,
              expected_value: target_mech_vent_cfm
            )
          elsif model_mech_vent_cfm > target_mech_vent_cfm * (1.0 + max_pass_pct)
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "The model mechanical ventilation of #{OpenStudio.toNeatString(model_mech_vent_cfm, 2, true)} cfm is more than #{max_pass_pct * 100} % above the typical value of #{OpenStudio.toNeatString(target_mech_vent_cfm, 2, true)} cfm for #{target_standard}.",
              object_type: 'Building',
              object_name: @model.getBuilding.name.to_s,
              check_method: check_method,
              standard: target_standard,
              actual_value: model_mech_vent_cfm,
              expected_value: target_mech_vent_cfm
            )
          end

        else

          # loop through all space types used in the model
          @model.getSpaceTypes.sort.each do |space_type|
            next if space_type.floorArea <= 0
            next if space_type.name.to_s == 'Plenum'

            # get necessary space type information
            floor_area = space_type.floorArea
            num_people = space_type.getNumberOfPeople(floor_area)

            # load in standard info for this space type
            data = std.space_type_get_standards_data(space_type)

            if data.nil? || data.empty?

              # skip if all spaces using this space type are plenums
              all_spaces_plenums = true
              space_type.spaces.each do |space|
                unless OpenstudioStandards::Space.space_plenum?(space)
                  all_spaces_plenums = false
                  next
                end
              end

              unless all_spaces_plenums
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :warning,
                  message: "Unexpected standards type for #{space_type.name}; cannot validate internal loads.",
                  object_type: 'SpaceType',
                  object_name: space_type.name.to_s,
                  check_method: check_method,
                  standard: target_standard
                )
              end

              next
            end

            # check lpd for space type
            model_lights_si = space_type.getLightingPowerPerFloorArea(floor_area, num_people)
            data['lighting_per_area'].nil? ? (target_lights_ip = 0.0) : (target_lights_ip = data['lighting_per_area'])
            source_units = 'W/m^2'
            target_units = 'W/ft^2'
            load_type = 'Lighting Power Density'
            model_ip = OpenStudio.convert(model_lights_si, source_units, target_units).get
            target_ip = target_lights_ip.to_f
            model_ip_neat = OpenStudio.toNeatString(model_ip, 2, true)
            target_ip_neat = OpenStudio.toNeatString(target_ip, 2, true)
            if model_ip < target_ip * (1.0 - min_pass_pct)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{load_type} of #{model_ip_neat} (#{target_units}) for #{space_type.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_ip_neat} (#{target_units}) for #{display_standard}.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard,
                actual_value: model_ip,
                expected_value: target_ip
              )
            elsif model_ip > target_ip * (1.0 + max_pass_pct)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{load_type} of #{model_ip_neat} (#{target_units}) for #{space_type.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_ip_neat} (#{target_units}) for #{display_standard}.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard,
                actual_value: model_ip,
                expected_value: target_ip
              )
            end

            # check electric equipment
            model_elec_si = space_type.getElectricEquipmentPowerPerFloorArea(floor_area, num_people)
            data['electric_equipment_per_area'].nil? ? (target_elec_ip = 0.0) : (target_elec_ip = data['electric_equipment_per_area'])
            source_units = 'W/m^2'
            target_units = 'W/ft^2'
            load_type = 'Electric Power Density'
            model_ip = OpenStudio.convert(model_elec_si, source_units, target_units).get
            target_ip = target_elec_ip.to_f
            model_ip_neat = OpenStudio.toNeatString(model_ip, 2, true)
            target_ip_neat = OpenStudio.toNeatString(target_ip, 2, true)
            if model_ip < target_ip * (1.0 - min_pass_pct)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{load_type} of #{model_ip_neat} (#{target_units}) for #{space_type.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_ip_neat} (#{target_units}) for #{display_standard}.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard,
                actual_value: model_ip,
                expected_value: target_ip
              )
            elsif model_ip > target_ip * (1.0 + max_pass_pct)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{load_type} of #{model_ip_neat} (#{target_units}) for #{space_type.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_ip_neat} (#{target_units}) for #{display_standard}.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard,
                actual_value: model_ip,
                expected_value: target_ip
              )
            end

            # check gas equipment
            model_gas_si = space_type.getGasEquipmentPowerPerFloorArea(floor_area, num_people)
            data['gas_equipment_per_area'].nil? ? (target_gas_ip = 0.0) : (target_gas_ip = data['gas_equipment_per_area'])
            source_units = 'W/m^2'
            target_units = 'Btu/hr*ft^2'
            load_type = 'Gas Power Density'
            model_ip = OpenStudio.convert(model_gas_si, source_units, target_units).get
            target_ip = target_gas_ip.to_f
            model_ip_neat = OpenStudio.toNeatString(model_ip, 2, true)
            target_ip_neat = OpenStudio.toNeatString(target_ip, 2, true)
            if model_ip < target_ip * (1.0 - min_pass_pct)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{load_type} of #{model_ip_neat} (#{target_units}) for #{space_type.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_ip_neat} (#{target_units}) for #{display_standard}.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard,
                actual_value: model_ip,
                expected_value: target_ip
              )
            elsif model_ip > target_ip * (1.0 + max_pass_pct)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{load_type} of #{model_ip_neat} (#{target_units}) for #{space_type.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_ip_neat} (#{target_units}) for #{display_standard}.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard,
                actual_value: model_ip,
                expected_value: target_ip
              )
            end

            # check people
            model_occ_si = space_type.getPeoplePerFloorArea(floor_area)
            data['occupancy_per_area'].nil? ? (target_occ_ip = 0.0) : (target_occ_ip = data['occupancy_per_area'])
            source_units = '1/m^2' # people/m^2
            target_units = '1/ft^2' # people per ft^2 (can't add *1000) to the bottom, need to do later
            load_type = 'Occupancy per Area'
            model_ip = OpenStudio.convert(model_occ_si, source_units, target_units).get * 1000.0
            target_ip = target_occ_ip.to_f
            model_ip_neat = OpenStudio.toNeatString(model_ip, 2, true)
            target_ip_neat = OpenStudio.toNeatString(target_ip, 2, true)
            # for people need to update target units just for display. Can't be used for converstion.
            target_units = 'People/1000 ft^2'
            if model_ip < target_ip * (1.0 - min_pass_pct)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{load_type} of #{model_ip_neat} (#{target_units}) for #{space_type.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_ip_neat} (#{target_units}) for #{display_standard}.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard,
                actual_value: model_ip,
                expected_value: target_ip
              )
            elsif model_ip > target_ip * (1.0 + max_pass_pct)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{load_type} of #{model_ip_neat} (#{target_units}) for #{space_type.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_ip_neat} (#{target_units}) for #{display_standard}.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard,
                actual_value: model_ip,
                expected_value: target_ip
              )
            end

            next unless include_ventilation

            # get volume for space type for use with ventilation and infiltration
            space_type_volume = 0.0
            space_type_exterior_area = 0.0
            space_type_exterior_wall_area = 0.0
            space_type.spaces.each do |space|
              space_type_volume += space.volume * space.multiplier
              space_type_exterior_area = space.exteriorArea * space.multiplier
              space_type_exterior_wall_area = space.exteriorWallArea * space.multiplier
            end

            # get design spec OA object
            if space_type.designSpecificationOutdoorAir.is_initialized
              oa = space_type.designSpecificationOutdoorAir.get
              oa_method = oa.outdoorAirMethod
              oa_per_person = oa.outdoorAirFlowperPerson
              oa_ach = oa.outdoorAirFlowAirChangesperHour * space_type_volume
              oa_per_area = oa.outdoorAirFlowperFloorArea * floor_area
              oa_flow_rate = oa.outdoorAirFlowRate
              oa_total = oa_ach + oa_per_area + oa_flow_rate

              value_count = 0
              if oa_per_person > 0 then value_count += 1 end
              if oa_ach > 0 then value_count += 1 end
              if oa_per_area > 0 then value_count += 1 end
              if oa_flow_rate > 0 then value_count += 1 end
              if (oa_method != 'Sum') && (value_count > 1)
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :warning,
                  message: "Outdoor Air Method for #{space_type.name} was #{oa_method}. The typical method is Sum.",
                  object_type: 'SpaceType',
                  object_name: space_type.name.to_s,
                  check_method: check_method,
                  standard: target_standard
                )
              end
            else
              oa_per_person = 0.0
            end

            # get target values for OA
            target_oa_per_person_ip = data['ventilation_per_person'].to_f # ft^3/min*person
            target_oa_ach_ip = data['ventilation_air_changes'].to_f # ach
            target_oa_per_area_ip = data['ventilation_per_area'].to_f # ft^3/min*ft^2
            if target_oa_per_person_ip.nil?
              target_oa_per_person_si = 0.0
            else
              target_oa_per_person_si = OpenStudio.convert(target_oa_per_person_ip, 'cfm', 'm^3/s').get
            end
            if target_oa_ach_ip.nil?
              target_oa_ach_si = 0.0
            else
              target_oa_ach_si = target_oa_ach_ip * space_type_volume
            end
            if target_oa_per_area_ip.nil?
              target_oa_per_area_si = 0.0
            else
              target_oa_per_area_si = OpenStudio.convert(target_oa_per_area_ip, 'cfm/ft^2', 'm^3/s*m^2').get * floor_area
            end
            target_oa_total = target_oa_ach_si + target_oa_per_area_si

            # check oa per person
            source_units = 'm^3/s'
            target_units = 'cfm'
            load_type = 'Outdoor Air Per Person'
            model_ip_neat = OpenStudio.toNeatString(OpenStudio.convert(oa_per_person, source_units, target_units).get, 2, true)
            target_ip_neat = OpenStudio.toNeatString(target_oa_per_person_ip, 2, true)
            if oa_per_person < target_oa_per_person_si * (1.0 - min_pass_pct)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{load_type} of #{model_ip_neat} (#{target_units}) for #{space_type.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_ip_neat} (#{target_units}) for #{display_standard}.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            elsif oa_per_person > target_oa_per_person_si * (1.0 + max_pass_pct)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{load_type} of #{model_ip_neat} (#{target_units}) for #{space_type.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_ip_neat} (#{target_units}) for #{display_standard}.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            end

            # check other oa
            source_units = 'm^3/s'
            target_units = 'cfm'
            load_type = 'Outdoor Air (Excluding per Person Value)'
            model_ip_neat = OpenStudio.toNeatString(OpenStudio.convert(oa_total, source_units, target_units).get, 2, true)
            target_ip_neat = OpenStudio.toNeatString(OpenStudio.convert(target_oa_total, source_units, target_units).get, 2, true)
            if oa_total < target_oa_total * (1.0 - min_pass_pct)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{load_type} of #{model_ip_neat} (#{target_units}) for #{space_type.name} is more than #{min_pass_pct * 100} % below the typical value of #{target_ip_neat} (#{target_units}) for #{display_standard}.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            elsif oa_total > target_oa_total * (1.0 + max_pass_pct)
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{load_type} of #{model_ip_neat} (#{target_units}) for #{space_type.name} is more than #{max_pass_pct * 100} % above the typical value of #{target_ip_neat} (#{target_units}) for #{display_standard}.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            end
          end

          # warn if there are spaces in model that don't use space type unless they appear to be plenums
          @model.getSpaces.sort.each do |space|
            next if OpenstudioStandards::Space.space_plenum?(space)

            if !space.spaceType.is_initialized
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "#{space.name} has no space type assigned; cannot validate internal loads.",
                object_type: 'Space',
                object_name: space.name.to_s,
                check_method: check_method
              )
            end
          end

          # @todo need to address internal loads where fuel is variable like cooking and laundry
          # @todo For now we are not going to loop through spaces looking for loads beyond what comes from space type
          # @todo space infiltration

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

    # Check the internal load schedules against template prototypes
    #
    # @note This check raises :warning severity flags, since schedule mismatches are a
    #   reasonableness signal to review rather than a direct standards violation.
    # @note This check compares full load hours per year against DOE Commercial Reference
    #   Building/prototype schedules, not a published ASHRAE 90.1 (or other standard) table, since
    #   90.1 does not prescribe operating schedules, so no standards reference applies.
    # @param category [String] category to bin this check into
    # @param target_standard [String] standard template, e.g. '90.1-2013'
    # @param min_pass_pct [Double] threshold for throwing an error for percent difference
    # @param max_pass_pct [Double] threshold for throwing an error for percent difference
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_internal_loads_schedules(category, target_standard, min_pass_pct: 0.2, max_pass_pct: 0.2, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Schedules'
      result.category = category
      result.description = 'Compare annual full-load hours for lighting, ventilation, occupancy, and equipment schedules with typical building defaults.'

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      std = Standard.build(target_standard)
      check_method = 'check_internal_loads_schedules'

      begin
        if std.standards_data['space_types'].nil?
          result.flags << QAQCFlag.new(severity: :info, check_method: check_method,
                                       message: "The #{target_standard} dataset has no space-type schedule references; schedules were not assessed.")
          return result
        end

        # loop through all space types used in the model
        @model.getSpaceTypes.each do |space_type|
          next if space_type.floorArea <= 0

          # load in standard info for this space type
          data = std.space_type_get_standards_data(space_type)

          if data.nil? || data.empty?

            # skip if all spaces using this space type are plenums
            all_spaces_plenums = true
            space_type.spaces.each do |space|
              unless OpenstudioStandards::Space.space_plenum?(space)
                all_spaces_plenums = false
                break
              end
            end

            unless all_spaces_plenums
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Unexpected standards type for #{space_type.name}; cannot validate schedules.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            end

            next
          end

          # temp model to hold schedules to check
          model_temp = OpenStudio::Model::Model.new

          # check lighting schedules
          data['lighting_per_area'].nil? ? (target_ip = 0.0) : (target_ip = data['lighting_per_area'])
          if target_ip.to_f > 0
            schedule_target = std.model_add_schedule(model_temp, data['lighting_schedule'])
            if !schedule_target
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Didn't find schedule named #{data['lighting_schedule']} in standards JSON.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            elsif !schedule_target.to_ScheduleRuleset.is_initialized
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Schedule named #{schedule_target.name} is a #{schedule_target.class}, not a ScheduleRuleset schedule.",
                object_type: 'Schedule',
                object_name: schedule_target.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            else
              schedule_target = schedule_target.to_ScheduleRuleset.get
              # loop through and test individual load instances
              expected_hours = OpenstudioStandards::Schedules.schedule_ruleset_get_equivalent_full_load_hours(schedule_target)
              space_type.lights.each do |space_load_instance|
                inst_sch_check = OpenstudioStandards::QAQC.space_load_instance_schedule_check(space_load_instance, expected_hours, std: std, min_pass_pct: min_pass_pct, max_pass_pct: max_pass_pct)
                if inst_sch_check then result.flags << inst_sch_check end
              end

            end
          end

          # check electric equipment schedules
          data['electric_equipment_per_area'].nil? ? (target_ip = 0.0) : (target_ip = data['electric_equipment_per_area'])
          if target_ip.to_f > 0
            schedule_target = std.model_add_schedule(model_temp, data['electric_equipment_schedule'])
            if !schedule_target
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Didn't find schedule named #{data['electric_equipment_schedule']} in standards JSON.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            elsif !schedule_target.to_ScheduleRuleset.is_initialized
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Schedule named #{schedule_target.name} is a #{schedule_target.class}, not a ScheduleRuleset schedule.",
                object_type: 'Schedule',
                object_name: schedule_target.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            else
              schedule_target = schedule_target.to_ScheduleRuleset.get
              # loop through and test individual load instances
              expected_hours = OpenstudioStandards::Schedules.schedule_ruleset_get_equivalent_full_load_hours(schedule_target)
              space_type.electricEquipment.each do |space_load_instance|
                inst_sch_check = OpenstudioStandards::QAQC.space_load_instance_schedule_check(space_load_instance, expected_hours, std: std, min_pass_pct: min_pass_pct, max_pass_pct: max_pass_pct)
                if inst_sch_check then result.flags << inst_sch_check end
              end
            end
          end

          # check gas equipment schedules
          # @todo - update measure test to with space type to check this
          data['gas_equipment_per_area'].nil? ? (target_ip = 0.0) : (target_ip = data['gas_equipment_per_area'])
          if target_ip.to_f > 0
            schedule_target = std.model_add_schedule(model_temp, data['gas_equipment_schedule'])
            if !schedule_target
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Didn't find schedule named #{data['gas_equipment_schedule']} in standards JSON.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            elsif !schedule_target.to_ScheduleRuleset.is_initialized
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Schedule named #{schedule_target.name} is a #{schedule_target.class}, not a ScheduleRuleset schedule.",
                object_type: 'Schedule',
                object_name: schedule_target.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            else
              schedule_target = schedule_target.to_ScheduleRuleset.get
              # loop through and test individual load instances
              expected_hours = OpenstudioStandards::Schedules.schedule_ruleset_get_equivalent_full_load_hours(schedule_target)
              space_type.gasEquipment.each do |space_load_instance|
                inst_sch_check = OpenstudioStandards::QAQC.space_load_instance_schedule_check(space_load_instance, expected_hours, std: std, min_pass_pct: min_pass_pct, max_pass_pct: max_pass_pct)
                if inst_sch_check then result.flags << inst_sch_check end
              end
            end
          end

          # check occupancy schedules
          data['occupancy_per_area'].nil? ? (target_ip = 0.0) : (target_ip = data['occupancy_per_area'])
          if target_ip.to_f > 0
            schedule_target = std.model_add_schedule(model_temp, data['occupancy_schedule'])
            if !schedule_target
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Didn't find schedule named #{data['occupancy_schedule']} in standards JSON.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            elsif !schedule_target.to_ScheduleRuleset.is_initialized
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :warning,
                message: "Schedule named #{schedule_target.name} is a #{schedule_target.class}, not a ScheduleRuleset schedule.",
                object_type: 'Schedule',
                object_name: schedule_target.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            else
              schedule_target = schedule_target.to_ScheduleRuleset.get
              # loop through and test individual load instances
              expected_hours = OpenstudioStandards::Schedules.schedule_ruleset_get_equivalent_full_load_hours(schedule_target)
              space_type.people.each do |space_load_instance|
                inst_sch_check = OpenstudioStandards::QAQC.space_load_instance_schedule_check(space_load_instance, expected_hours, std: std, min_pass_pct: min_pass_pct, max_pass_pct: max_pass_pct)
                if inst_sch_check then result.flags << inst_sch_check end
              end

            end
          end

          # @todo: check ventilation schedules
          # if objects are in the model should they just be always on schedule, or have a 8760 annual equivalent value
          # oa_schedule should not exist, or if it does shoudl be always on or have 8760 annual equivalent value
          if space_type.designSpecificationOutdoorAir.is_initialized
            oa = space_type.designSpecificationOutdoorAir.get
            if oa.outdoorAirFlowRateFractionSchedule.is_initialized
              # @todo: update measure test to check this
              expected_hours = 8760
              inst_sch_check = OpenstudioStandards::QAQC.space_load_instance_schedule_check(oa, expected_hours, std: std, min_pass_pct: min_pass_pct, max_pass_pct: max_pass_pct)
              if inst_sch_check then result.flags << inst_sch_check end
            end
          end

          # notes
          # current logic only looks at 8760 values and not design days
          # when multiple instances of a type currently check every schedule by itself. In future could do weighted avgerage merge
          # not looking at infiltration schedules
          # not looking at luminaires
          # not looking at space loads, only loads at space type
          # only checking schedules where standard shows non zero load value
          # model load for space type where standards doesn't have one wont throw flag about mis-matched schedules
        end

        # warn if there are spaces in model that don't use space type unless they appear to be plenums
        @model.getSpaces.sort.each do |space|
          next if OpenstudioStandards::Space.space_plenum?(space)

          if !space.spaceType.is_initialized
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "#{space.name} has no space type assigned; cannot validate schedules.",
              object_type: 'Space',
              object_name: space.name.to_s,
              check_method: check_method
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

    # Check the schedule for a space load instance
    # will return false or a single QAQCFlag
    #
    # @note This check raises :warning severity flags, since schedule hour mismatches are a
    #   reasonableness signal to review rather than a direct standards violation.
    # @param space_load_instance [OpenStudio::Model::SpaceLoadInstance] Openstudio SpaceLoadInstance object
    # @param expected_hours [Double] expected number of equivalent full load hours
    # @param std [String] openstudio-standards Standard Class
    # @param min_pass_pct [Double] threshold for throwing an error for percent difference
    # @param max_pass_pct [Double] threshold for throwing an error for percent difference
    # @return [QAQCFlag, false] finding, or false if no issue
    def self.space_load_instance_schedule_check(space_load_instance, expected_hours, std: nil, min_pass_pct: 0.2, max_pass_pct: 0.2)
      if std.nil?
        std = Standard.build('90.1-2013')
      end

      if space_load_instance.spaceType.is_initialized
        space_type = space_load_instance
      end

      check_method = 'check_internal_loads_schedules'

      # get schedule
      if space_load_instance.instance_of?(OpenStudio::Model::People) && space_load_instance.numberofPeopleSchedule.is_initialized
        schedule_inst = space_load_instance.numberofPeopleSchedule.get
      elsif space_load_instance.instance_of?(OpenStudio::Model::DesignSpecificationOutdoorAir) && space_load_instance.outdoorAirFlowRateFractionSchedule.is_initialized
        schedule_inst = space_load_instance.outdoorAirFlowRateFractionSchedule.get
      elsif space_load_instance.schedule.is_initialized
        schedule_inst = space_load_instance.schedule.get
      else
        return OpenstudioStandards::QAQC::QAQCFlag.new(
          severity: :warning,
          message: "#{space_load_instance.name} in #{space_type.name} doesn't have a schedule assigned.",
          object_type: space_load_instance.class.to_s,
          object_name: space_load_instance.name.to_s,
          check_method: check_method
        )
      end

      # get annual equiv for model schedule
      inst_hrs = OpenstudioStandards::Schedules.schedule_get_equivalent_full_load_hours(schedule_inst)
      if inst_hrs.nil?
        return OpenstudioStandards::QAQC::QAQCFlag.new(
          severity: :warning,
          message: "#{schedule_inst.name} is not a ScheduleRuleset or ScheduleConstant; annual equivalent full-load hours could not be calculated.",
          object_type: 'Schedule',
          object_name: schedule_inst.name.to_s,
          check_method: check_method
        )
      end

      # check instance against target
      if inst_hrs < expected_hours * (1.0 - min_pass_pct)
        return OpenstudioStandards::QAQC::QAQCFlag.new(
          severity: :warning,
          message: "#{inst_hrs.round} annual equivalent full-load hours for #{schedule_inst.name} in #{space_type.name} are more than #{min_pass_pct * 100} (%) below the typical value of #{expected_hours.round} hours from the typical building.",
          object_type: 'Schedule',
          object_name: schedule_inst.name.to_s,
          check_method: check_method,
          actual_value: inst_hrs,
          expected_value: expected_hours
        )
      elsif inst_hrs > expected_hours * (1.0 + max_pass_pct)
        return OpenstudioStandards::QAQC::QAQCFlag.new(
          severity: :warning,
          message: "#{inst_hrs.round} annual equivalent full-load hours for #{schedule_inst.name} in #{space_type.name} are more than #{max_pass_pct * 100} (%) above the typical value of #{expected_hours.round} hours from the typical building.",
          object_type: 'Schedule',
          object_name: schedule_inst.name.to_s,
          check_method: check_method,
          actual_value: inst_hrs,
          expected_value: expected_hours
        )
      end

      # will get to this if no flag was thrown
      return false
    end

    # Report effective direct and inherited loads and potential duplicate assignments.
    # @note Multiple assignments and multipliers are not inherently wrong; no standard applies.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_load_accounting(category, name_only: false)
      controls_check(__method__, 'Aggregate Load Accounting', category,
                     'Report combined direct and inherited loads with instance and zone multipliers applied once; screen potential duplicate definitions without assuming they are errors.', name_only) do |result|
        entries = operation_load_entries
        result.details = { spaces: @model.getSpaces.sort.map do |space|
          totals = entries.select { |entry| entry[:space].handle == space.handle }.group_by { |entry| entry[:kind] }
          effective = totals.transform_values { |loads| loads.sum { |entry| entry[:amount] * entry[:factor] } }
          controls_flag(result, space, :info, "Combined effective loads: #{effective.fetch(:people, 0).round(2)} people, #{effective.fetch(:lights, 0).round(2)} W lighting, #{effective.fetch(:equipment, 0).round(2)} W equipment, and #{effective.fetch(:water, 0).round(6)} m^3/s water.",
                        actual: effective,
                        fix: 'Review the combined direct and inherited design loads, instance multipliers, and repeated-space multipliers against the building program; multiple additive assignments can be intentional.')
          { space: space.nameString, units: 'people, W, and m^3/s for water',
            effective_loads: effective }
        end }
        entries.group_by { |entry| [entry[:space].handle.to_s, entry[:kind], entry[:object].definition.handle.to_s] }.each_value do |loads|
          next unless loads.any? { |entry| entry[:inherited] } && loads.any? { |entry| !entry[:inherited] }
          next unless loads.any? { |entry| entry[:amount].positive? }

          controls_flag(result, loads.first[:space], :warning, "The same #{loads.first[:kind]} definition is assigned directly and through the space type; both contributions are included in the effective total.",
                        actual: loads.sum { |entry| entry[:amount] * entry[:factor] },
                        fix: 'Compare the direct and inherited instances, schedules, and design levels. Remove only unintended duplicates; retain documented additive loads.')
        end
        entries.each do |entry|
          next unless entry[:object].multiplier > 1 && entry[:factor] > 1

          controls_flag(result, entry[:object], :info, "Load-instance multiplier #{entry[:object].multiplier} and zone multiplier #{entry[:factor]} both scale the effective load in #{entry[:space].name}.",
                        actual: entry[:object].multiplier * entry[:factor],
                        fix: 'Verify that load-instance and zone multipliers represent distinct repetitions and have not counted the same repeated loads twice. OpenStudio Space#multiplier already reflects its zone multiplier.')
        end
      end
    end

    # Identify occupied spaces with no lighting or equipment design load.
    # @note General model completeness screening; no standard requirement applies.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_occupied_space_loads(category, name_only: false)
      controls_check(__method__, 'Occupied Space Load Coverage', category,
                     'Identify spaces with positive design occupancy but no effective lighting or other equipment loads, including inherited assignments.', name_only) do |result|
        operation_load_entries.group_by { |entry| entry[:space] }.each do |space, entries|
          next unless entries.any? { |entry| entry[:kind] == :people && entry[:amount].positive? }

          [:lights, :equipment].each do |kind|
            next if entries.any? { |entry| entry[:kind] == kind && entry[:amount].positive? }

            if kind == :lights
              controls_flag(result, space, :warning, 'The space has design occupants but no effective lighting load.',
                            fix: 'Verify direct and inherited lighting assignments and intended use. Add only missing lighting; document intentionally daylight-only occupied spaces.')
            else
              controls_flag(result, space, :warning, 'The space has design occupants but no effective equipment load.',
                            fix: 'Verify direct and inherited plug, process, and other equipment assignments. Add only missing loads; document intentionally equipment-free occupied spaces.')
            end
          end
        end
      end
    end

    # Compare occupant activity with an available space-type activity reference.
    # @note Typical-dataset comparison, not a standards requirement or occupant classification.
    # @param category [String] reporting category
    # @param template [String] typical-building reference dataset
    # @param tolerance [Numeric] allowed fractional departure from the reference range
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_occupant_activity(category, template = '90.1-2019', tolerance: 0.2, name_only: false)
      controls_check(__method__, 'Occupant Activity Schedules', category,
                     'Review effective activity schedules in W/person against available typical-dataset space-type activity ranges; unmatched occupant types remain unassessed.', name_only) do |result|
        controls_validate_number!('tolerance', tolerance)
        std = Standard.build(template)
        context = operation_context(result)
        context[:entries].select { |entry| entry[:kind] == :people && entry[:amount].positive? }.each do |entry|
          people = entry[:object]
          activity = people.activityLevelSchedule
          if activity.empty?
            controls_flag(result, people, :warning, "No effective occupant activity schedule is assigned in #{entry[:space].name}.",
                          fix: 'Assign an activity schedule in W/person appropriate to the occupants and their activities, directly or through inherited defaults.')
            next
          end
          type = entry[:space].spaceType
          data = type.empty? ? {} : std.space_type_get_standards_data(type.get)
          reference_name = data && data['occupancy_activity_schedule']
          records = (std.standards_data['schedules'] || []).select { |row| row['name'] == reference_name && !reference_name.nil? }
          reference = records.flat_map { |row| Array(row['values']) }
          unless !reference.empty? && reference.all? { |value| value.is_a?(Numeric) && value.finite? && value > 0 }
            controls_flag(result, people, :info, "No interpretable #{template} activity reference is available for #{entry[:space].name}; occupant-type matching was not assessed.",
                          fix: 'Verify the space-type classification or review the activity schedule against a documented occupant activity reference; do not infer occupant type from an unmatched schedule.')
            next
          end
          values = operation_profile(activity.get, context)
          next if values.nil?

          occupancy = operation_profile(operation_load_schedule(entry), context)
          next if occupancy.nil?

          active = values.each_with_index.filter_map { |value, index| value if occupancy[index] > 0 }
          next if active.empty? || active.all? { |value| value.between?(reference.min * (1 - tolerance), reference.max * (1 + tolerance)) }

          controls_flag(result, people, :warning, "Occupied-period activity in #{entry[:space].name} is #{active.minmax.join(' to ')} W/person, outside the selected typical activity range.",
                        actual: active.minmax, expected: reference.minmax,
                        fix: 'Review the occupant classification, activity schedule units, and occupied-period values against the typical reference. Preserve documented differences for children, sleeping occupants, exercise, or other distinct activities.')
        end
      end
    end

    # Report design and coincident occupancy with optional unique-population references.
    # @note Room capacities do not establish unique building population; no standard applies.
    # @param category [String] reporting category
    # @param population_limit [Numeric, nil] documented unique building population
    # @param shared_population_groups [Array<Hash>] groups with :spaces (names) and :population_limit
    # @param jump_fraction [Numeric] advisory one-timestep change as a fraction of design occupancy
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_occupancy_totals(category, population_limit: nil, shared_population_groups: [], jump_fraction: 0.5, name_only: false)
      controls_check(__method__, 'Occupancy Totals and Anomalies', category,
                     'Report multiplier-adjusted design and coincident occupancy, abrupt scheduled changes, and exceedances of explicitly supplied unique-population limits or shared-population groups.', name_only) do |result|
        controls_validate_number!('population_limit', population_limit) unless population_limit.nil?
        controls_validate_number!('jump_fraction', jump_fraction, maximum: 1)
        raise ArgumentError, 'shared_population_groups must be an array.' unless shared_population_groups.is_a?(Array)

        context = operation_context(result)
        entries = context[:entries].select { |entry| entry[:kind] == :people }
        design = entries.sum { |entry| entry[:amount] * entry[:factor] }
        total = operation_sum_profiles(entries, context)
        result.details = { design_people: design, coincident_peak_people: total&.max, population_limit: population_limit,
                           scope: 'All modeled spaces with People objects; design people are room capacities, not a unique population.' }
        simulation_flag(result, :info, "Design occupancy is #{design.round(2)} people; coincident scheduled peak is #{total.nil? ? 'unassessed' : total.max.round(2)}.",
                        actual: result.details,
                        fix: 'Review the occupancy totals with the building program and documented unique population; account for people moving between spaces before interpreting summed room capacities.')
        unless population_limit.nil? || total.nil? || total.max <= population_limit
          simulation_flag(result, :warning, 'Coincident scheduled occupancy exceeds the supplied unique building population.',
                          actual: total.max, expected: population_limit,
                          fix: 'Review occupant counts, multipliers, and movement between spaces. Correct unintended overlaps or revise the supplied population limit using documented operating assumptions.')
        end
        if total && design > 0
          changes = total.each_cons(2).map { |before, after| (after - before).abs }
          if changes.any? { |change| change > design * jump_fraction }
            simulation_flag(result, :warning, 'The scheduled building population changes abruptly between adjacent modeled timesteps.',
                            actual: changes.max, expected: design * jump_fraction,
                            fix: 'Review arrival, departure, and inter-space transfer schedules. Preserve intentional shift changes; remove artificial population jumps caused by overlapping or inconsistent schedules.')
          end
        end
        shared_population_groups.each do |group|
          raise ArgumentError, 'Each shared population group requires :spaces and :population_limit.' unless group.is_a?(Hash) && group[:spaces].is_a?(Array) && !group[:spaces].empty? && group.key?(:population_limit)

          controls_validate_number!('group population_limit', group[:population_limit])
          names = @model.getSpaces.map(&:nameString)
          raise ArgumentError, 'Shared population group contains an unknown space.' unless (group[:spaces] - names).empty?

          profile = operation_sum_profiles(entries.select { |entry| group[:spaces].include?(entry[:space].nameString) }, context)
          next if profile.nil? || profile.max <= group[:population_limit]

          simulation_flag(result, :warning, "Coincident occupancy in shared-population spaces #{group[:spaces].join(', ')} exceeds the supplied group population.",
                          actual: profile.max, expected: group[:population_limit],
                          fix: 'Coordinate the occupancy schedules of spaces sharing the same people, such as classrooms and a cafeteria; retain simultaneous use only when the documented group population supports it.')
        end
      end
    end
  end
end
