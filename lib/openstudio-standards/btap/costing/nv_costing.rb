module BTAP
  class Costing
    def cost_audit_nv(model:, prototype_creator:)
      @costing_report['ventilation'][:natural_ventilation] = []

      nv_total_cost     = 0.0
      nv_total_cost_tz  = 0.0
      nv_total_cost_ahu = 0.0
      nv_airloop_costs  = Hash.new { |hash, component| hash[component] = {} }

      # Get number of stories and nominal floor to floor height. These inputs
      # are required for the calculation of the length of conduit for each
      # AirLoopHVAC if any thermal zone served by that AirLoopHVAC has the
      # potential for NV.
      # Items costed once for each AirLoopHVAC: component => [electrical item, quantity]
      # Step II (vertical conduit) is completed twice for each AirLoopHVAC:
      # (1) for the wiring and conduit to the rooftop AHU
      # (2) for the wiring and conduit to the rooftop outdoor air temperature and wind speed sensors
      nv_airloop_items = {
        vertical_conduit:        [:conduit_lf, 2.0 * @attributes.geometry_data["nominal_flr2flr_height_ft"] *
                                                     @attributes.geometry_data["standards_number_of_stories"]],

        vertical_conduit_wiring: [:wire_clf,   2.0 * @attributes.geometry_data["nominal_flr2flr_height_ft"] *
                                                     @attributes.geometry_data["standards_number_of_stories"] / 100.0],

        vertical_conduit_box:    [:junction_box, 2.0 * @attributes.geometry_data["standards_number_of_stories"]],
        roof_conduit:            [:conduit_lf,   20.0], # Step III: roof
        roof_wiring:             [:wire_clf,     20.0 / 100.0],
        roof_box:                [:junction_box, 1.0],
        ahu_controller:          [:controller,   1.0]   # Step IV: controller
      }

      # Find which airloop serves the thermal zone
      thermal_zones_airloop_hash = {}
      model.getAirLoopHVACs.sort.each do |air_loop|
        air_loop.thermalZones.sort.each do |thermal_zone|
          thermal_zones_airloop_hash[thermal_zone.name.to_s] = air_loop.name.to_s
        end
      end

      # Loop through ZoneHVACEquipmentLists to see which thermal zones have been
      # set to use NV where applicable.
      model.getZoneHVACEquipmentLists.sort.each do |zone_hvac_equipment_list|
        nv_exists = false

        # Loop through ZoneHVACEquipmentLists to see which thermal zones have
        # ZoneVentilationWindandStackOpenArea
        zone_hvac_equipment_list.equipment.each do |equipment|
          if !equipment.nil? and equipment.to_ZoneVentilationWindandStackOpenArea.is_initialized
            nv_exists = true
          end
        end

        # Loop through thermal zone's spaces to count how many spaces of them have windows to exterior
        if nv_exists
          tags                    = ['ventilation', 'natural_ventilation']
          thermal_zone            = zone_hvac_equipment_list.thermalZone
          thermal_zone_name       = thermal_zone.name
          tz_mult                 = thermal_zone.multiplier()

          # Find which airloop serves the thermal zone
          thermal_zone_sys = thermal_zones_airloop_hash[thermal_zone_name.to_s]

          if !thermal_zone_sys.nil?

            # Step I: costing for each thermal zone
            # calculate how many dampers are needed, depending on the system
            # type
            nv_a = ['sys_1', 'sys_2', 'sys_3', 'sys_4', 'sys_5', 'sys_7']
            nv_b = ['sys_6']
            nv_c = thermal_zone_sys
            if nv_a.any? { |s| nv_c.include? s}
              damper_mult = 1.0
            elsif nv_b.any? { |s| nv_c.include? s}
              damper_mult = 2.0
            end

            # NOTE: assuming distance of 30 ft to each thermal zone per floor
            # for each outdoor sensor (Tout and wind speed) and Tin sensor to
            # the natural ventilation controller, total wiring is 90 ft for the
            # Tin sensor.
            thermal_zone_cost = [
              item_cost(:hvac_material, 'nat_vent_control', quantity: 1.0 * tz_mult, tags: tags),
              item_cost(:hvac_material, 'nat_vent_sensor',  quantity: 1.0 * tz_mult, tags: tags),
              item_cost(:hvac_material, 'nat_vent_usb',     quantity: 1.0 * tz_mult, tags: tags),
              item_cost(*ELECTRICAL_ITEMS[:wire_clf],       quantity: (90.0/100.0) * tz_mult, tags: tags),
              item_cost(*ELECTRICAL_ITEMS[:pvc_conduit_lf], quantity: 2.0 * 30.0 * tz_mult,  tags: tags),
              item_cost(*ELECTRICAL_ITEMS[:junction_box],   quantity: 1.0 * tz_mult,         tags: tags),
              item_cost(:hvac_size, 'duct_damper_motor', 6, quantity: 1.0 * damper_mult * tz_mult, tags: tags),
              item_cost(*ELECTRICAL_ITEMS[:wire_clf],       quantity: (30.0/100.0) * damper_mult * tz_mult, tags: tags),
              item_cost(*ELECTRICAL_ITEMS[:pvc_conduit_lf], quantity: 30.0 * damper_mult * tz_mult, tags: tags),
              item_cost(*ELECTRICAL_ITEMS[:junction_box],   quantity: 1.0 * damper_mult * tz_mult, tags: tags)
            ].inject(:+)

            nv_total_cost_tz += thermal_zone_cost

            # Steps II-IV: costing for each AirLoopHVAC (only once per AirLoopHVAC)
            airloop_cost = 0.0
            nv_airloop_items.each do |component, (item, quantity)|
              airloop_costs = nv_airloop_costs[component]
              next if airloop_costs.key?(thermal_zone_sys.to_s)
              airloop_costs[thermal_zone_sys.to_s] = item_cost(*ELECTRICAL_ITEMS[item], quantity: quantity, tags: tags)
              airloop_cost += airloop_costs[thermal_zone_sys.to_s]
            end

            # Gather information for reporting
            @costing_report['ventilation'][:natural_ventilation] << {
                zone:                 thermal_zone_name.to_s,
                ahu_serves_the_zone:  thermal_zone_sys,
                costing_for_the_zone: thermal_zone_cost,
                costing_for_the_ahu:  airloop_cost
            }
          end # if !thermal_zone_sys.nil?
        end # if nv_exists
      end # model.getZoneHVACEquipmentLists.sort.each do |zone_hvac_equipment_list|

      # costing for all AirLoopHVACs if they serve at least one thermal zone
      # with the potential for using NV
      nv_airloop_costs.each_value do |airloop_costs|
        airloop_costs.each_value { |cost| nv_total_cost_ahu += cost }
      end

      # Costing for the roof-top outdoor air temperature sensor and wind speed
      # sensor.
      if nv_total_cost_tz > 0.0
        tags = ['ventilation', 'natural_ventilation']

        # Note: the wind speed sensor is costed as a daylight sensor.
        nv_total_cost_rooftop_sensors = item_cost(:hvac_material, 'Temperaturesensor', quantity: 1.0, tags: tags) +
                                        item_cost(*ELECTRICAL_ITEMS[:daylight_sensor], quantity: 1.0, tags: tags)

        nv_total_cost = nv_total_cost_tz + nv_total_cost_ahu + nv_total_cost_rooftop_sensors

        # Gather information for reporting.
        @costing_report['ventilation'][:natural_ventilation] << {
            costing_for_rooftop_sensors: nv_total_cost_rooftop_sensors,
            nv_total_cost: nv_total_cost
        }
      end

      puts "\nNatural ventilation costing data successfully generated. Total NV costs: $#{nv_total_cost.round(2)}"

      return nv_total_cost
    end # def cost_audit_nv(model, prototype_creator)
  end # class Costing
end # module BTAP