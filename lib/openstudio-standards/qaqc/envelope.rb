# Module to apply QAQC checks to a model
module OpenstudioStandards
  module QAQC
    # @!group Envelope

    # Check the envelope conductance against a standard
    #
    # @standards_reference ASHRAE 90.1-2013, Table 5.5.2: Building Envelope Requirements, Table
    #   G2.1.5(b)-(e): Climate zone-specific baseline envelope reflectance values, Section 5.5.3.1.1a:
    #   (for 'ICC IECC 2015', see Tables R402.1.2 and R402.1.4 Residential Provisions instead)
    # @param category [String] category to bin this check into
    # @param target_standard [String] standard template, e.g. '90.1-2013'
    # @param min_pass_pct [Double] threshold for throwing an error for percent difference
    # @param max_pass_pct [Double] threshold for throwing an error for percent difference
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    # @todo unique tolerance ranges for conductance, reflectance, and shgc
    def self.check_envelope_conductance(category, target_standard, min_pass_pct: 0.2, max_pass_pct: 0.2, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Envelope R-Value'
      result.category = category
      if target_standard == 'ICC IECC 2015'
        dislay_standard = target_standard
        result.description = "Check envelope against Table R402.1.2 and R402.1.4 in #{dislay_standard} Residential Provisions."
      elsif target_standard.include?('90.1-2013')
        display_standard = "ASHRAE #{target_standard}"
        result.description = "Check envelope against #{display_standard} Table 5.5.2, Table G2.1.5 b,c,d,e, Section 5.5.3.1.1a. Roof reflectance of 55%, wall reflectance of 30%."
      else
        # @todo could add more elsifs if want to dsiplay tables and sections for additional 90.1 standards
        if target_standard.include?('90.1')
          display_standard = "ASHRAE #{target_standard}"
        else
          display_standard = target_standard
        end
        result.description = "Check envelope against #{display_standard}. Roof reflectance of 55%, wall reflectance of 30%."
      end

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      std = Standard.build(target_standard)
      check_method = 'check_envelope_conductance'

      # list of surface types to identify for each space type for surfaces and sub-surfaces
      construction_type_array = []
      construction_type_array << ['ExteriorWall', 'SteelFramed']
      construction_type_array << ['ExteriorRoof', 'IEAD']
      construction_type_array << ['ExteriorFloor', 'Mass']
      construction_type_array << ['ExteriorDoor', 'Swinging']
      construction_type_array << ['ExteriorWindow', 'Metal framing (all other)']
      construction_type_array << ['Skylight', 'Glass with Curb']
      # overhead door doesn't show in list, or glass door

      begin
        # loop through all space types used in the model
        @model.getSpaceTypes.sort.each do |space_type|
          next if space_type.floorArea <= 0

          space_type_const_properties = {}
          construction_type_array.each do |const_type|
            # gather data for exterior wall
            intended_surface_type = const_type[0]
            standards_construction_type = const_type[1]
            space_type_const_properties[intended_surface_type] = {}
            data = std.space_type_get_construction_properties(space_type, intended_surface_type, standards_construction_type)
            if data.nil?
              puts "lookup for #{target_standard},#{intended_surface_type},#{standards_construction_type}"
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :error,
                message: "Didn't find construction for #{standards_construction_type} #{intended_surface_type} for #{space_type.name}.",
                object_type: 'SpaceType',
                object_name: space_type.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            elsif ['ExteriorWall', 'ExteriorFloor', 'ExteriorDoor'].include? intended_surface_type
              space_type_const_properties[intended_surface_type]['u_value'] = data['assembly_maximum_u_value']
              space_type_const_properties[intended_surface_type]['reflectance'] = 0.30 # hard coded value
            elsif intended_surface_type == 'ExteriorRoof'
              space_type_const_properties[intended_surface_type]['u_value'] = data['assembly_maximum_u_value']
              space_type_const_properties[intended_surface_type]['reflectance'] = 0.55 # hard coded value
            else
              space_type_const_properties[intended_surface_type]['u_value'] = data['assembly_maximum_u_value']
              space_type_const_properties[intended_surface_type]['shgc'] = data['assembly_maximum_solar_heat_gain_coefficient']
            end
          end

          # make array of construction details for surfaces
          surface_details = []
          missing_surface_constructions = []
          sub_surface_details = []
          missing_sub_surface_constructions = []

          # loop through spaces
          space_type.spaces.each do |space|
            space.surfaces.each do |surface|
              next if surface.outsideBoundaryCondition != 'Outdoors'

              if surface.construction.is_initialized
                surface_details << { boundary_condition: surface.outsideBoundaryCondition, surface_type: surface.surfaceType, construction: surface.construction.get }
              else
                missing_surface_constructions << surface.name.get
              end

              # make array of construction details for sub_surfaces
              surface.subSurfaces.each do |sub_surface|
                if sub_surface.construction.is_initialized
                  sub_surface_details << { boundary_condition: sub_surface.outsideBoundaryCondition, surface_type: sub_surface.subSurfaceType, construction: sub_surface.construction.get }
                else
                  missing_sub_surface_constructions << sub_surface.name.get
                end
              end
            end
          end

          if !missing_surface_constructions.empty?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :error,
              message: "#{missing_surface_constructions.size} surfaces are missing constructions in #{space_type.name}. Spaces and can't be checked.",
              object_type: 'SpaceType',
              object_name: space_type.name.to_s,
              check_method: check_method,
              standard: target_standard
            )
          end

          if !missing_sub_surface_constructions.empty?
            result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :error,
              message: "#{missing_sub_surface_constructions.size} sub surfaces are missing constructions in #{space_type.name}. Spaces and can't be checked.",
              object_type: 'SpaceType',
              object_name: space_type.name.to_s,
              check_method: check_method,
              standard: target_standard
            )
          end

          # gather target values for this space type
          # @todo address support for other surface types e.g. overhead door glass door
          target_r_value_ip = {}
          target_reflectance = {}
          target_u_value_ip = {}
          target_shgc = {}
          target_r_value_ip['Wall'] = 1.0 / space_type_const_properties['ExteriorWall']['u_value'].to_f
          target_reflectance['Wall'] = space_type_const_properties['ExteriorWall']['reflectance'].to_f
          target_r_value_ip['RoofCeiling'] = 1.0 / space_type_const_properties['ExteriorRoof']['u_value'].to_f
          target_reflectance['RoofCeiling'] = space_type_const_properties['ExteriorRoof']['reflectance'].to_f
          target_r_value_ip['Floor'] = 1.0 / space_type_const_properties['ExteriorFloor']['u_value'].to_f
          target_reflectance['Floor'] = space_type_const_properties['ExteriorFloor']['reflectance'].to_f
          target_r_value_ip['Door'] = 1.0 / space_type_const_properties['ExteriorDoor']['u_value'].to_f
          target_reflectance['Door'] = space_type_const_properties['ExteriorDoor']['reflectance'].to_f
          target_u_value_ip['FixedWindow'] = space_type_const_properties['ExteriorWindow']['u_value'].to_f
          target_shgc['FixedWindow'] = space_type_const_properties['ExteriorWindow']['shgc'].to_f
          target_u_value_ip['OperableWindow'] = space_type_const_properties['ExteriorWindow']['u_value'].to_f
          target_shgc['OperableWindow'] = space_type_const_properties['ExteriorWindow']['shgc'].to_f
          target_u_value_ip['Skylight'] = space_type_const_properties['Skylight']['u_value'].to_f
          target_shgc['Skylight'] = space_type_const_properties['Skylight']['shgc'].to_f

          # loop through unique construction array combinations
          surface_details.uniq.each do |surface_detail|
            if surface_detail[:construction].thermalConductance.is_initialized

              # don't use intended surface type of construction, look map based on surface type and boundary condition
              boundary_condition = surface_detail[:boundary_condition]
              surface_type = surface_detail[:surface_type]
              intended_surface_type = ''
              if boundary_condition.to_s == 'Outdoors'
                case surface_type.to_s
                when 'Wall'
                  intended_surface_type = 'ExteriorWall'
                when 'RoofCeiling'
                  intended_surface_type = 'ExteriorRoof'
                when 'Floor'
                  intended_surface_type = 'ExteriorFloor'
                end
              end
              film_coefficients_r_value = OpenstudioStandards::Constructions.film_coefficients_r_value(intended_surface_type, includes_int_film = true, includes_ext_film = true)
              thermal_conductance = surface_detail[:construction].thermalConductance.get
              r_value_with_film = (1 / thermal_conductance) + film_coefficients_r_value
              source_units = 'm^2*K/W'
              target_units = 'ft^2*h*R/Btu'
              r_value_ip = OpenStudio.convert(r_value_with_film, source_units, target_units).get
              solar_reflectance = surface_detail[:construction].to_LayeredConstruction.get.layers[0].to_OpaqueMaterial.get.solarReflectance.get
              # @todo check with exterior air wall

              # stop if didn't find values (0 or infinity)
              next if target_r_value_ip[surface_detail[:surface_type]] < 0.01
              next if target_r_value_ip[surface_detail[:surface_type]] == Float::INFINITY

              # check r avlues
              if r_value_ip < target_r_value_ip[surface_detail[:surface_type]] * (1.0 - min_pass_pct)
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :error,
                  message: "R value of #{r_value_ip.round(2)} (#{target_units}) for #{surface_detail[:construction].name} in #{space_type.name} is more than #{min_pass_pct * 100} % below the expected value of #{target_r_value_ip[surface_detail[:surface_type]].round(2)} (#{target_units}) for #{display_standard}.",
                  object_type: 'Construction',
                  object_name: surface_detail[:construction].name.to_s,
                  check_method: check_method,
                  standard: target_standard,
                  actual_value: r_value_ip,
                  expected_value: target_r_value_ip[surface_detail[:surface_type]]
                )
              elsif r_value_ip > target_r_value_ip[surface_detail[:surface_type]] * (1.0 + max_pass_pct)
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :error,
                  message: "R value of #{r_value_ip.round(2)} (#{target_units}) for #{surface_detail[:construction].name} in #{space_type.name} is more than #{max_pass_pct * 100} % above the expected value of #{target_r_value_ip[surface_detail[:surface_type]].round(2)} (#{target_units}) for #{display_standard}.",
                  object_type: 'Construction',
                  object_name: surface_detail[:construction].name.to_s,
                  check_method: check_method,
                  standard: target_standard,
                  actual_value: r_value_ip,
                  expected_value: target_r_value_ip[surface_detail[:surface_type]]
                )
              end

              # check solar reflectance
              if (solar_reflectance < target_reflectance[surface_detail[:surface_type]] * (1.0 - min_pass_pct)) && (target_standard != 'ICC IECC 2015')
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :error,
                  message: "Solar Reflectance of #{(solar_reflectance * 100).round} % for #{surface_detail[:construction].name} in #{space_type.name} is more than #{min_pass_pct * 100} % below the expected value of #{(target_reflectance[surface_detail[:surface_type]] * 100).round} %.",
                  object_type: 'Construction',
                  object_name: surface_detail[:construction].name.to_s,
                  check_method: check_method,
                  standard: target_standard
                )
              elsif (solar_reflectance > target_reflectance[surface_detail[:surface_type]] * (1.0 + max_pass_pct)) && (target_standard != 'ICC IECC 2015')
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :error,
                  message: "Solar Reflectance of #{(solar_reflectance * 100).round} % for #{surface_detail[:construction].name} in #{space_type.name} is more than #{max_pass_pct * 100} % above the expected value of #{(target_reflectance[surface_detail[:surface_type]] * 100).round} %.",
                  object_type: 'Construction',
                  object_name: surface_detail[:construction].name.to_s,
                  check_method: check_method,
                  standard: target_standard
                )
              end

            else
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :error,
                message: "Can't calculate R value for #{surface_detail[:construction].name}.",
                object_type: 'Construction',
                object_name: surface_detail[:construction].name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            end
          end

          # loop through unique construction array combinations
          sub_surface_details.uniq.each do |sub_surface_detail|
            if sub_surface_detail[:surface_type] == 'FixedWindow' || sub_surface_detail[:surface_type] == 'OperableWindow' || sub_surface_detail[:surface_type] == 'Skylight'
              # check for non opaque sub surfaces
              source_units = 'W/m^2*K'
              target_units = 'Btu/ft^2*h*R'
              surface_construction = sub_surface_detail[:construction].to_LayeredConstruction.get
              u_factor_si = OpenstudioStandards::Constructions.construction_get_conductance(surface_construction)
              u_factor_ip = OpenStudio.convert(u_factor_si, source_units, target_units).get
              layers = surface_construction.layers.to_a
              simple_glazing = layers.size == 1 ? layers.first.to_SimpleGlazing : nil
              shgc = simple_glazing&.is_initialized ? simple_glazing.get.solarHeatGainCoefficient : nil
              if shgc.nil?
                controls_flag(result, surface_construction, :info,
                              "Assembly SHGC for #{surface_construction.name} is unavailable for this glazing type; solar transmittance is not SHGC and was not compared.",
                              standard: target_standard)
              end

              # stop if didn't find values (0 or infinity)
              next if target_u_value_ip[sub_surface_detail[:surface_type]] < 0.01
              next if target_u_value_ip[sub_surface_detail[:surface_type]] == Float::INFINITY

              # check u avlues
              if u_factor_ip < target_u_value_ip[sub_surface_detail[:surface_type]] * (1.0 - min_pass_pct)
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :error,
                  message: "U value of #{u_factor_ip.round(2)} (#{target_units}) for #{sub_surface_detail[:construction].name} in #{space_type.name} is more than #{min_pass_pct * 100} % below the expected value of #{target_u_value_ip[sub_surface_detail[:surface_type]].round(2)} (#{target_units}) for #{display_standard}.",
                  object_type: 'Construction',
                  object_name: sub_surface_detail[:construction].name.to_s,
                  check_method: check_method,
                  standard: target_standard,
                  actual_value: u_factor_ip,
                  expected_value: target_u_value_ip[sub_surface_detail[:surface_type]]
                )
              elsif u_factor_ip > target_u_value_ip[sub_surface_detail[:surface_type]] * (1.0 + max_pass_pct)
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :error,
                  message: "U value of #{u_factor_ip.round(2)} (#{target_units}) for #{sub_surface_detail[:construction].name} in #{space_type.name} is more than #{max_pass_pct * 100} % above the expected value of #{target_u_value_ip[sub_surface_detail[:surface_type]].round(2)} (#{target_units}) for #{display_standard}.",
                  object_type: 'Construction',
                  object_name: sub_surface_detail[:construction].name.to_s,
                  check_method: check_method,
                  standard: target_standard,
                  actual_value: u_factor_ip,
                  expected_value: target_u_value_ip[sub_surface_detail[:surface_type]]
                )
              end

              # check shgc
              if !shgc.nil? && shgc < target_shgc[sub_surface_detail[:surface_type]] * (1.0 - min_pass_pct)
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :error,
                  message: "SHGC of #{shgc.round(2)} % for #{sub_surface_detail[:construction].name} in #{space_type.name} is more than #{min_pass_pct * 100} % below the expected value of #{target_shgc[sub_surface_detail[:surface_type]].round(2)} %.",
                  object_type: 'Construction',
                  object_name: sub_surface_detail[:construction].name.to_s,
                  check_method: check_method,
                  standard: target_standard,
                  actual_value: shgc,
                  expected_value: target_shgc[sub_surface_detail[:surface_type]]
                )
              elsif !shgc.nil? && shgc > target_shgc[sub_surface_detail[:surface_type]] * (1.0 + max_pass_pct)
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :error,
                  message: "SHGC of #{shgc.round(2)} % for #{sub_surface_detail[:construction].name} in #{space_type.name} is more than #{max_pass_pct * 100} % above the expected value of #{target_shgc[sub_surface_detail[:surface_type]].round(2)} %.",
                  object_type: 'Construction',
                  object_name: sub_surface_detail[:construction].name.to_s,
                  check_method: check_method,
                  standard: target_standard,
                  actual_value: shgc,
                  expected_value: target_shgc[sub_surface_detail[:surface_type]]
                )
              end

            else
              # check for opaque sub surfaces
              if sub_surface_detail[:construction].thermalConductance.is_initialized

                # don't use intended surface type of construction, look map based on surface type and boundary condition
                boundary_condition = sub_surface_detail[:boundary_condition]
                surface_type = sub_surface_detail[:surface_type]
                intended_surface_type = ''
                if boundary_condition.to_s == 'Outdoors' && surface_type.to_s == 'Door'
                  # @todo add additional intended surface types
                  intended_surface_type = 'ExteriorDoor'
                end
                film_coefficients_r_value = OpenstudioStandards::Constructions.film_coefficients_r_value(intended_surface_type, includes_int_film = true, includes_ext_film = true)

                thermal_conductance = sub_surface_detail[:construction].thermalConductance.get
                r_value_with_film = (1 / thermal_conductance) + film_coefficients_r_value
                source_units = 'm^2*K/W'
                target_units = 'ft^2*h*R/Btu'
                r_value_ip = OpenStudio.convert(r_value_with_film, source_units, target_units).get
                solar_reflectance = sub_surface_detail[:construction].to_LayeredConstruction.get.layers[0].to_OpaqueMaterial.get.solarReflectance.get
                # @todo check what happens with exterior air wall

                # stop if didn't find values (0 or infinity)
                next if target_r_value_ip[sub_surface_detail[:surface_type]] < 0.01
                next if target_r_value_ip[sub_surface_detail[:surface_type]] == Float::INFINITY

                # check r avlues
                if r_value_ip < target_r_value_ip[sub_surface_detail[:surface_type]] * (1.0 - min_pass_pct)
                  result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                    severity: :error,
                    message: "R value of #{r_value_ip.round(2)} (#{target_units}) for #{sub_surface_detail[:construction].name} in #{space_type.name} is more than #{min_pass_pct * 100} % below the expected value of #{target_r_value_ip[sub_surface_detail[:surface_type]].round(2)} (#{target_units}) for #{display_standard}.",
                    object_type: 'Construction',
                    object_name: sub_surface_detail[:construction].name.to_s,
                    check_method: check_method,
                    standard: target_standard,
                    actual_value: r_value_ip,
                    expected_value: target_r_value_ip[sub_surface_detail[:surface_type]]
                  )
                elsif r_value_ip > target_r_value_ip[sub_surface_detail[:surface_type]] * (1.0 + max_pass_pct)
                  result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                    severity: :error,
                    message: "R value of #{r_value_ip.round(2)} (#{target_units}) for #{sub_surface_detail[:construction].name} in #{space_type.name} is more than #{max_pass_pct * 100} % above the expected value of #{target_r_value_ip[sub_surface_detail[:surface_type]].round(2)} (#{target_units}) for #{display_standard}.",
                    object_type: 'Construction',
                    object_name: sub_surface_detail[:construction].name.to_s,
                    check_method: check_method,
                    standard: target_standard,
                    actual_value: r_value_ip,
                    expected_value: target_r_value_ip[sub_surface_detail[:surface_type]]
                  )
                end

                # check solar reflectance
                if (solar_reflectance < target_reflectance[sub_surface_detail[:surface_type]] * (1.0 - min_pass_pct)) && (target_standard != 'ICC IECC 2015')
                  result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                    severity: :error,
                    message: "Solar Reflectance of #{(solar_reflectance * 100).round} % for #{sub_surface_detail[:construction].name} in #{space_type.name} is more than #{min_pass_pct * 100} % below the expected value of #{(target_reflectance[sub_surface_detail[:surface_type]] * 100).round} %.",
                    object_type: 'Construction',
                    object_name: sub_surface_detail[:construction].name.to_s,
                    check_method: check_method,
                    standard: target_standard
                  )
                elsif (solar_reflectance > target_reflectance[sub_surface_detail[:surface_type]] * (1.0 + max_pass_pct)) && (target_standard != 'ICC IECC 2015')
                  result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                    severity: :error,
                    message: "Solar Reflectance of #{(solar_reflectance * 100).round} % for #{sub_surface_detail[:construction].name} in #{space_type.name} is more than #{max_pass_pct * 100} % above the expected value of #{(target_reflectance[sub_surface_detail[:surface_type]] * 100).round} %.",
                    object_type: 'Construction',
                    object_name: sub_surface_detail[:construction].name.to_s,
                    check_method: check_method,
                    standard: target_standard
                  )
                end

              else
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :error,
                  message: "Can't calculate R value for #{sub_surface_detail[:construction].name}.",
                  object_type: 'Construction',
                  object_name: sub_surface_detail[:construction].name.to_s,
                  check_method: check_method,
                  standard: target_standard
                )
              end
            end
          end
        end

        # check spaces without space types against Nonresidential for this climate zone
        @model.getSpaces.sort.each do |space|
          unless space.spaceType.is_initialized

            # make array of construction details for surfaces
            surface_details = []
            missing_surface_constructions = []
            sub_surface_details = []
            missing_sub_surface_constructions = []

            space.surfaces.each do |surface|
              next if surface.outsideBoundaryCondition != 'Outdoors'

              if surface.construction.is_initialized
                surface_details << { boundary_condition: surface.outsideBoundaryCondition, surface_type: surface.surfaceType, construction: surface.construction.get }
              else
                missing_surface_constructions << surface.name.get
              end

              # make array of construction details for sub_surfaces
              surface.subSurfaces.each do |sub_surface|
                if sub_surface.construction.is_initialized
                  sub_surface_details << { boundary_condition: sub_surface.outsideBoundaryCondition, surface_type: sub_surface.subSurfaceType, construction: sub_surface.construction.get }
                else
                  missing_sub_surface_constructions << sub_surface.name.get
                end
              end
            end

            unless missing_surface_constructions.empty?
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :error,
                message: "#{missing_surface_constructions.size} surfaces are missing constructions in #{space_type.name}. Spaces and can't be checked.",
                object_type: 'Space',
                object_name: space.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            end

            unless missing_sub_surface_constructions.empty?
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :error,
                message: "#{missing_sub_surface_constructions.size} sub surfaces are missing constructions in #{space_type.name}. Spaces and can't be checked.",
                object_type: 'Space',
                object_name: space.name.to_s,
                check_method: check_method,
                standard: target_standard
              )
            end

            surface_details.uniq.each do |surface_detail|
              if surface_detail[:construction].thermalConductance.is_initialized
                # don't use intended surface type of construction, look map based on surface type and boundary condition
                boundary_condition = surface_detail[:boundary_condition]
                surface_type = surface_detail[:surface_type]
                intended_surface_type = ''
                if boundary_condition.to_s == 'Outdoors'
                  case surface_type.to_s
                  when 'Wall'
                    intended_surface_type = 'ExteriorWall'
                    standards_construction_type = 'SteelFramed'
                  when 'RoofCeiling'
                    intended_surface_type = 'ExteriorRoof'
                    standards_construction_type = 'IEAD'
                  when 'Floor'
                    intended_surface_type = 'ExteriorFloor'
                    standards_construction_type = 'Mass'
                  end
                end
                film_coefficients_r_value = OpenstudioStandards::Constructions.film_coefficients_r_value(intended_surface_type, includes_int_film = true, includes_ext_film = true)
                thermal_conductance = surface_detail[:construction].thermalConductance.get
                r_value_with_film = (1 / thermal_conductance) + film_coefficients_r_value
                source_units = 'm^2*K/W'
                target_units = 'ft^2*h*R/Btu'
                r_value_ip = OpenStudio.convert(r_value_with_film, source_units, target_units).get
                solar_reflectance = surface_detail[:construction].to_LayeredConstruction.get.layers[0].to_OpaqueMaterial.get.solarReflectance.get
                # @todo check what happens with exterior air wall

                # calculate target_r_value_ip
                target_reflectance = nil
                data = std.model_get_construction_properties(@model, intended_surface_type, standards_construction_type)

                if data.nil?
                  result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                    severity: :error,
                    message: "Didn't find construction for #{standards_construction_type} #{intended_surface_type} for #{space.name}.",
                    object_type: 'Space',
                    object_name: space.name.to_s,
                    check_method: check_method,
                    standard: target_standard
                  )
                  next
                elsif ['ExteriorWall', 'ExteriorFloor', 'ExteriorDoor'].include? intended_surface_type
                  assembly_maximum_u_value = data['assembly_maximum_u_value']
                  target_reflectance = 0.30
                elsif intended_surface_type == 'ExteriorRoof'
                  assembly_maximum_u_value = data['assembly_maximum_u_value']
                  target_reflectance = 0.55
                else
                  assembly_maximum_u_value = data['assembly_maximum_u_value']
                  assembly_maximum_solar_heat_gain_coefficient = data['assembly_maximum_solar_heat_gain_coefficient']
                end
                assembly_maximum_r_value_ip = 1 / assembly_maximum_u_value

                # stop if didn't find values (0 or infinity)
                next if assembly_maximum_r_value_ip < 0.01
                next if assembly_maximum_r_value_ip == Float::INFINITY

                # check r avlues
                if r_value_ip < assembly_maximum_r_value_ip * (1.0 - min_pass_pct)
                  result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                    severity: :error,
                    message: "R value of #{r_value_ip.round(2)} (#{target_units}) for #{surface_detail[:construction].name} in #{space.name} is more than #{min_pass_pct * 100} % below the expected value of #{assembly_maximum_r_value_ip.round(2)} (#{target_units}) for #{display_standard}.",
                    object_type: 'Construction',
                    object_name: surface_detail[:construction].name.to_s,
                    check_method: check_method,
                    standard: target_standard,
                    actual_value: r_value_ip,
                    expected_value: assembly_maximum_r_value_ip
                  )
                elsif r_value_ip > assembly_maximum_r_value_ip * (1.0 + max_pass_pct)
                  result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                    severity: :error,
                    message: "R value of #{r_value_ip.round(2)} (#{target_units}) for #{surface_detail[:construction].name} in #{space.name} is more than #{max_pass_pct * 100} % above the expected value of #{assembly_maximum_r_value_ip.round(2)} (#{target_units}) for #{display_standard}.",
                    object_type: 'Construction',
                    object_name: surface_detail[:construction].name.to_s,
                    check_method: check_method,
                    standard: target_standard,
                    actual_value: r_value_ip,
                    expected_value: assembly_maximum_r_value_ip
                  )
                end

                # check solar reflectance
                if (solar_reflectance < target_reflectance * (1.0 - min_pass_pct)) && (target_standard != 'ICC IECC 2015')
                  result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                    severity: :error,
                    message: "Solar Reflectance of #{(solar_reflectance * 100).round} % for #{surface_detail[:construction].name} in #{space.name} is more than #{min_pass_pct * 100} % below the expected value of #{(target_reflectance * 100).round} %.",
                    object_type: 'Construction',
                    object_name: surface_detail[:construction].name.to_s,
                    check_method: check_method,
                    standard: target_standard
                  )
                elsif (solar_reflectance > target_reflectance * (1.0 + max_pass_pct)) && (target_standard != 'ICC IECC 2015')
                  result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                    severity: :error,
                    message: "Solar Reflectance of #{(solar_reflectance * 100).round} % for #{surface_detail[:construction].name} in #{space.name} is more than #{max_pass_pct * 100} % above the expected value of #{(target_reflectance * 100).round} %.",
                    object_type: 'Construction',
                    object_name: surface_detail[:construction].name.to_s,
                    check_method: check_method,
                    standard: target_standard
                  )
                end
              else
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :error,
                  message: "Can't calculate R value for #{surface_detail[:construction].name}.",
                  object_type: 'Construction',
                  object_name: surface_detail[:construction].name.to_s,
                  check_method: check_method,
                  standard: target_standard
                )
              end
            end

            sub_surface_details.uniq.each do |sub_surface_detail|
              # @todo update this so it works for doors and windows
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :error,
                message: "Not setup to check sub-surfaces of spaces without space types. Can't check properties for #{sub_surface_detail[:construction].name}.",
                object_type: 'Construction',
                object_name: sub_surface_detail[:construction].name.to_s,
                check_method: check_method,
                standard: target_standard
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
            controls_flag(result, shade, :info, 'Shading surface has no group; exterior shade properties were not assessed.')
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
                controls_flag(result, schedule.get, :info, 'Shade is fully transparent in all assessed annual and explicit design-day profiles; confirm this is intentional.')
              end
            end
          end
          construction = shade.construction
          next if construction.empty?

          layered = construction.get.to_LayeredConstruction
          if layered.empty? || layered.get.layers.empty?
            controls_flag(result, shade, :info, 'Shade construction reflectance could not be assessed for this construction type.')
            next
          end
          exterior = layered.get.layers.first.to_OpaqueMaterial
          if exterior.empty?
            controls_flag(result, shade, :info, 'Shade reflectance could not be assessed from a non-opaque outer material.')
            next
          end
          [:solarReflectance, :visibleReflectance].each do |property|
            value = exterior.get.public_send(property)
            if value.empty?
              controls_flag(result, shade, :info, "Shade #{property} is unavailable; EnergyPlus default reflectance may apply.")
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
                  controls_flag(result, material, :warning, "#{space.name}: thermal-mass material has nonpositive or invalid thickness, density, or specific heat.")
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
            controls_flag(result, space, :info, "No explicit heat-storage material was identified in space surfaces or assigned internal mass. #{suffix} This does not establish a model defect.")
          elsif !unassessed.empty?
            controls_flag(result, space, :info, "Heat-storage material is present, but some constructions or material types could not be assessed: #{detail}.")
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
                                       message: 'No Building object is available; thermal-bridging evidence was not assessed.')
          next
        end
        if building.get.hasAdditionalProperties && building.get.additionalProperties.hasFeature('psi_quality')
          controls_flag(result, building.get, :info, 'BTAP/TBD psi_quality metadata is present, indicating thermal-bridge processing was recorded; verify actual treatment and completeness.')
        else
          controls_flag(result, building.get, :info, 'No BTAP/TBD psi_quality marker was found. Thermal bridging may be included in effective construction properties or handled externally; review documentation.')
        end
      end
    end

  end
end
