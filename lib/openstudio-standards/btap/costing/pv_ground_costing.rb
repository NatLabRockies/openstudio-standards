module BTAP
  class Costing

    # PV module assumed for each PVWatts module type as per Mike Lubun's
    # comments.
     PV_GROUND_MODULES = {
      "Standard" => ['HES-160-36PV 26.6  x 58.3 x 1.38', 160.0],                                     # 'poly'/'perc'
      "Premium"  => ['Heliene 36HD 26.6  x 58.6 x 1.6', 160.0],                                      # 'mono'
      "ThinFilm" => ['Powerfilm, Soltronic Semi-Flex with Sunpower cells, 21 x 44.5 x 0.08', 100.0]  # 'thin'
    }.freeze

    def cost_audit_pv_ground(model, prototype_creator)
      @costing_report['renewables']['pv'] = []
      pv_ground_total_cost = 0.0

      # Gather PV information from the model
      model.getGeneratorPVWattss.sort.each do |generator_PVWatt|

        tags = ['renewables','pv']

        dc_system_capacity_w = generator_PVWatt.dcSystemCapacity()
        module_type = generator_PVWatt.moduleType()
        dc_system_capacity_kw = dc_system_capacity_w/1000

        # NOTE: Step numbers are based on Mike Lubun's spec document
        # Step 1: costing of concrete base
        concrete_base_costs = [

          # 2A: Concrete (yd3)
          item_cost(:hvac_size,     'concrete',              3000.0, quantity: 0.5 * dc_system_capacity_kw, tags: tags),

          # 2B: Excavation (yd3)
          item_cost(:hvac_size,     'Excavation_trench_4_6', 0.75,   quantity: 3.0 * dc_system_capacity_kw, tags: tags),

          # 2C: Concrete footing (each)
          item_cost(:hvac_material, 'concreteforms',                 quantity: 1.0 * dc_system_capacity_kw, tags: tags),

          # 2D: Backfill (each)
          item_cost(:hvac_material, 'Backfill ',                     quantity: 3.0 * dc_system_capacity_kw, tags: tags),

          # 2E: Compaction (yd3)
          item_cost(:hvac_size,     'Compaction_WalkBehind', 4.0,    quantity: 3.0 * dc_system_capacity_kw, tags: tags),

          # 2F: Underground electrical duct
          item_cost(:hvac_size,     'groundconduit',         1.5,    quantity: 100.0,                       tags: tags)
        ]

        # 2G: Grounding
        pv_ground_grounding = [
          item_cost(:hvac_size,     'Ground_Rod',           10.0,  quantity: 1.0,           tags: tags),
          item_cost(:hvac_material, 'Exo_weld',                    quantity: 2.0,           tags: tags),

          # ground wire 4/0
          item_cost(:hvac_material_desc, 'Wire_copper_stranded', '4/0', quantity: 100.0 / 100.0, tags: tags),

          # ground wire #6
          item_cost(:hvac_size,     'Wire_copper_solid',    6.0,   quantity: 20.0,          tags: tags),

          # wire brazing
          item_cost(:hvac_size,     'Brazed_connection',    6.0,   quantity: 1.0,           tags: tags)
        ].inject(:+)

        # 2H: Total cost of concrete base (2A + 2B + 2C + 2D + 2E + 2F + 2G)
        costing_of_concrete_base = (concrete_base_costs << pv_ground_grounding).inject(:+)

        # Step 3: PV modules racking costing
        pv_ground_racking = item_cost(:hvac_size, 'pvgroundmount', 6.0,
                                      quantity: dc_system_capacity_kw * 1.0, tags: tags)

        # Step 4: PV module costing
        # NOTE: The OSM file does not show total area of PV panels; instead
        # it shows the total wattage of PV panels. So, for the calculation of
        # number of PV panels, we have assumed that a specific module is being
        # used based on the module type that we can get from the OSM file. In
        # this way, we know the wattage of each PV panel; so, we can calculate
        # number of PV panels.
        pv_module_description, pv_module_wattage = PV_GROUND_MODULES[module_type]
        pv_ground_costing_pv_module = item_cost(:hvac_desc_size, pv_module_description, pv_module_wattage,
                                                quantity: dc_system_capacity_w / pv_module_wattage, tags: tags)

        # Step 5: PV wiring costing (wire in CLF, conduit in LF)
        pv_ground_wiring = item_cost(:hvac_size, 'Wire_copper_stranded', 6.0,
                                     quantity: dc_system_capacity_kw * 1.0, tags: tags) +
                           item_cost(:hvac_material, 'Conduit', quantity: dc_system_capacity_kw * 27.0, tags: tags)

        # Step 6: PV inverter costing (inverters themselves and their boxes)
        if dc_system_capacity_kw < 4.0
          inverter_size = 3.0
          inverter_multiplier = 1.0
        elsif dc_system_capacity_kw == 4.0
          inverter_size = 4.0
          inverter_multiplier = 1.0
        elsif dc_system_capacity_kw > 4.0
          inverter_size = 4.0
          inverter_multiplier = dc_system_capacity_kw / 4.0
          inverter_multiplier = inverter_multiplier.ceil
        end
        pv_ground_inverter = item_cost(:hvac_size, 'inverter24', inverter_size,
                                       quantity: inverter_multiplier.to_f, tags: tags) +
                             item_cost(:hvac_material, 'pvbox', quantity: inverter_multiplier.to_f, tags: tags)

        # Step 7: Transformer costing
        # Based on Mike Lubun's costing spreadsheet
        transformer_types = [1.0, 2.0, 3.0, 5.0, 7.5, 10.0, 15.0, 25.0, 37.5, 50.0, 75.0, 100.0, 167.0]
        transformer_size, quantity_transformer = pv_ground_closest_size_and_quantity(
          dc_system_capacity_kw, transformer_types)

        pv_ground_transformer = item_cost(:hvac_size, 'Transformer_dry_low_voltage', transformer_size,
                                          quantity: quantity_transformer, tags: tags)

        # Step 8: Circuit breakers costing
        circuit_breaker240_types = [30.0, 60.0, 100.0, 200.0, 400.0, 600.0]
        circuit_breaker_amps = (dc_system_capacity_kw * 1000.0 * 1.5 / 24.0) * 1.25
        circuit_breaker_size, quantity_circuit_breakers = pv_ground_closest_size_and_quantity(
          circuit_breaker_amps, circuit_breaker240_types)

        pv_ground_circuit_breakers = item_cost(:hvac_size, 'Circuit_breaker240', circuit_breaker_size,
                                               quantity: quantity_circuit_breakers, tags: tags)

        # Step 9: Circuit breaker fuses costing
        circuit_breaker_fuse_250V_timedelay_types = [30.0, 5.0, 60.0, 100.0, 200.0, 400.0, 600.0]
        circuit_breaker_fuse_size, quantity_circuit_breaker_fuses = pv_ground_closest_size_and_quantity(
          circuit_breaker_amps, circuit_breaker_fuse_250V_timedelay_types)

        pv_ground_circuit_breaker_fuses = item_cost(:hvac_size, 'fuse_250V_timedelay', circuit_breaker_fuse_size,
                                                    quantity: quantity_circuit_breaker_fuses, tags: tags)

        # Step 10: PV fuses costing (fuses and combiner boxes)
        pv_ground_pv_fuses = item_cost(:hvac_size, 'fuse_120V', 15.0,
                                       quantity: (dc_system_capacity_kw * 1.0).ceil.to_f, tags: tags) +
                             item_cost(:hvac_material, 'pvcombinerbox',
                                       quantity: (dc_system_capacity_kw / 10.0).ceil.to_f, tags: tags)

        # Step 11: Disconnects costing (before inverter and after transformer)
        pv_ground_disconnects = item_cost(:hvac_size, 'Circuit_breaker240', 60.0,  quantity: 1.0, tags: tags) +
                                item_cost(:hvac_size, 'Circuit_breaker240', 600.0, quantity: 1.0, tags: tags)

        # Step 12: Calculate total cost of the ground mount PV system (sum of steps 2 to 11)
        pv_ground_total_cost_handle = costing_of_concrete_base +
                                      pv_ground_racking +
                                      pv_ground_costing_pv_module +
                                      pv_ground_wiring +
                                      pv_ground_inverter +
                                      pv_ground_transformer +
                                      pv_ground_circuit_breakers +
                                      pv_ground_circuit_breaker_fuses +
                                      pv_ground_pv_fuses +
                                      pv_ground_disconnects

        pv_ground_total_cost += pv_ground_total_cost_handle

        # Gather information for reporting.
        @costing_report['renewables']['pv'] << {
            'generator_PVWatt_name' => generator_PVWatt.name.to_s,
            'costing_of_concrete_base' => costing_of_concrete_base,
            'pv_ground_racking' => pv_ground_racking,
            'pv_ground_costing_pv_module' => pv_ground_costing_pv_module,
            'pv_ground_wiring' => pv_ground_wiring,
            'pv_ground_inverter' => pv_ground_inverter,
            'pv_ground_transformer' => pv_ground_transformer,
            'pv_ground_circuit_breakers' => pv_ground_circuit_breakers,
            'pv_ground_circuit_breaker_fuses' => pv_ground_circuit_breaker_fuses,
            'pv_ground_pv_fuses' => pv_ground_pv_fuses,
            'pv_ground_disconnects' => pv_ground_disconnects,
            'the_generator_PVWatt_total_cost' => pv_ground_total_cost_handle
        }

      end
      if pv_ground_total_cost > 0
        @costing_report['renewables']['pv'] << {
            'pv_ground_total_cost' => pv_ground_total_cost
        }
      end

      puts "\nGround-mounted PV costing data successfully generated. Total PV costs: $#{pv_ground_total_cost.round(2)}"

      return pv_ground_total_cost
    end #cost_audit_pv_ground(model, prototype_creator)

    # Picks the available size closest to the required value. If the value
    # exceeds the largest size, the largest size is used as many times as
    # needed.
    #
    # @param value [Float]          required size (e.g. kW or amps)
    # @param sizes [Array<Float>]   available sizes
    # @return [Array(Float, Float)] selected size and quantity
    def pv_ground_closest_size_and_quantity(value, sizes)
      max_size = sizes.max
      return [sizes.sort_by { |item| (value - item).abs }.first, 1.0] if value <= max_size
      return [max_size, (value / max_size).ceil.to_f]
    end
  end
end
