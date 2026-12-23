# Module to apply QAQC checks to a model
module OpenstudioStandards
  module QAQC
    # @!group Envelope

    # Check existing exterior constructions against representative standard targets.
    # @standards_reference ASHRAE 90.1-2013, Table 5.5.2 and Table G2.1.5(b)-(e);
    #   ICC IECC 2015, Tables R402.1.2 and R402.1.4
    # @note Opaque construction categories and reflectance targets are screening assumptions.
    #   Window targets require an identifiable category and applicable reference data.
    #   Window-to-wall ratio uses the model's exterior wall and vertical glazing areas,
    #   including space and subsurface multipliers.
    #   Spaces without a space type use the existing nonresidential assumption.
    # @param category [String] reporting category
    # @param target_standard [String] standard template
    # @param min_pass_pct [Double] allowed fractional decrease in relative mode
    # @param max_pass_pct [Double] allowed fractional increase in relative mode
    # @param comparison_mode [Symbol] :relative or :strict for ASHRAE 90.1
    # @param strict_tolerance [Numeric] allowed fractional difference for strict matching
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_envelope_conductance(category, target_standard, min_pass_pct: 0.2, max_pass_pct: 0.2,
                                        comparison_mode: :relative, strict_tolerance: StandardComparison::DEFAULT_STRICT_TOLERANCE, name_only: false)
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Envelope R-Value'
      result.category = category
      display_standard = target_standard.include?('90.1') ? "ASHRAE #{target_standard}" : target_standard
      result.description = if target_standard == 'ICC IECC 2015'
                             "Check the envelope against Tables R402.1.2 and R402.1.4 in #{display_standard} Residential Provisions."
                           elsif target_standard.include?('90.1-2013')
                             "Check the envelope against #{display_standard} Table 5.5.2, Table G2.1.5 b,c,d,e, and Section 5.5.3.1.1a. Reference roof and wall reflectances are 55% and 30%, respectively."
                           else
                             "Check the envelope against #{display_standard}. Reference roof and wall reflectances are 55% and 30%, respectively."
                           end
      return [result.name, result.category, result.description] if name_only

      begin
        StandardComparison.validate!(comparison_mode, strict_tolerance)
        if comparison_mode == :strict && !StandardComparison.ashrae_90_1?(target_standard)
          raise ArgumentError, 'Strict matching requires an ASHRAE 90.1 vintage.'
        end

        severity = :error
        if StandardComparison.ashrae_90_1?(target_standard)
          result.reference_basis = "Standard screening (#{target_standard}) - #{StandardComparison.label(comparison_mode, strict_tolerance)}"
          severity = comparison_mode == :strict ? :error : :warning
          min_pass_pct = max_pass_pct = strict_tolerance if comparison_mode == :strict
        end
        options = { mode: comparison_mode, severity: severity, min: min_pass_pct, max: max_pass_pct, standard: target_standard }
        std = Standard.build(target_standard)
        window_ratio = envelope_window_to_wall_ratio(@model)
        seen = {}

        @model.getSpaces.sort.each do |space|
          space_type = space.spaceType.is_initialized ? space.spaceType.get : nil
          space.surfaces.sort.each do |surface|
            next unless surface.outsideBoundaryCondition == 'Outdoors'

            ([surface] + surface.subSurfaces.to_a).each do |object|
              type = object.to_SubSurface.is_initialized ? object.to_SubSurface.get.subSurfaceType : surface.surfaceType
              construction = object.construction
              if construction.empty?
                result.flags << QAQCFlag.new(severity: :error, message: "#{object.name} in #{space.name} has no effective construction; it was not assessed.",
                                             object_type: object.to_SubSurface.is_initialized ? 'SubSurface' : 'Surface',
                                             object_name: object.name.to_s, check_method: result.check_method, standard: target_standard,
                                             fix: 'Assign a construction directly or through an applicable default construction set, then rerun the check.')
                next
              end
              construction = construction.get
              key = [space_type.nil? ? space.handle.to_s : space_type.handle.to_s, type, construction.handle.to_s]
              next if seen[key]

              seen[key] = true
              context = space_type.nil? ? space.name.to_s : space_type.name.to_s
              envelope_check_construction(result, std, space_type, construction, type, context, window_ratio, options)
            end
          end
        end
      rescue StandardError => e
        result.fail!(e)
        result.flags << QAQCFlag.new(severity: :info, message: e.backtrace.join("\n"), check_method: result.check_method) if @error_backtrace
      end
      result
    end

    # @api private
    def self.envelope_window_to_wall_ratio(model)
      wall_area = 0.0
      window_area = 0.0
      model.getSpaces.each do |space|
        space.surfaces.each do |surface|
          next unless surface.surfaceType == 'Wall' && surface.outsideBoundaryCondition == 'Outdoors'

          wall_area += surface.grossArea * space.multiplier
          surface.subSurfaces.each do |opening|
            next unless ['FixedWindow', 'OperableWindow', 'GlassDoor'].include?(opening.subSurfaceType)

            window_area += opening.grossArea * opening.multiplier * space.multiplier
          end
        end
      end
      wall_area.positive? ? 100.0 * window_area / wall_area : nil
    end

    # @api private
    def self.envelope_window_reference(std, space_type, construction, type, ratio, standard)
      records = std.standards_data['construction_properties']
      return [nil, 'reference construction data is unavailable'] unless records.respond_to?(:select)

      categories = records.select { |row| row['intended_surface_type'] == 'ExteriorWindow' }.map { |row| row['standards_construction_type'] }.uniq
      window_kind = type == 'FixedWindow' ? 'Fixed' : 'Operable'
      information = @model.getStandardsInformationConstructions.find { |item| item.construction == construction }
      frame = information&.fenestrationFrameType
      frame = frame.get if !frame.nil? && frame.is_initialized
      frame = nil if !frame.nil? && !frame.is_a?(String)
      fenestration = information&.fenestrationType
      fenestration = fenestration.get if !fenestration.nil? && fenestration.is_initialized
      category = if categories.include?(window_kind)
                   window_kind
                 elsif categories.include?("Metal framing, #{window_kind.downcase}")
                   if ['Metal Framing', 'Metal Framing with Thermal Break'].include?(frame)
                     "Metal framing, #{window_kind.downcase}"
                   elsif frame == 'Non-Metal Framing'
                     'Nonmetal framing, all'
                   end
                 elsif categories.include?('Nonmetal framing (all)')
                   if frame == 'Non-Metal Framing'
                     'Nonmetal framing (all)'
                   elsif ['Metal Framing', 'Metal Framing with Thermal Break'].include?(frame) && fenestration == 'Curtain Wall'
                     'Metal framing (curtainwall/storefront)'
                   end
                 elsif categories == ['Any Vertical Glazing']
                   'Any Vertical Glazing'
                 end
      return [nil, 'the required framing category (including curtain wall or storefront where applicable) is not identifiable from the construction'] if category.nil?

      building_category = if !space_type.nil? && !std.space_type_get_standards_data(space_type).nil? &&
                             std.space_type_get_standards_data(space_type)['is_residential'] == 'Yes'
                            'Residential'
                          else
                            'Nonresidential'
                          end
      climate = std.model_get_building_properties(@model)['climate_zone']
      climate_set = std.model_find_climate_zone_set(@model, climate)
      return [nil, 'the climate-zone reference is unavailable'] if climate_set.nil? || climate_set.empty?

      candidates = records.select do |row|
        (!row.key?('template') || row['template'] == standard || row['template'] == 'Any') &&
          row['intended_surface_type'] == 'ExteriorWindow' && row['standards_construction_type'] == category &&
          (row['building_category'] == building_category || row['building_category'] == 'Any')
      end
      matching = candidates.select { |row| row['climate_zone_set'] == climate_set }
      if matching.empty? && climate_set.match?(/[ABC]\z/)
        matching = candidates.select { |row| row['climate_zone_set'] == climate_set[0...-1] }
      end
      return [nil, "no #{category} reference was found for #{climate_set} and #{building_category}"] if matching.empty?

      if matching.any? { |row| !row['orientation'].nil? || !row['minimum_projection_factor'].nil? || !row['maximum_projection_factor'].nil? }
        return [nil, "the #{category} reference requires orientation or projection-factor applicability"]
      end

      if matching.any? { |row| !row['minimum_percent_of_surface'].nil? || !row['maximum_percent_of_surface'].nil? }
        return [nil, 'the window-to-wall ratio is unavailable'] if ratio.nil?

        matching = matching.select do |row|
          (row['minimum_percent_of_surface'].nil? || ratio >= row['minimum_percent_of_surface'].to_f) &&
            (row['maximum_percent_of_surface'].nil? || ratio <= row['maximum_percent_of_surface'].to_f)
        end
      end
      return [nil, "no #{category} reference applies to the model's window-to-wall ratio"] if matching.empty?

      values = matching.map { |row| [row['assembly_maximum_u_value'], row['assembly_maximum_solar_heat_gain_coefficient']] }.uniq
      return [nil, "multiple #{category} references apply"] unless values.size == 1

      [matching.first, nil]
    end

    # @api private
    def self.envelope_check_construction(result, std, space_type, construction, type, context, window_ratio, options)
      types = {
        'Wall' => ['ExteriorWall', 'SteelFramed', 0.30],
        'RoofCeiling' => ['ExteriorRoof', 'IEAD', 0.55],
        'Floor' => ['ExteriorFloor', 'Mass', 0.30],
        'Door' => ['ExteriorDoor', 'Swinging', 0.30],
        'Skylight' => ['Skylight', 'Glass with Curb', nil]
      }
      window = ['FixedWindow', 'OperableWindow'].include?(type)
      entry = types[type]
      unless window || entry
        envelope_unassessed(result, construction, "#{type} construction comparison is not supported", options[:standard],
                            fix: 'Review this construction type and its applicable reference requirements separately; this check does not support the comparison.')
        return
      end
      if window
        data, reason = envelope_window_reference(std, space_type, construction, type, window_ratio, options[:standard])
      else
        intended, construction_type, = entry
        climate = std.model_get_building_properties(@model)['climate_zone']
        climate_set = std.model_find_climate_zone_set(@model, climate)
        data = if climate_set.nil? || climate_set.empty?
                 nil
               elsif space_type.nil?
                 std.model_get_construction_properties(@model, intended, construction_type, 'Nonresidential')
               else
                 std.space_type_get_construction_properties(space_type, intended, construction_type)
               end
        reason = if climate_set.nil? || climate_set.empty?
                   'the climate-zone reference is unavailable'
                 elsif data.nil?
                   "no #{construction_type} #{intended} reference was found"
                 end
      end
      if data.nil?
        envelope_unassessed(result, construction, "#{type} construction #{construction.name} in #{context}: #{reason}", options[:standard],
                            fix: 'Verify the climate zone, construction classification, space-type assignments, and applicable reference record before comparing construction properties.')
        return
      end
      target_u = data['assembly_maximum_u_value']
      unless target_u.is_a?(Numeric) && target_u.finite? && target_u.positive?
        envelope_unassessed(result, construction, "#{type} in #{context}: reference U value is unavailable", options[:standard],
                            fix: 'Verify that the applicable construction reference supplies a positive assembly U value before comparing conductance.')
        return
      end

      glazing = window || type == 'Skylight'
      if glazing
        layered = construction.to_LayeredConstruction
        if layered.empty?
          envelope_unassessed(result, construction, "#{type} in #{context}: glazing construction is not layered", options[:standard],
                              fix: 'Verify the glazing representation and document its assembly properties separately if a supported layered construction is not appropriate.')
          return
        end
        layers = layered.get.layers.to_a
        u_si = OpenstudioStandards::Constructions.construction_get_conductance(layered.get)
        u_ip = OpenStudio.convert(u_si, 'W/m^2*K', 'Btu/ft^2*h*R').get
        envelope_compare_value(result, construction, 'U value', u_ip, target_u, 'Btu/ft^2*h*R', context, options)
        simple = layers.size == 1 ? layers.first.to_SimpleGlazing : nil
        if simple.nil? || simple.empty?
          envelope_unassessed(result, construction, "Assembly SHGC for #{construction.name} is unavailable for this glazing type; solar transmittance is not SHGC", options[:standard],
                              fix: 'Obtain assembly SHGC from appropriate glazing data or a separate calculation; do not substitute solar transmittance for SHGC.')
        elsif data['assembly_maximum_solar_heat_gain_coefficient'].is_a?(Numeric) &&
              data['assembly_maximum_solar_heat_gain_coefficient'].finite? &&
              data['assembly_maximum_solar_heat_gain_coefficient'].positive?
          envelope_compare_value(result, construction, 'SHGC', simple.get.solarHeatGainCoefficient,
                                 data['assembly_maximum_solar_heat_gain_coefficient'], nil, context, options)
        else
          envelope_unassessed(result, construction, "#{type} in #{context}: reference SHGC is unavailable", options[:standard],
                              fix: 'Verify the applicable fenestration reference record and its assembly SHGC before comparing solar heat gain.')
        end
      else
        conductance = construction.thermalConductance
        if conductance.empty? || conductance.get <= 0
          result.flags << QAQCFlag.new(severity: :error, message: "Can't calculate R value for #{construction.name}.",
                                       object_type: 'Construction', object_name: construction.name.to_s,
                                       check_method: result.check_method, standard: options[:standard],
                                       fix: 'Verify the construction layers, material resistance inputs, and positive thermal conductance before calculating assembly R value.')
          return
        end
        film = OpenstudioStandards::Constructions.film_coefficients_r_value(entry[0], true, true)
        r_ip = OpenStudio.convert((1.0 / conductance.get) + film, 'm^2*K/W', 'ft^2*h*R/Btu').get
        envelope_compare_value(result, construction, 'R value', r_ip, 1.0 / target_u, 'ft^2*h*R/Btu', context, options)
        return if options[:standard] == 'ICC IECC 2015'

        layered = construction.to_LayeredConstruction
        material = nil
        material = layered.get.layers.first.to_OpaqueMaterial if layered.is_initialized && !layered.get.layers.empty?
        if material.nil? || material.empty? || material.get.solarReflectance.empty?
          envelope_unassessed(result, construction, "Solar reflectance for #{construction.name} is unavailable", options[:standard],
                              fix: 'Obtain the exterior material\'s solar reflectance from product data or document the assembly reflectance separately before assessing it.')
        else
          envelope_compare_value(result, construction, 'Solar Reflectance', material.get.solarReflectance.get * 100,
                                 entry[2] * 100, '%', context, options)
        end
      end
    end

    # @api private
    def self.envelope_unassessed(result, construction, reason, standard, fix: nil)
      result.flags << QAQCFlag.new(severity: :info, message: "#{reason}; comparison was not assessed.",
                                   object_type: 'Construction', object_name: construction.name.to_s,
                                   check_method: result.check_method, standard: standard, fix: fix, suppress_fix: fix.nil?)
    end

    # @api private
    def self.envelope_compare_value(result, construction, label, actual, expected, units, context, options)
      return unless expected.is_a?(Numeric) && expected.finite? && expected.positive?

      if actual < expected * (1.0 - options[:min])
        direction = 'below'
        tolerance = options[:min]
      elsif actual > expected * (1.0 + options[:max])
        direction = 'above'
        tolerance = options[:max]
      else
        return
      end
      unit_text = units.nil? ? '' : " (#{units})"
      reference = options[:mode] == :strict ? 'expected' : 'typical'
      message = "#{label} of #{StandardComparison.display(actual, options[:mode], digits: 2)}#{unit_text} for #{construction.name} in #{context} is more than #{tolerance * 100} % #{direction} the #{reference} value of #{StandardComparison.display(expected, options[:mode], digits: 2)}#{unit_text}."
      result.flags << QAQCFlag.new(severity: options[:severity], message: message, object_type: 'Construction',
                                   object_name: construction.name.to_s, check_method: result.check_method,
                                   standard: options[:standard], actual_value: actual, expected_value: expected,
                                   fix: "Review the construction's #{label} inputs, assembly assumptions, and selected reference. Confirm that the difference is intentional, or correct the construction when matching is required.")
    end

    # Reviews exterior geometric shade transparency and reflectance availability.
    # @note This is an input-consistency check, not a standards requirement. A missing
    #   transmittance schedule means opaque; absent reflectance inputs use EnergyPlus defaults.
    #   Annual ScheduleRuleset and ScheduleConstant profiles and explicit sizing-day profiles
    #   are checked for always-transparent shades, not fraction bounds. Window shading
    #   controls and unsupported schedules are not assessed.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_exterior_shade_properties(category, name_only: false)
      controls_check(__method__, 'Exterior Shade Properties', category,
                     'Review geometric shade transparency and reflectance availability.', name_only) do |result|
        schedules = {}
        @model.getShadingSurfaces.sort.each do |shade|
          group = shade.shadingSurfaceGroup
          if group.empty?
            controls_flag(result, shade, :info, 'Shading surface has no group; exterior shade properties were not assessed.', fix: 'Assign the shading surface to the appropriate exterior shading group, then rerun the shade-property check.')
            next
          end
          next unless ['Site', 'Building', 'Space'].include?(group.get.shadingSurfaceType)

          schedule = shade.transmittanceSchedule
          if schedule.is_initialized && !schedules.key?(schedule.get.handle.to_s)
            schedules[schedule.get.handle.to_s] = true
            samples = controls_schedule_samples([schedule.get], result)
            if samples
              values = samples.flatten
              ruleset = schedule.get.to_ScheduleRuleset
              if ruleset.is_initialized
                sch = ruleset.get
                values += sch.summerDesignDaySchedule.values.to_a unless sch.isSummerDesignDayScheduleDefaulted
                values += sch.winterDesignDaySchedule.values.to_a unless sch.isWinterDesignDayScheduleDefaulted
              end
              if values.all? { |value| value == 1 }
                controls_flag(result, schedule.get, :info, 'Shade is fully transparent in all assessed annual and explicit design-day profiles; confirm this is intentional.', fix: 'Confirm that the shade is intentionally transparent throughout the assessed periods; otherwise correct its transmittance schedule.')
              end
            end
          end
          construction = shade.construction
          next if construction.empty?

          layered = construction.get.to_LayeredConstruction
          if layered.empty? || layered.get.layers.empty?
            controls_flag(result, shade, :info, 'Shade construction reflectance could not be assessed for this construction type.', fix: 'Verify shade reflectance using construction data supported by this check or document the properties separately.')
            next
          end
          exterior = layered.get.layers.first.to_OpaqueMaterial
          if exterior.empty?
            controls_flag(result, shade, :info, 'Shade reflectance could not be assessed from a non-opaque outer material.', fix: 'Verify the shade\'s outer-layer material and its reflectance inputs; document non-opaque material properties separately.')
            next
          end
          [:solarReflectance, :visibleReflectance].each do |property|
            value = exterior.get.public_send(property)
            if value.empty?
              controls_flag(result, shade, :info, "Shade #{property} is unavailable; EnergyPlus default reflectance may apply.", fix: 'Set the missing shade reflectance property explicitly, or document why the EnergyPlus default is appropriate.')
            end
          end
        end
      end
    end

    # Checks whether space constructions or assigned internal mass include heat storage.
    # @note This is an advisory, not a standard requirement or a thermal-mass adequacy
    #   calculation. StandardOpaqueMaterial capacity is thickness * density * specific heat.
    #   Massless materials and air gaps contribute no modeled heat capacity; other layers,
    #   special constructions, and zone capacitance multipliers are explicitly unassessed.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_thermal_mass(category, name_only: false)
      controls_check(__method__, 'Thermal Mass Coverage', category,
                     'Review evidence of explicit heat-storage materials in space surfaces and assigned internal mass.', name_only) do |result|
        @model.getSpaces.sort.each do |space|
          constructions = space.surfaces.select { |surface| surface.netArea > 0 }.map(&:construction)
          masses = space.internalMass.to_a.dup
          masses += space.spaceType.get.internalMass.to_a if space.spaceType.is_initialized
          masses.uniq! { |mass| mass.handle.to_s }
          masses.each do |mass|
            next if mass.multiplier <= 0

            area = mass.internalMassDefinition.getSurfaceArea(space.floorArea, space.numberOfPeople)
            constructions << mass.internalMassDefinition.construction if area > 0
          end
          known_mass = false
          unassessed = []
          unassessed << 'no assigned surfaces or internal mass' if constructions.empty?
          constructions.each do |optional|
            if optional.empty?
              unassessed << 'missing construction'
              next
            end
            construction = optional.get.to_LayeredConstruction
            if construction.empty? || construction.get.layers.empty?
              unassessed << "#{optional.get.name} (#{optional.get.iddObjectType.valueName})"
              next
            end
            construction.get.layers.each do |layer|
              opaque = layer.to_StandardOpaqueMaterial
              if opaque.is_initialized
                material = opaque.get
                properties = [material.thickness, material.density, material.specificHeat]
                if properties.any? { |value| !value.finite? || value <= 0 }
                  controls_flag(result, material, :warning, "#{space.name}: thermal-mass material has nonpositive or invalid thickness, density, or specific heat.", fix: 'Correct the affected material\'s thickness, density, or specific heat using valid product data, then rerun the thermal-mass check.')
                  unassessed << material.name.to_s
                else
                  known_mass = true
                end
              elsif layer.to_MasslessOpaqueMaterial.empty? && layer.to_AirGap.empty?
                unassessed << "#{layer.name} (#{layer.iddObjectType.valueName})"
              end
            end
          end
          unassessed.uniq!
          detail = unassessed.first(3).join(', ')
          detail += ', and others' if unassessed.size > 3
          if !known_mass
            suffix = unassessed.empty? ? 'Only assessed massless materials were found.' : "Could not assess: #{detail}."
            controls_flag(result, space, :info, "No explicit heat-storage material was identified in space surfaces or assigned internal mass. #{suffix} This does not establish a model defect.", fix: 'Confirm whether the affected space intentionally uses only massless constructions. Add representative heat-storage materials or internal mass only when supported by the building construction.')
          elsif !unassessed.empty?
            controls_flag(result, space, :info, "Heat-storage material is present, but some constructions or material types could not be assessed: #{detail}.", fix: 'Review the listed unsupported constructions or materials separately to confirm their heat-storage contribution; retain valid heat-storage materials already present.')
          end
        end
      end
    end

    # Reviews recorded evidence of thermal bridging treatment without inferring compliance.
    # @note This is an advisory, not a standards determination. BTAP uses the building
    #   psi_quality feature as evidence that its TBD processing was run. Its presence does
    #   not prove derating was applied or complete; absence does not prove bridging is missing.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_thermal_bridging(category, name_only: false)
      controls_check(__method__, 'Thermal Bridging Evidence', category,
                     'Review recorded evidence that envelope thermal bridging was considered.', name_only) do |result|
        building = @model.building
        if building.empty?
          result.flags << QAQCFlag.new(severity: :info, check_method: result.check_method,
                                       message: 'No Building object is available; thermal-bridging evidence was not assessed.',
                                       fix: 'Provide the Building object and associated construction information before reviewing thermal-bridge treatment.')
          next
        end
        if building.get.hasAdditionalProperties && building.get.additionalProperties.hasFeature('psi_quality')
          controls_flag(result, building.get, :info, 'BTAP/TBD psi_quality metadata is present, indicating thermal-bridge processing was recorded; verify actual treatment and completeness.', fix: 'Review the recorded BTAP/TBD processing and confirm that the intended assemblies and junctions actually include thermal-bridge effects.')
        else
          controls_flag(result, building.get, :info, 'No BTAP/TBD psi_quality marker was found. Thermal bridging may be included in effective construction properties or handled externally; review documentation.', fix: 'Document thermal-bridge effects already included in effective construction properties or external calculations. If they are not represented, use the tbd gem to apply them.')
        end
      end
    end
  end
end
