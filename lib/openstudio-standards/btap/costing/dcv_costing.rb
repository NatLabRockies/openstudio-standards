module BTAP
  class Costing
    def cost_audit_dcv(model:, prototype_creator:)
      @costing_report['ventilation'][:demand_controlled_ventilation] = []

      dcv_cost_total = 0.0

      # Get number of stories and nominal floor to floor height.
      # These inputs are required for the calculation of the length of conduit
      # for each AirLoopHVAC.
      util_dist, ht_roof, nominal_flr2flr_height_ft, horizontal_dist, standards_number_of_stories, mechRmInBsmt =
        getGeometryData(model, prototype_creator)

      nominal_flr2flr_height_m = (OpenStudio.convert(nominal_flr2flr_height_ft, 'ft', 'm').get)
      number_of_dcv_controller_for_all_air_loops = 0

      model.getAirLoopHVACs.sort.each do |air_loop|
        number_of_thermal_zones_served_by_air_loop = 0
        number_floors_served_by_air_loop = 0
        number_of_junction_boxes_for_air_loop = 0

        # Step A: Calculate number of thermal zones and floors served by each
        # AirLoopHVAC (air_loop).
        building_story_list = []
        air_loop.thermalZones.sort.each do |thermal_zone|
          thermal_zone.spaces().sort.each do |space|
            building_story_list << space.buildingStory.get.name()
          end
          number_of_thermal_zones_served_by_air_loop += thermal_zone.multiplier()
        end
        building_story_list = building_story_list.uniq()
        number_floors_served_by_air_loop = building_story_list.length

        # Loop through AirLoopHVAC's supply nodes to:
        # (1) Find its AirLoopHVAC:OutdoorAirSystem using the supply node;
        # (2) Find Controller:OutdoorAir using AirLoopHVAC:OutdoorAirSystem;
        # (3) Get "Controller Mechanical Ventilation" from
        #     Controller:OutdoorAir.
        air_loop.supplyComponents.sort.each do |supply_component|

          # Find AirLoopHVAC:OutdoorAirSystem of AirLoopHVAC using the supply
          # node.
          hvac_component = supply_component.to_AirLoopHVACOutdoorAirSystem

          if !hvac_component.empty?

            tags = ['ventilation', 'demand_controlled_ventilation']

            # Find Controller:OutdoorAir using AirLoopHVAC:OutdoorAirSystem.
            hvac_component             = hvac_component.get
            hvac_component_name        = hvac_component.name()
            controller_outdoorair      = hvac_component.getControllerOutdoorAir
            controller_outdoorair_name = controller_outdoorair.name()

            # Get "Controller Mechanical Ventilation" from Controller:OutdoorAir.
            controller_mechanical_ventilation      = controller_outdoorair.controllerMechanicalVentilation
            controller_mechanical_ventilation_name = controller_mechanical_ventilation.name()

            # Check if "Demand Controlled Ventilation" is "Yes" in
            # Controller:MechanicalVentilation depending on dcv_type.
            controller_mechanical_ventilation_demand_controlled_ventilation_status =
              controller_mechanical_ventilation.demandControlledVentilation

            controller_mechanical_ventilation_system_outdoor_air_method =
              controller_mechanical_ventilation.systemOutdoorAirMethod()

            if controller_mechanical_ventilation_demand_controlled_ventilation_status == true &&
               (controller_mechanical_ventilation_system_outdoor_air_method           == 'ZoneSum' ||
               controller_mechanical_ventilation_system_outdoor_air_method            == 'IndoorAirQualityProcedure')

              # Step B: Calculate costs of the installation of a single junction
              # box for each floor within that AirLoopHVAC (air_loop) to
              # accumulate the wiring.
              dcv_cost_box = item_cost(
                *ELECTRICAL_ITEMS[:junction_box], quantity: 1.0 * number_floors_served_by_air_loop, tags: tags)

              # Step C: Calculate costs of the installation of a single conduit
              # that runs the entire height of the building for each AirLoopHVAC
              # to accumulate the wiring.
              dcv_cost_vertical_conduit =
                item_cost(*ELECTRICAL_ITEMS[:wire_clf],   quantity: 1.0/100.0 * standards_number_of_stories * nominal_flr2flr_height_ft, tags: tags) +
                item_cost(*ELECTRICAL_ITEMS[:conduit_lf], quantity: 1.0 * standards_number_of_stories * nominal_flr2flr_height_ft, tags: tags)

              # Step D: Calculate the roof conduit and wiring for each
              # AirLoopHVAC.
              dcv_cost_roof = item_cost(*ELECTRICAL_ITEMS[:wire_clf],     quantity: 20.0/100.0, tags: tags) +
                              item_cost(*ELECTRICAL_ITEMS[:conduit_lf],   quantity: 20.0,       tags: tags) +
                              item_cost(*ELECTRICAL_ITEMS[:junction_box], quantity: 1.0,        tags: tags)

              # Step E: Calculate DCV controller for each AirLoopHVAC.
              number_of_dcv_controller_for_all_air_loops += 1
              dcv_cost_control = item_cost(*ELECTRICAL_ITEMS[:controller], quantity: 1.0, tags: tags)

              # Step F: Calculate total Cost for each AirLoopHVAC.
              # Calculate the costs of a sensor in each thermal zone served by
              # each AirLoopHVAC (air_loop): occupancy sensors for 'ZoneSum',
              # CO2 sensors for 'IndoorAirQualityProcedure'.
              zones_served = number_of_thermal_zones_served_by_air_loop.to_f
              if controller_mechanical_ventilation_system_outdoor_air_method == 'ZoneSum'
                cost_tz_sensor = item_cost(*ELECTRICAL_ITEMS[:occupancy_sensor], quantity: 1.0 * zones_served, tags: tags)
              else
                cost_tz_sensor = item_cost(:hvac_material, 'CO-CO2sensor', quantity: 1.0 * zones_served, tags: tags)
              end
              dcv_cost_zone_sensors = cost_tz_sensor +
                                      item_cost(*ELECTRICAL_ITEMS[:wire_clf],       quantity: 30.0/100.0 * zones_served, tags: tags) +
                                      item_cost(*ELECTRICAL_ITEMS[:pvc_conduit_lf], quantity: 30.0 * zones_served,       tags: tags)

              total_cost_for_air_loop =
                dcv_cost_zone_sensors + dcv_cost_box + dcv_cost_vertical_conduit + dcv_cost_roof + dcv_cost_control
              dcv_cost_total += total_cost_for_air_loop

              # Gather information for reporting
              @costing_report['ventilation'][:demand_controlled_ventilation] << {
                  air_loop_name: air_loop.name().to_s,
                  controller_Outdoor_air: controller_outdoorair_name.to_s,
                  controller_mechanical_ventilation_name: controller_mechanical_ventilation_name.to_s,
                  controller_mechanical_ventilation_demand_controlled_ventilation_status: controller_mechanical_ventilation_demand_controlled_ventilation_status.to_s,
                  controller_mechanical_ventilation_system_outdoor_air_method: controller_mechanical_ventilation_system_outdoor_air_method.to_s,
                  number_of_floors_served_by_air_loop: number_floors_served_by_air_loop.to_f,
                  number_of_thermal_zones_served_by_air_loop: number_of_thermal_zones_served_by_air_loop.to_f,
                  number_of_junction_boxes_for_air_loop: number_floors_served_by_air_loop.to_f,
                  total_cost_for_air_loop: total_cost_for_air_loop.to_f.round(2)
              }
            end
          end # if !hvac_component.empty?
        end # air_loop.supplyComponents.each do |supply_component|
      end # model.getAirLoopHVACs.each do |air_loop|

      if dcv_cost_total > 0.0
        # Gather information for reporting
        @costing_report['ventilation'][:demand_controlled_ventilation] << {
            standards_number_of_building_stories: standards_number_of_stories.to_f,
            nominal_floor_to_floor_height: nominal_flr2flr_height_m.to_f.round(2),
            total_cost_for_all_dcvs: dcv_cost_total.to_f.round(2)
        }
      end

      puts "\nDemand-controlled ventilation costing data successfully generated. Total DCV costs: $#{dcv_cost_total.round(2)}"

      return dcv_cost_total
    end # cost_audit_dcv(model, prototype_creator)
  end
end