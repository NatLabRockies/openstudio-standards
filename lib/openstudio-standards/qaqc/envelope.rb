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

    # Check effective constructions independently of standards comparisons.
    # @note Model input completeness; no standard requirement applies.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_construction_completeness(category, name_only: false)
      controls_check(__method__, 'Construction Completeness', category,
                     'Review effective surface, subsurface, interior partition, and internal-mass constructions, including unsupported assemblies.', name_only) do |result|
        objects = @model.getSurfaces + @model.getSubSurfaces + @model.getInteriorPartitionSurfaces
        objects += @model.getInternalMasss.map(&:internalMassDefinition).uniq
        objects.sort.each do |object|
          construction = object.construction
          if construction.empty?
            controls_flag(result, object, :error, 'No effective construction is assigned.',
                          fix: 'Assign an appropriate construction directly or through an applicable default construction set; retain intentionally unused internal-mass definitions only when documented.')
            next
          end
          construction = construction.get
          layered = construction.to_LayeredConstruction
          if layered.is_initialized
            if layered.get.layers.empty?
              controls_flag(result, object, :error, "Construction #{construction.name} has no material layers.",
                            fix: 'Add appropriate layers in the correct order or assign a complete construction for this surface or internal mass.')
            end
          elsif construction.to_FFactorGroundFloorConstruction.empty? && construction.to_CFactorUndergroundWallConstruction.empty? &&
                construction.to_ConstructionAirBoundary.empty?
            controls_flag(result, object, :info, "Construction #{construction.name} uses an unsupported assembly type; its completeness was not assessed.",
                          fix: 'Review the assembly and its required inputs using the applicable simulation documentation; retain valid specialized construction types.')
          end
        end
      end
    end

    # Review physical properties of supported envelope materials and ground-factor constructions.
    # @note Physical input screening, not a standards requirement or an exhaustive material validator.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_envelope_material_validity(category, name_only: false)
      controls_check(__method__, 'Envelope Material and Construction Validity', category,
                     'Review supported material physical and optical properties and ground-factor construction inputs; identify unsupported materials.', name_only) do |result|
        @model.getMaterials.sort.each do |base|
          envelope_input_material(result, base)
        end
        @model.getFFactorGroundFloorConstructions.sort.each do |construction|
          envelope_input_values(result, construction, { fFactor: :positive, area: :positive, perimeterExposed: :nonnegative })
        end
        @model.getCFactorUndergroundWallConstructions.sort.each do |construction|
          envelope_input_values(result, construction, { cFactor: :positive, height: :positive })
        end
      end
    end

    # Screen surface exposure settings against boundary condition and orientation.
    # @note Exposure can be intentionally sheltered; no standard requirement applies.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_surface_exposure_consistency(category, name_only: false)
      controls_check(__method__, 'Surface Exposure Consistency', category,
                     'Review sun and wind exposure settings alongside surface boundary conditions, type, and orientation.', name_only) do |result|
        @model.getSurfaces.sort.each do |surface|
          boundary = surface.outsideBoundaryCondition
          if ['Adiabatic', 'Surface', 'Ground', 'Foundation', 'GroundFCfactorMethod'].include?(boundary) || boundary.start_with?('GroundSlab', 'GroundBasement')
            next if surface.sunExposure == 'NoSun' && surface.windExposure == 'NoWind'

            controls_flag(result, surface, :warning, "A #{boundary} surface has sun or wind exposure enabled; review whether the setting is applicable.",
                          fix: 'Verify the boundary condition and exposure settings. Use NoSun and NoWind for an intended internal or ground-contact surface, while retaining documented special cases.')
          elsif boundary == 'Outdoors'
            if surface.surfaceType == 'RoofCeiling' && (surface.sunExposure == 'NoSun' || surface.windExposure == 'NoWind')
              controls_flag(result, surface, :info, 'An outdoor roof or ceiling has sun or wind exposure disabled; it may be intentionally sheltered.',
                            fix: 'Review the roof geometry, shading, and exposure assumptions; enable exposure only when appropriate for the actual exterior surface.')
            end
            tilt = surface.tilt * 180.0 / Math::PI
            if (surface.surfaceType == 'RoofCeiling' && tilt > 135.0) || (surface.surfaceType == 'Floor' && tilt < 45.0)
              controls_flag(result, surface, :warning, "Outdoor #{surface.surfaceType} orientation is unusual (tilt #{tilt.round(1)} degrees).",
                            actual: tilt,
                            fix: 'Review surface vertex order, type, and boundary condition in the geometry model; retain intentional unusual orientations.')
            end
          end
        end
      end
    end

    # Review window shading-control references and supported device/control combinations.
    # @note Control consistency screening; no standard requirement applies.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_window_shading_controls(category, name_only: false)
      controls_check(__method__, 'Window Shading Controls', category,
                     'Review window shading devices, served openings, schedule references, and control settings.', name_only) do |result|
        @model.getShadingControls.sort.each do |control|
          windows = control.subSurfaces
          if windows.empty?
            controls_flag(result, control, :info, 'No window or glass door references this shading control.',
                          fix: 'Connect the control to its intended exterior glazing or remove it only if the control is unused.')
          end
          windows.each do |window|
            next if ['FixedWindow', 'OperableWindow', 'GlassDoor'].include?(window.subSurfaceType) && window.outsideBoundaryCondition == 'Outdoors'

            controls_flag(result, window, :warning, "Shading control #{control.name} is attached to a non-exterior window or a non-glazed opening.",
                          fix: 'Verify the opening type and boundary condition; connect window shading controls to the intended exterior windows or glass doors.')
          end
          if control.isControlTypeValueRequiringSchedule && control.schedule.empty?
            controls_flag(result, control, :error, 'The selected shading control requires a schedule, but none is assigned.',
                          fix: 'Assign a schedule compatible with the selected shading control, or choose the intended non-scheduled control type.')
          elsif !control.isControlTypeValueAllowingSchedule && control.schedule.is_initialized
            controls_flag(result, control, :warning, 'The assigned schedule is not used by the selected shading control type.',
                          fix: 'Review the control type and schedule intent; use a compatible scheduled control or remove only the unintended schedule.')
          end
          if control.isControlTypeValueNeedingSetpoint1 && control.setpoint.empty?
            controls_flag(result, control, :error, 'The selected shading control requires a first setpoint.',
                          fix: 'Provide the first control setpoint in the units required by the selected shading control type.')
          end
          if control.isControlTypeValueNeedingSetpoint2 && control.setpoint2.empty?
            controls_flag(result, control, :error, 'The selected shading control requires a second setpoint.',
                          fix: 'Provide the second control setpoint in the units required by the selected shading control type.')
          end
          if control.typeofSlatAngleControlforBlinds == 'ScheduledSlatAngle' && control.isTypeValueAllowingSlatAngleControl && control.slatAngleSchedule.empty?
            controls_flag(result, control, :error, 'Scheduled blind slat-angle control has no slat-angle schedule.',
                          fix: 'Assign the intended slat-angle schedule in degrees or select the intended non-scheduled slat-angle control.')
          end
          if control.shadingType == 'ExteriorScreen' && !['AlwaysOn', 'AlwaysOff', 'OnIfScheduleAllows'].include?(control.shadingControlType)
            controls_flag(result, control, :error, 'Exterior screens use an incompatible shading control type.',
                          fix: 'Choose AlwaysOn, AlwaysOff, or OnIfScheduleAllows for the exterior screen, or select the intended shading device.')
          end
          if control.shadingControlType == 'OnIfHighGlare' && !control.glareControlIsActive
            controls_flag(result, control, :warning, 'Glare-based shading is selected but glare control is not active.',
                          fix: 'Enable the intended glare control and verify daylighting inputs, or select the intended shading control type.')
          end
          envelope_input_shading_device(result, control)
        end
      end
    end

    # Review ground boundary conditions against supported ground treatments and inputs.
    # @note Applicability screening only; detailed soil and foundation behavior is not assessed.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_ground_model_applicability(category, name_only: false)
      controls_check(__method__, 'Ground Model Applicability', category,
                     'Review ground-contact surface types, foundation references, factor constructions, and unused or unsupported ground inputs.', name_only) do |result|
        @model.getSurfaces.sort.each do |surface|
          boundary = surface.outsideBoundaryCondition
          construction = surface.construction
          factor_floor = construction.is_initialized && construction.get.to_FFactorGroundFloorConstruction.is_initialized
          factor_wall = construction.is_initialized && construction.get.to_CFactorUndergroundWallConstruction.is_initialized
          if boundary == 'Foundation'
            if surface.adjacentFoundation.empty?
              controls_flag(result, surface, :error, 'A Foundation boundary has no associated foundation model.',
                            fix: 'Connect the intended FoundationKiva object or use the ground boundary appropriate to the modeled heat-transfer method.')
            end
            if !['Floor', 'Wall'].include?(surface.surfaceType)
              controls_flag(result, surface, :warning, 'A Foundation boundary is assigned to a surface that is not a floor or wall.',
                            fix: 'Review the foundation surface type and geometry; apply the foundation method to the intended slab and below-grade walls.')
            end
          elsif boundary == 'GroundFCfactorMethod'
            valid = (surface.surfaceType == 'Floor' && factor_floor) || (surface.surfaceType == 'Wall' && factor_wall)
            unless valid || construction.empty?
              controls_flag(result, surface, :error, 'The ground F/C-factor boundary does not match an F-factor floor or C-factor wall construction.',
                            fix: 'Assign an F-factor construction to the ground-contact floor or a C-factor construction to the underground wall, or choose the appropriate boundary method.')
            end
          end
          if (factor_floor || factor_wall) && boundary != 'GroundFCfactorMethod'
            controls_flag(result, surface, :warning, 'A ground F/C-factor construction is assigned without the matching ground F/C-factor boundary.',
                          fix: 'Review the intended ground heat-transfer method and make the surface boundary and construction representation consistent.')
          end
          if boundary != 'Foundation' && surface.adjacentFoundation.is_initialized
            controls_flag(result, surface, :warning, 'A foundation model is attached to a surface using a different boundary method.',
                          fix: 'Review the intended ground treatment; remove a stale foundation reference or restore the Foundation boundary when appropriate.')
          end
          if boundary.start_with?('GroundSlab', 'GroundBasement')
            controls_flag(result, surface, :info, "Ground preprocessor boundary #{boundary} requires separately generated ground temperatures; the preprocessor inputs were not assessed.",
                          fix: 'Verify the matching slab or basement preprocessor workflow and generated ground-temperature inputs for this surface.')
            wrong_type = (boundary.start_with?('GroundSlab') && surface.surfaceType != 'Floor') ||
                         (boundary.start_with?('GroundBasement') && boundary.include?('Wall') && surface.surfaceType != 'Wall') ||
                         (boundary.start_with?('GroundBasement') && boundary.include?('Floor') && surface.surfaceType != 'Floor')
            if wrong_type
              controls_flag(result, surface, :warning, 'The preprocessor boundary is inconsistent with the surface type.',
                            fix: 'Assign the slab or basement floor/wall boundary to the corresponding surface type after verifying the geometry and ground model.')
            end
          end
          perimeter = surface.surfacePropertyExposedFoundationPerimeter
          if perimeter.is_initialized && (boundary != 'Foundation' || surface.surfaceType != 'Floor')
            controls_flag(result, surface, :info, 'An exposed foundation perimeter is assigned outside a Foundation floor; its use was not assessed.',
                          fix: 'Review whether the perimeter belongs to a Kiva foundation floor and remove or relocate it only if it is unused.')
          end
        end
        ground = @model.getSurfaces.select { |surface| surface.outsideBoundaryCondition == 'Ground' }
        if !ground.empty? && @model.getOptionalSiteGroundTemperatureBuildingSurface.empty?
          simulation_flag(result, :info, 'Ground-contact surfaces use the simulation default ground temperatures; site-specific ground temperatures were not assessed.',
                          fix: 'Review the ground-temperature assumptions for the intended site and slab or basement treatment; document defaults when they are appropriate.')
        end
        factors = @model.getSurfaces.select { |surface| surface.outsideBoundaryCondition == 'GroundFCfactorMethod' }
        if !factors.empty? && @model.getOptionalSiteGroundTemperatureFCfactorMethod.empty?
          simulation_flag(result, :info, 'F/C-factor ground surfaces have no explicit F/C-factor ground-temperature object; the simulation default was not assessed.',
                          fix: 'Review the F/C-factor ground-temperature assumptions and provide site-specific inputs when needed; document intentional defaults.')
        end
        { @model.getOptionalSiteGroundTemperatureBuildingSurface => ground,
          @model.getOptionalSiteGroundTemperatureFCfactorMethod => factors }.each do |optional, surfaces|
          next if optional.empty? || !surfaces.empty?

          temperature = optional.get
          months = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December']
          next if months.all? { |month| temperature.public_send("is#{month}GroundTemperatureDefaulted") }

          controls_flag(result, temperature, :info, 'Explicit ground-temperature inputs have no matching ground surface boundary; other uses were not assessed.',
                        fix: 'Review the intended ground boundary and any other uses of these temperatures; remove inputs only when they are confirmed to be unused.')
        end
        @model.getFoundationKivas.sort.each do |foundation|
          next if foundation.surfaces.any? { |surface| surface.outsideBoundaryCondition == 'Foundation' }

          controls_flag(result, foundation, :info, 'This foundation model is not used by a surface with a Foundation boundary.',
                        fix: 'Connect the foundation to its intended floor and wall surfaces, or remove it only if it is unused.')
        end
      end
    end

    # @api private
    def self.envelope_input_number(value)
      return value if value.is_a?(Numeric)
      return value.get if value.respond_to?(:is_initialized) && value.is_initialized

      nil
    end
    private_class_method :envelope_input_number

    # @api private
    def self.envelope_input_values(result, object, properties)
      properties.each do |name, rule|
        value = envelope_input_number(object.public_send(name))
        next if value.nil?

        valid = value.finite? && case rule
                                 when :positive then value > 0
                                 when :nonnegative then value >= 0
                                 when :fraction then value.between?(0, 1)
                                 end
        next if valid

        controls_flag(result, object, :error, "#{name} has an invalid #{rule} value (#{value}).",
                      actual: value,
                      fix: 'Correct the affected material or construction property using physically valid product data and the field units; rerun the input checks.')
      end
    end
    private_class_method :envelope_input_values

    # @api private
    def self.envelope_input_optical_pairs(result, object, pairs)
      pairs.each do |transmittance, reflectance|
        trans = envelope_input_number(object.public_send(transmittance))
        reflect = envelope_input_number(object.public_send(reflectance))
        next if trans.nil? || reflect.nil? || !trans.finite? || !reflect.finite?
        next unless trans.between?(0, 1) && reflect.between?(0, 1) && trans + reflect > 1.000001

        controls_flag(result, object, :error, "#{transmittance} plus #{reflectance} exceeds 1.",
                      actual: trans + reflect, expected: 1.0,
                      fix: 'Correct the optical transmittance and reflectance or emissivity using consistent product data; their sum for the same radiation band and side cannot exceed one.')
      end
    end
    private_class_method :envelope_input_optical_pairs

    # @api private
    def self.envelope_input_material(result, base)
      types = [:StandardOpaqueMaterial, :MasslessOpaqueMaterial, :AirGap, :SimpleGlazing, :StandardGlazing, :Shade, :Blind, :Screen, :Gas, :GasMixture]
      type = types.find { |name| base.public_send("to_#{name}").is_initialized }
      if type.nil?
        controls_flag(result, base, :info, 'This material type is not supported by the physical-property screen; its properties were not assessed.',
                      fix: 'Validate this material type and its applicable thermal and optical inputs separately using product and simulation documentation.')
        return
      end
      material = base.public_send("to_#{type}").get
      common = { thermalAbsorptance: :fraction, solarAbsorptance: :fraction, visibleAbsorptance: :fraction }
      case type
      when :StandardOpaqueMaterial
        envelope_input_values(result, material, { thickness: :positive, conductivity: :positive, density: :positive, specificHeat: :positive }.merge(common))
      when :MasslessOpaqueMaterial
        envelope_input_values(result, material, { thermalResistance: :positive }.merge(common))
      when :AirGap
        envelope_input_values(result, material, { thermalResistance: :positive })
      when :SimpleGlazing
        envelope_input_values(result, material, { uFactor: :positive, solarHeatGainCoefficient: :fraction, visibleTransmittance: :fraction })
      when :StandardGlazing
        properties = { thickness: :positive, conductivity: :positive, infraredTransmittanceatNormalIncidence: :fraction,
                       frontSideInfraredHemisphericalEmissivity: :fraction, backSideInfraredHemisphericalEmissivity: :fraction }
        if material.opticalDataType == 'SpectralAverage'
          optical = [:solarTransmittanceatNormalIncidence, :frontSideSolarReflectanceatNormalIncidence, :backSideSolarReflectanceatNormalIncidence,
                     :visibleTransmittanceatNormalIncidence, :frontSideVisibleReflectanceatNormalIncidence, :backSideVisibleReflectanceatNormalIncidence]
          properties.merge!(optical.to_h { |name| [name, :fraction] })
          pairs = [[:solarTransmittanceatNormalIncidence, :frontSideSolarReflectanceatNormalIncidence],
                   [:solarTransmittanceatNormalIncidence, :backSideSolarReflectanceatNormalIncidence],
                   [:visibleTransmittanceatNormalIncidence, :frontSideVisibleReflectanceatNormalIncidence],
                   [:visibleTransmittanceatNormalIncidence, :backSideVisibleReflectanceatNormalIncidence]]
          envelope_input_optical_pairs(result, material, pairs)
          if optical.any? { |name| material.public_send(name).empty? }
            controls_flag(result, material, :info, 'Some spectral-average optical inputs are absent; their physical validity was not assessed.',
                          fix: 'Verify the required solar and visible glazing inputs or use the intended supported optical-data representation.')
          end
        else
          controls_flag(result, material, :info, "Optical data type #{material.opticalDataType} was not assessed.",
                        fix: 'Validate the spectral or angle-dependent glazing data separately using the applicable optical-data documentation.')
        end
        envelope_input_values(result, material, properties)
        envelope_input_optical_pairs(result, material, [[:infraredTransmittanceatNormalIncidence, :frontSideInfraredHemisphericalEmissivity],
                                                        [:infraredTransmittanceatNormalIncidence, :backSideInfraredHemisphericalEmissivity]])
      when :Shade
        envelope_input_values(result, material, { thickness: :positive, conductivity: :positive, solarTransmittance: :fraction,
                                                  solarReflectance: :fraction, visibleTransmittance: :fraction, visibleReflectance: :fraction,
                                                  thermalHemisphericalEmissivity: :fraction, thermalTransmittance: :fraction })
        envelope_input_optical_pairs(result, material, [[:solarTransmittance, :solarReflectance], [:visibleTransmittance, :visibleReflectance],
                                                        [:thermalTransmittance, :thermalHemisphericalEmissivity]])
      when :Blind
        properties = { slatWidth: :positive, slatSeparation: :positive, slatThickness: :positive, slatConductivity: :positive }
        pairs = []
        ['BeamSolar', 'DiffuseSolar', 'BeamVisible', 'DiffuseVisible'].each do |band|
          transmittance = :"slat#{band}Transmittance"
          properties[transmittance] = :fraction
          ['front', 'back'].each do |side|
            reflectance = :"#{side}SideSlat#{band}Reflectance"
            properties[reflectance] = :fraction
            pairs << [transmittance, reflectance]
          end
        end
        properties[:slatInfraredHemisphericalTransmittance] = :fraction
        [:frontSideSlatInfraredHemisphericalEmissivity, :backSideSlatInfraredHemisphericalEmissivity].each do |emissivity|
          properties[emissivity] = :fraction
          pairs << [:slatInfraredHemisphericalTransmittance, emissivity]
        end
        envelope_input_values(result, material, properties)
        envelope_input_optical_pairs(result, material, pairs)
      when :Screen
        envelope_input_values(result, material, { screenMaterialDiameter: :positive, screenMaterialSpacing: :positive,
                                                  conductivity: :positive, diffuseSolarReflectance: :fraction, diffuseVisibleReflectance: :fraction,
                                                  thermalHemisphericalEmissivity: :fraction })
        if material.screenMaterialDiameter > material.screenMaterialSpacing
          controls_flag(result, material, :error, 'The screen material diameter exceeds its spacing.',
                        actual: material.screenMaterialDiameter, expected: material.screenMaterialSpacing,
                        fix: 'Correct screen wire diameter and spacing using the manufacturer data; diameter must not exceed spacing.')
        end
      when :Gas, :GasMixture
        envelope_input_values(result, material, { thickness: :positive })
        controls_flag(result, material, :info, 'Gas-layer thickness was screened, but gas composition and temperature-dependent properties were not assessed.',
                      fix: 'Review the gas mixture and temperature-dependent properties separately against the material specification and simulation documentation.')
      end
    end
    private_class_method :envelope_input_material

    # @api private
    def self.envelope_input_shading_device(result, control)
      type = control.shadingType
      material = control.shadingMaterial
      construction = control.construction
      if construction.empty? && material.empty?
        controls_flag(result, control, :error, 'The shading control has neither a shading construction nor a shading material.',
                      fix: 'Assign the compatible shading material or construction required by the selected shading type.')
        return
      end
      if construction.is_initialized
        layers = construction.get.layers
        if type == 'SwitchableGlazing'
          if layers.none? { |layer| layer.to_Glazing.is_initialized }
            controls_flag(result, control, :warning, 'Switchable glazing construction has no recognized glazing layer.',
                          fix: 'Use a compatible switchable glazing construction and verify both clear and switched optical properties.')
          end
        else
          required = if type.include?('Blind')
                       :Blind
                     elsif type.include?('Screen')
                       :Screen
                     else
                       :Shade
                     end
          positions = layers.each_index.select { |index| layers[index].public_send("to_#{required}").is_initialized }
          if positions.empty?
            controls_flag(result, control, :error, "The shading construction has no #{required} layer for #{type}.",
                          fix: 'Assign a construction with the shading device type and layer arrangement required by the selected shading control.')
          elsif type.start_with?('BetweenGlass') && positions.none? { |index| index.positive? && index < layers.size - 1 }
            controls_flag(result, control, :warning, 'The between-glass shading device is not between construction layers.',
                          fix: 'Review the construction layer sequence and place the intended shading device between appropriate glazing layers.')
          end
        end
        return
      end
      required = if type.include?('Blind')
                   :Blind
                 elsif type.include?('Screen')
                   :Screen
                 else
                   :Shade
                 end
      invalid = type == 'SwitchableGlazing' || type.start_with?('BetweenGlass') || material.get.public_send("to_#{required}").empty?
      return unless invalid

      controls_flag(result, control, :error, "The shading material is incompatible with #{type}.",
                    fix: 'Select the shading material required by the chosen device type; between-glass and switchable glazing controls require a compatible construction.')
    end
    private_class_method :envelope_input_shading_device
  end
end
