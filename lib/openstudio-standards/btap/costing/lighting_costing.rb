module BTAP
  class Costing
    def cost_audit_lighting(model, prototype_creator)

      # Store number of stories. Required for envelope costing logic.
      num_of_above_ground_stories = model.getBuilding.standardsNumberOfAboveGroundStories.to_i

      template_type = prototype_creator.template
      totLgtCost = 0

      # Calculate daylighting sensor control and lighting costing.
      dsc_cost_total = cost_audit_daylighting_sensor_control(model: model, prototype_creator: prototype_creator)
      totLgtCost    += dsc_cost_total
      led_cost_total = 0.0
      num_led_spaces = 0

      # Create zonal report.
      @costing_report["lighting"]["fixture_report"] = []
      @costing_report["lighting"]["space_report"] = []
      model.getThermalZonesSorted.each do |zone|

        # Iterate through spaces.
        spaceNum = 0  # Counting number of spaces for reporting.
        zone.getSpacesSorted.each do |space|

          spaceNum += 1
          total_with_region = 0

          # Get the SpaceType of the space. If it is not defined it, it will
          # skip the spacetype.
          if space.spaceType.empty? or space.spaceType.get.standardsSpaceType.empty? or space.spaceType.get.standardsBuildingType.empty?
            raise ("standards Space type and building type is not defined for space:#{space.name.get}. Skipping this space for costing.")
          end

          # Get space type standard names.
          space_type         = space.spaceType.get.standardsSpaceType
          building_type      = space.spaceType.get.standardsBuildingType
          space_light        = space.spaceType.get.lights
          space_has_no_light = space_light.empty?

          # Figure out what light_type is used in the building.
          light_type = 'Nil'
          has_led_lights = false
          if space_has_no_light == false
            space.spaceType.get.lights.sort.each do |light|
              space_lights_definition = light.lightsDefinition
              space_lights_definition_name = space_lights_definition.name

              # NOTE: NECB2020's lights default is LED.
              has_led_lights = true if space_lights_definition_name.to_s.include?('LED lighting')
              if space_lights_definition_name.to_s.include?('LED lighting') or template_type == 'NECB2020'
                light_type = 'LED'
              else
                light_type = 'CFL'
              end
            end
          end

          # Get standard lighting sets based on collected information
          # (spacetype, no of stories, etc.).
          if space_has_no_light == false
            lighting_set = @costing_database['lighting_sets'].detect {|data|
              data['template'].gsub(/\s*/, '') == template_type and
              data['building_type'].downcase   == building_type.to_s.downcase and
              data['space_type'].downcase      == space_type.to_s.downcase and
              data['Type'].to_s.downcase            == light_type.to_s.downcase
            }
          else
            lighting_set = @costing_database['lighting_sets'].detect {|data|
              data['template'].gsub(/\s*/, '') == template_type and
              data['building_type'].downcase   == building_type.to_s.downcase and
              data['space_type'].downcase      == space_type.to_s.downcase
            }
          end

          # Determine average space height using space volume and floor area
          # (convert to feet).
          ceilHgt, flrArea = 0
          if space.floorArea > 0
            ceilHgt = space.volume / space.floorArea
            ceilHgt = OpenStudio.convert(ceilHgt,"m","ft").get
            flrArea = OpenStudio.convert(space.floorArea,"m^2","ft^2").get
          end

          # Find Fixture type for this space ceiling height (ft).
          fixtureType = 'Nil'
          fixture_description = ""
          if lighting_set.nil?
            raise("Error: lighting_set empty for zone #{zone.name.to_s} and space type #{building_type} #{space_type.to_s}!")
          else
            if ceilHgt > 0 && ceilHgt < 7.88
              fixtureType = lighting_set["Fixture_type_less_than_7.88ft_ht"]
            elsif ceilHgt >= 7.88 && ceilHgt <= 15.75
              fixtureType = lighting_set["Fixture_type_7.88_to_15.75ft_ht"]
            elsif ceilHgt > 15.75
              fixtureType = lighting_set["Fixture_type_greater_than_>15.75ft_ht"]
            end
          end

          # Costs are 0 for 'Nil' because no fixture type due to either zero
          # floor area, zero ceiling height or a 'Nil' setting for fixture type
          # in lighting_sets sheet ("- undefined -" space).
          if fixtureType != 'Nil'

            # Get lighting type sets based on fixtureType.
            lighting_type = @costing_database['lighting'].select {|lighting_layer_data|
              lighting_layer_data['lighting_type_id'] == fixtureType
            }.first

            # Scan through layer IDs in id_layers field to get API data from materials_lighting sheet
            materials_lighting_database = @costing_database["materials_lighting"]

            layer_type_IDs     = []
            layer_type_mult    = []
            layer_MaterialCost = 0
            layer_LabourCost   = 0

            if lighting_type["id_layers"].empty?
              raise ("Lighting type layers list for lighting type ID #{fixtureType} is empty.")
            else
              layer_type_IDs  = lighting_type["id_layers"].split(/\s*,\s*/)
              layer_type_mult = lighting_type["Id_layers_quantity_multipliers"].split(/\s*,\s*/)
              lighting_layers = layer_type_IDs.zip(layer_type_mult).to_h

              lighting_layers.each do |layer_id, layer_mult|

                # NOTE: The column in `lighting.csv` labelled
                # "lighting_type_id" is mislabelled and should really be
                # "lighting_type_layer_id" but left it as-is (below).
                lighting_material = materials_lighting_database.find do |data|
                  data["lighting_type_id"] == layer_id
                end
                if lighting_material.nil?
                  puts "Lighting material error..could not find lighting material #{layer_id} in #{materials_lighting_database}"
                  raise
                else
                  costing_data = @costing_database.cost_by_id(lighting_material['id'])
                  if costing_data.nil?
                    puts "Lighting material id #{lighting_material['id']} not found in costing data. Skipping."
                    raise
                  else

                    # Get cost information from lookup.
                    material_cost =
                      costing_data['materialOpCost'] * layer_mult.to_f * flrArea * zone.multiplier

                    labour_cost =
                      costing_data['laborOpCost'] * layer_mult.to_f * flrArea * zone.multiplier

                    layer_MaterialCost += material_cost
                    layer_LabourCost   += labour_cost

                    regional_material, regional_installation =
                      get_regional_cost_factors(@costing_report["province_state"],
                                                @costing_report["city"],
                                                lighting_material)

                    total_with_region =
                      layer_MaterialCost * regional_material / 100.0 + layer_LabourCost * regional_installation / 100.0

                    # Gather info for costed items output file.
                    tags = ['lighting','necb_default']
                    add_costed_item(material_id:   costing_data['id'],
                                    quantity:      layer_mult.to_f * flrArea * zone.multiplier,
                                    material_mult: 1.0,
                                    labour_mult:   1.0,
                                    equip_mult:    0.0,
                                    tags:          tags)


                  end # costing_data Nil check
                end # lighting_material Nil check
              end # lighting layer ids loop

              totLgtCost += total_with_region
              fixture_description = lighting_type["description"]
            end # lighting layer ids check
          end # fixtureType Nil check

          # Report the cost of spaces with LED lighting (LED fixtures are
          # costed above when the space's lights are LED).
          if has_led_lights
            led_cost_total += total_with_region
            num_led_spaces += 1
            @costing_report["lighting"]["led_lighting"] << {
              'space'       => space.name.to_s,
              'led_costing' => total_with_region.round(2)
            }
          end

          zName = zone.name.to_s

          # Create Lighting space report.
          @costing_report["lighting"]["space_report"] << {
            'space'              => space.name.to_s,
            'zone'               => zone.name.to_s,
            'building_type'      =>space.spaceType.get.standardsBuildingType.to_s,
            'space_type'         => space.spaceType.get.standardsSpaceType.to_s,
            'zone_multiplier'    => space.multiplier,
            'fixture_type'       => fixtureType,
            'fixture_desciption' => fixture_description,
            'height_avg_ft'      => ceilHgt.round(1),
            'floor_area_ft2'     => (flrArea * space.multiplier).round(1),
            'cost'               => total_with_region.round(2),
            'cost_per_ft2'       => (total_with_region / ( flrArea * space.multiplier )).round(2),
            'note'               => ""
          }

          # Create Lighting Zonal report.
          lighting_fixture_report = @costing_report["lighting"]["fixture_report"].detect {|fixture_report| fixture_report["fixture_type"] == fixtureType}
          unless lighting_fixture_report.nil?
            lighting_fixture_report['floor_area_ft2'] =
              (lighting_fixture_report['floor_area_ft2'] + (flrArea * space.multiplier)).round(1)

            lighting_fixture_report['cost'] = (lighting_fixture_report['cost'] + total_with_region).round(2)
            lighting_fixture_report['cost_per_ft2'] =
              (lighting_fixture_report['cost'] / lighting_fixture_report['floor_area_ft2']).round(2)

            lighting_fixture_report['spaces'] << space.name.get
            lighting_fixture_report['number_of_spaces'] = lighting_fixture_report['spaces'].size
          else
            @costing_report["lighting"]["fixture_report"] << {
              'fixture_type'        => fixtureType,
              'fixture_description' => fixture_description,
              'floor_area_ft2'      => (flrArea * space.multiplier).round(1),
              'cost'                => total_with_region.round(2),
              'cost_per_ft2'        => (total_with_region / (flrArea * space.multiplier)).round(2),
              'spaces'              => [space.name.get],
              'number_of_spaces'    => 1
            }
          end
        end # Spaces loop
      end # thermalzone loop

      if num_led_spaces > 0
        @costing_report["lighting"]["led_lighting"] << { 'total_cost' => led_cost_total.round(2) }
      end

      @costing_report["lighting"]['total_lighting_cost'] = totLgtCost.round(2)
      puts "\nLighting costing data successfully generated. Total lighting cost is $#{totLgtCost.round(2)}"

      return totLgtCost
    end
  end
end
