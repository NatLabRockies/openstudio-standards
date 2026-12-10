module BTAP
  class Costing

    # This function gets all costs associated with boilers (i.e., boilers,
    # pumps, flues, electrical lines and boxes, fuel lines and distribution
    # piping to zonal heating units).
    def boiler_costing(model, prototype_creator)

      # Global flag to determine if a GSHP is present.
      @gshp_flag = false

      # Global flag to determine if a AWHP is present.
      @awhp_flag = false

      totalCost = 0.0

      # Get regional mechanical and electrical cost factors for this province and city.
      regional_material, regional_installation, reg_mat_elec, reg_lab_elec = get_hvac_regional_factors

      template_type = prototype_creator.template

      plant_loop_info = {}
      plant_loop_info[:boilers] = []
      plant_loop_info[:boilerpumps] = []

      # Iterate through the plant loops to get boiler & pump data.
      model.getPlantLoops.each do |plant_loop|
        next unless (plant_loop.name.get.to_s.downcase == "hot water loop") ||
                    (plant_loop.name.get.to_s.downcase == "hw plantloop")

        plant_loop.supplyComponents.each do |supply_comp|
          if supply_comp.to_BoilerHotWater.is_initialized
            boiler = supply_comp.to_BoilerHotWater.get
            boiler_info = {}
            plant_loop_info[:boilers] << boiler_info
            boiler_info[:name] = boiler.name.get

            # 2020-09-01 CK Include efficiency for boiler upgrade costing.
            boiler_info[:efficiency] = boiler.nominalThermalEfficiency.to_f
            if boiler.fuelType =~ /Electric/i
              boiler_info[:fueltype] = 'ElecBoilers'
            elsif boiler.fuelType =~ /NaturalGas/i
              boiler_info[:fueltype] = 'GasBoilers'

              # 2020-09-01 CK Include modifications for condensing and pulse gas boilers.
              if boiler_info[:efficiency] >= 0.827 && boiler_info[:efficiency] < 0.9
                boiler_info[:fueltype] = "CondensingBoilers"
              elsif boiler_info[:efficiency] >= 0.9
                boiler_info[:fueltype] = "PulseBoilers"
              end
            elsif boiler.fuelType =~ /Oil/i  # Oil, FuelOil, FuelOil#2
              boiler_info[:fueltype] = 'OilBoilers'
            end
            boiler_info[:nominal_capacity] = boiler.nominalCapacity.to_f / 1000 # kW
          elsif supply_comp.to_PumpConstantSpeed.is_initialized
            plant_loop_info[:boilerpumps] << get_pump_info(supply_comp.to_PumpConstantSpeed.get)
          elsif supply_comp.to_PumpVariableSpeed.is_initialized
            plant_loop_info[:boilerpumps] << get_pump_info(supply_comp.to_PumpVariableSpeed.get)
          elsif supply_comp.to_HeatPumpWaterToWaterEquationFitHeating.is_initialized
            gshp = supply_comp.to_HeatPumpWaterToWaterEquationFitHeating.get
            gshp_info = {}
            gshp_info[:fueltype] = 'wshp'
            gshp_info[:name] = gshp.name.to_s
            gshp_info[:nominal_capacity] = get_sized_value(gshp, 'RatedHeatingCapacity')/1000.0
            plant_loop_info[:boilers] << gshp_info
            @gshp_flag = true
          elsif supply_comp.to_HeatPumpPlantLoopEIRHeating.is_initialized
            awhp = supply_comp.to_HeatPumpPlantLoopEIRHeating.get
            awhp_info = {}
            awhp_info[:fueltype] = 'Airtowaterhp'
            awhp_info[:name] = awhp.name.to_s
            awhp_info[:nominal_capacity] = get_sized_value(awhp, 'ReferenceCapacity')/1000.0
            plant_loop_info[:boilers] << awhp_info
            @awhp_flag = true
          end
        end
      end

      boilerCost = 0.0 ; thisBoilerCost = 0.0 ; flueCost = 0.0 ; utilCost = 0.0 ; hasFuelLine = false
      numBoilers = 0 ; multiplier = 1.0 ; primaryFuel = ''; primaryCap = 0 ; backupBoiler = false
      util_dist = @attributes.geometry_data["util_dist"]

      # Get costs associated with each boiler
      plant_loop_info[:boilers].each do |boiler|

        # Get primary/secondary/backup boiler cost based on fuel type and
        # capacity for each boiler.
        # 06-Sep-2019 JTB: Added check for no 'Primary' or 'Secondary' label and
        #   assume primary. This boiler prefix name seemed to disappear after
        #   the heat pump work was committed.
        numBoilers += 1
        if boiler[:name]     =~ /primary/i ||
          (boiler[:name]     !~ /primary/i &&
           boiler[:name]     !~ /secondary/ && numBoilers == 1) ||
          (boiler[:fueltype] == 'wshp') ||
          (boiler[:fueltype] == 'Airtowaterhp')

          primaryFuel = boiler[:fueltype]
          primaryCap = boiler[:nominal_capacity]
          # 2020-09-02 CK: Assume condensing oil boilers cost twice as much as non-condensing oil boilers.
          boilerMatScale = boiler[:fueltype] == 'OilBoilers' && boiler[:efficiency] >= 0.9 ? 2.0 : 1.0
          thisBoilerCost = getLocalizedHVACCost(boiler[:name], boiler[:fueltype], boiler[:nominal_capacity], false,
                                                regional_material, regional_installation, material_scale: boilerMatScale)

          # Flue and utility component costs (for gas and oil boilers only)
          # 2020-09-02 CK: Include pulse and condensing gas boilers to those
          #   with utility component costs.
          if boiler[:fueltype] == 'GasBoilers'        ||
             boiler[:fueltype] == 'OilBoilers'        ||
             boiler[:fueltype] == 'CondensingBoilers' ||
             boiler[:fueltype] == 'PulseBoilers'

            # Calculate flue costs once since flues are combined by header when
            # there are multiple units.
            thisFlueCost = get_flue_cost(regional_material, regional_installation)

            # Header cost is only non-zero if there is a secondary/backup
            # gas/oil boiler.
            headerCost = 0.0
          else  # Electric has no flue
            thisFlueCost = 0.0 ; headerCost = 0.0
          end

          # Electric utility cost components (i.e., power lines).
          # Calculate utility cost for primary boiler only since multiple
          # boilers use common utilities.

          # 2020-09-02 CK Adding Condensing and Pulse boilers to those that need
          #   additional connections
          if boiler[:fueltype] == 'GasBoilers'        ||
             boiler[:fueltype] == 'CondensingBoilers' ||
             boiler[:fueltype] == 'PulseBoilers'

            # Gas boilers require fuel line + valves + connectors and electrical
            # conduit.
            utilCost += get_fuel_line_cost(util_dist, 1, regional_material, regional_installation) +
                        get_elec_utility_cost(util_dist, reg_mat_elec, reg_lab_elec)
            hasFuelLine = true

          elsif boiler[:fueltype] == 'OilBoilers'

            # Oil boilers require fuel line+valves+connectors and electrical conduit

            # Oil filtering system (#4)
            oilFilterCost = cost_material(get_cost_info(mat: 'OilLine', unit: 'each'), regional_material, regional_installation, quantity: multiplier)

            # 2000 USG above ground tank (#5)
            oilTankCost = cost_material(get_cost_info(mat: 'OilTanks', size: 2000), regional_material, regional_installation, quantity: multiplier)

            utilCost += get_fuel_line_cost(util_dist, 1, regional_material, regional_installation) +
                        get_elec_utility_cost(util_dist, reg_mat_elec, reg_lab_elec) +
                        oilFilterCost + oilTankCost
            hasFuelLine = true

          elsif boiler[:fueltype].to_s.downcase == 'elecboilers' || boiler[:fueltype].to_s.downcase == 'wshp'

            # Electric boilers require only conduit
            utilCost += get_elec_utility_cost(util_dist, reg_mat_elec, reg_lab_elec)

          elsif boiler[:fueltype].to_s.downcase == 'airtowaterhp'

            # Add heating buffer tank for awhp
            utilCost += cost_material(get_cost_info(mat: 'solartank', size: 450), regional_material, regional_installation, quantity: multiplier)
          end

        elsif boiler[:name] =~ /secondary/i || numBoilers > 1
          if boiler[:nominal_capacity] > 0.1

            # A secondary boiler exists so use it for costing
            # 2020-09-02 CK: Assume condensing oil boilers cost twice as much as
            #   non-condensing oil boilers
            boilerMatScale = boiler[:fueltype] == 'OilBoilers' && boiler[:efficiency] >= 0.9 ? 2.0 : 1.0
            thisBoilerCost = getLocalizedHVACCost(boiler[:name], boiler[:fueltype], boiler[:nominal_capacity], false,
                                                  regional_material, regional_installation, material_scale: boilerMatScale)
          else

            # Use existing value of thisBoilerCost to represent a backup boiler!
            # This just doubles the cost of the primary boiler.
            # 2023-04-25:  Leaving backup boiler in energy model but no longer
            #   costing.
            backupBoiler = false
            thisBoilerCost = 0.0
            numBoilers -= 1
          end

          # Flue costs set to zero if secondary boiler since already calculated
          # in primary.
          thisFlueCost = 0.0

          # Check if need a flue header (i.e., there are both primary and
          # secondary/backup boilers)
          if thisBoilerCost > 0.0 && ((backupBoiler && primaryFuel != 'ElecBoilers') ||
             (boiler[:fueltype] != 'ElecBoilers' && boiler[:fueltype] != 'wshp' && boiler[:fueltype] != 'Airtowaterhp'))

            headerCost = get_flue_header_cost(numBoilers, regional_material, regional_installation)
          else
            headerCost = 0.0
          end
        end
        boilerCost += thisBoilerCost
        flueCost   += thisFlueCost + headerCost
        if numBoilers > 1 && hasFuelLine

          # Adjust utility cost for extra fuel line fitting cost.
          utilCost += get_fuel_line_cost(0.0, numBoilers - 1, regional_material, regional_installation)
        end
      end

      # Boiler pump costs.
      pumpCost = 0.0; pipingToPumpCost = 0.0; numPumps = 0; pumpName = ''; pumpSize = 0.0 ; pumpFlow = 0.0

      # Add pump costing for the backup boiler pump if there is more than one
      # boiler but only one pump.
      backupPump = numBoilers > 1 && plant_loop_info[:boilerpumps].size < 2
      pumpMult = backupPump ? 2.0 : 1.0
      plant_loop_info[:boilerpumps].each do |pump|
        numPumps += 1

        # Cost variable and constant volume pumps the same (the difference is in
        # extra cost for VFD controller)
        pumpSize = pump[:size]; pumpName = pump[:name]
        pumpFlow += pump[:water_flow_m3_per_s].to_f
        pumpCost += getLocalizedHVACCost(pumpName, 'Pumps', pumpSize, false, regional_material, regional_installation, quantity: pumpMult)
        if pump[:name] =~ /variable/i

          # Cost the VFD controller for the variable pump.
          pumpCost += getLocalizedHVACCost(pumpName, 'VFD', pumpSize, false, reg_mat_elec, reg_lab_elec, quantity: pumpMult)
        end
      end
      if backupPump
        numPumps = 2  # Reset the number of pumps for piping costs below.
      end

      # Double the pump costs to accomodate the costing of a backup pumps for
      # each boiler!
      # No longer costing backup pumps.

      # Boiler water piping to pumps cost: Add piping elbows, valves and
      # insulation from the boiler(s) to the pumps(s) assuming a pipe diameter
      # of 1” and a distance of 10 ft per pump.
      if numBoilers > 0

        # Pump piping cost is multiplied by the number of boilers.
        pipingToPumpCost = get_piping_to_pump_cost(numPumps * numBoilers, regional_material, regional_installation)

        hdrDistributionCost = getHeaderPipingDistributionCost(
          regional_material, regional_installation, reg_mat_elec, reg_lab_elec, pumpFlow)

      else
        pipingToPumpCost = 0
        hdrDistributionCost = 0
      end

      totalCost = boilerCost + flueCost + utilCost + pumpCost + pipingToPumpCost + hdrDistributionCost

          @costing_report['heating_and_cooling']['plant_equipment']  << {
          'type'                                   => 'boilers',
          'nom_flr2flr_hght_ft'                    => @attributes.geometry_data["nominal_flr2flr_height"].round(1),
          'ht_roof_ft'                             => @attributes.geometry_data["ht_roof"].round(1),
          'longest_distance_to_ext_ft'             => @attributes.geometry_data["horizontal_dist"].round(1),
          'wiring_and_gas_connections_distance_ft' => @attributes.geometry_data["util_dist"].round(1),
          'equipment_cost'                         => boilerCost.round(0),
          'flue_cost'                              => flueCost.round(0),
          'wiring_and_gas_connections_cost'        => utilCost.round(0),
          'pump_cost'                              => pumpCost.round(0),
          'piping_to_pump_cost'                    => pipingToPumpCost.round(0),
          'header_distribution_cost'               => hdrDistributionCost.round(0),
          'total_cost'                             => totalCost.round(0)
      }
      puts "\nHVAC Boiler costing data successfully generated. Total boiler costs: $#{totalCost.round(0)}"

      return totalCost
    end

    # --------------------------------------------------------------------------
    # Chiller costing is similar to boiler costing above
    # --------------------------------------------------------------------------
    def chiller_costing(model, prototype_creator)

      totalCost = 0.0

      # Get regional mechanical and electrical cost factors for this province and city.
      regional_material, regional_installation, reg_mat_elec, reg_lab_elec = get_hvac_regional_factors

      template_type = prototype_creator.template

      chillerCost = 0.0 ; thisChillerCost = 0.0 ; flueCost = 0.0 ; utilCost = 0.0
      plant_loop_info = {}
      plant_loop_info[:chillers] = []
      plant_loop_info[:chillerpumps] = []
      awhp_chiller = false

      # Iterate through the plant loops to get chiller & pump data.
      model.getPlantLoops.each do |plant_loop|
        next unless (plant_loop.name.get.to_s.downcase == "chilled water loop") || (plant_loop.name.get.to_s.downcase == "chw plantloop")
        plant_loop.supplyComponents.each do |supply_comp|
          if supply_comp.to_ChillerElectricEIR.is_initialized #|| supply_comp.to_ChillerGasEIR.is_initialized
            chiller = supply_comp.to_ChillerElectricEIR.get
            chiller_info = {}
            plant_loop_info[:chillers] << chiller_info
            chiller_info[:name] = chiller.name.get
            if chiller_info[:name] =~ /WaterCooled/i
              if chiller_info[:name] =~ /Absorption/i
                chiller_info[:type] = 'HotAbsChiller'
                chiller_info[:fuel] = 'NaturalGas'
              elsif chiller_info[:name] =~ /Direct Gas/i
                chiller_info[:type] = 'GasAbsChiller'
                chiller_info[:fuel] = 'NaturalGas'
              elsif chiller_info[:name] =~ /Centrifugal/i
                chiller_info[:type] = 'CentChillerWater'
                chiller_info[:fuel] = 'Electric'
              elsif chiller_info[:name] =~ /Reciprocating/i
                chiller_info[:type] = 'RecChillerWater'
                chiller_info[:fuel] = 'Electric'
              elsif chiller_info[:name] =~ /Scroll/i
                chiller_info[:type] = 'ScrollChillerWater'
                chiller_info[:fuel] = 'Electric'
              elsif chiller_info[:name] =~ /Screw/i
                chiller_info[:type] = 'ScrewChillerWater'
                chiller_info[:fuel] = 'Electric'
              end
            elsif chiller_info[:name] =~ /AirCooled/i
              if chiller_info[:name] =~ /Reciprocating/i
                chiller_info[:type] = 'RecChillerAir'
                chiller_info[:fuel] = 'Electric'
              elsif chiller_info[:name] =~ /Scroll/i
                chiller_info[:type] = 'ScrollChillerAir'
                chiller_info[:fuel] = 'Electric'
              elsif chiller_info[:name] =~ /Screw/i
                chiller_info[:type] = 'ScrewChillerAir'
                chiller_info[:fuel] = 'Electric'
              elsif chiller_info[:name] =~ /DX/i
                chiller_info[:type] = 'DXChiller'
                chiller_info[:fuel] = 'Electric'
              end
            end
            chiller_info[:reference_capacity] = chiller.referenceCapacity.to_f / 1000 # kW
          elsif supply_comp.to_HeatPumpPlantLoopEIRCooling.is_initialized
            chiller = supply_comp.to_HeatPumpPlantLoopEIRCooling.get
            chiller_info = {}
            chiller_info[:name] = chiller.name.get
            chiller_info[:type] = 'Airtowaterhp'
            chiller_info[:fuel] = 'Electric'
            chiller_info[:reference_capacity] = get_sized_value(chiller, 'ReferenceCapacity') / 1000 # kW
            awhp_chiller = true
            plant_loop_info[:chillers] << chiller_info
          elsif supply_comp.to_PumpConstantSpeed.is_initialized
            plant_loop_info[:chillerpumps] << get_pump_info(supply_comp.to_PumpConstantSpeed.get)
          elsif supply_comp.to_PumpVariableSpeed.is_initialized
            plant_loop_info[:chillerpumps] << get_pump_info(supply_comp.to_PumpVariableSpeed.get)
          end
        end
      end

      # Get costs associated with each chiller.
      numChillers = 0 ; multiplier = 1.0
      primaryFuel = ''; primaryCap = 0

      plant_loop_info[:chillers].each do |chiller|

        # Get primary/secondary/backup chiller cost based on type and capacity
        # for each chiller.
        # 06-Sep-2019 JTB: Added check for no 'Primary' or 'Secondary' label and
        #    assume primary. This chiller prefix name seemed to disappear after
        #    the heat pump work was committed.
        numChillers += 1
        if chiller[:type].to_s.downcase == 'airtowaterhp'
          primaryFuel = chiller[:fuel]
          primaryCap = chiller[:reference_capacity] # kW

          # Add cooling buffer tank for AWHP.
          # Costing for AWHP only buffer tank, AWHP included in boiler cost.
          thisChillerCost = cost_material(get_cost_info(mat: 'solartank', size: 450), regional_material, regional_installation, quantity: multiplier)

          # Include 2 expansion tanks for AWHP.
          thisChillerCost += cost_material(get_cost_info(mat: 'ExpansionTanks', size: 60), regional_material, regional_installation, quantity: multiplier * 2)

          # Include glycol cost.
          thisChillerCost += cost_material(get_cost_info(mat: 'glycol'), regional_material, regional_installation, quantity: multiplier * 2)

          thisFlueCost = 0.0 ; headerCost = 0.0
        elsif ((chiller[:name].to_s.downcase =~ /primary/i || (chiller[:name] !~ /primary/i && chiller[:name] !~ /secondary/i && numChillers == 1)) || (@gshp_flag))
          primaryFuel = chiller[:fuel]
          primaryCap = chiller[:reference_capacity] #kW
          if not chiller[:name].include?("ChillerElectricEIR_VSDCentrifugalWaterChiller")
            thisChillerCost = getLocalizedHVACCost(chiller[:name], chiller[:type], chiller[:reference_capacity], false, regional_material, regional_installation)
          elsif chiller[:name].include?("ChillerElectricEIR_VSDCentrifugalWaterChiller")
            thisChillerCost = vsd_chiller_cost(primaryCap: primaryCap)
          end

          # Flue cost for gas (absorption) chillers!
          if chiller[:fuel] == 'NaturalGas'

            # Calculate flue costs once since flues are combined by header when
            # there are multiple units.
            thisFlueCost = get_flue_cost(regional_material, regional_installation)

            # Header cost only non-zero if there is a secondary/backup gas/oil boiler
            headerCost = 0.0
          else  # Electric
            thisFlueCost = 0.0 ; headerCost = 0.0
          end

          # Electric utility costs (i.e., power lines).
          # Calculate utility cost components for primary chiller only since
          # multiple chillers use common utilities.

          if chiller[:fuel] == 'NaturalGas'

            # Gas chillers require fuel line + valves + connectors and
            # electrical conduit.
            utilCost += get_fuel_line_cost(@attributes.geometry_data["util_dist"], 1, regional_material, regional_installation) +
                        get_elec_utility_cost(@attributes.geometry_data["util_dist"], reg_mat_elec, reg_lab_elec)

          else # Electric

            # Electric chillers require only conduit.
            utilCost += get_elec_utility_cost(@attributes.geometry_data["util_dist"], reg_mat_elec, reg_lab_elec)
          end

        elsif (chiller[:name].to_s.downcase =~ /secondary/i || numChillers > 1)
          if chiller[:reference_capacity] <= 0.1

            # Chiller cost is zero!
            thisChillerCost = 0.0
            numChillers -= 1
          else

            # A secondary chiller exists so use it for costing.
            if not chiller[:name].include?("ChillerElectricEIR_VSDCentrifugalWaterChiller")
              thisChillerCost = getLocalizedHVACCost(chiller[:name], chiller[:type], chiller[:reference_capacity], false, regional_material, regional_installation)
            elsif chiller[:name].include?("ChillerElectricEIR_VSDCentrifugalWaterChiller")
              thisChillerCost = vsd_chiller_cost(primaryCap: primaryCap)
            end
          end

          # Flue costs set to zero if secondary chiler since already calculated
          # in primary (if gas absorption).
          thisFlueCost = 0.0

          # Check if need a flue header (i.e., both primary and secondary
          # chillers are gas absorption).
          if thisChillerCost > 0.0 && primaryFuel == 'NaturalGas' && chiller[:fuel] == 'NaturalGas'

            headerCost = get_flue_header_cost(numChillers, regional_material, regional_installation)
          else
            headerCost = 0.0
          end
        end
        chillerCost += thisChillerCost
        flueCost    += thisFlueCost + headerCost
        if numChillers > 1 && primaryFuel == 'NaturalGas'
          # Adjust utility cost for extra fuel line fitting cost
          utilCost += get_fuel_line_cost(0.0, numChillers - 1, regional_material, regional_installation)
        end
        if numChillers < 2

          # Create a cost for a backup chiller by doubling cost of primary chiller
          # 2023-04-25:  Although backup chillers may be modeled we are no
          #   longer counting them.
          numChillers = 1
        end
      end

      # Chiller pump costs.
      pumpCost = 0.0; pipingToPumpCost = 0.0; numPumps = 0; pumpName = ''; pumpSize = 0.0 ; pumpFlow = 0.0

      # Pumps are doubled for AWHP chillers. Pump costing is also added for
      # additional chillers if there is more than one chiller but only one
      # pump.
      backupPump = numChillers > 1 && plant_loop_info[:chillerpumps].size < 2
      pumpMult = (awhp_chiller ? 2.0 : 1.0) * (backupPump ? 2.0 : 1.0)
      plant_loop_info[:chillerpumps].each do |pump|
        numPumps += 1

        # Cost variable and constant volume pumps the same (the difference is in
        # extra cost for VFD controller).
        pumpSize = pump[:size]; pumpName = pump[:name]
        pumpFlow += pump[:water_flow_m3_per_s].to_f
        pumpCost += getLocalizedHVACCost(pumpName, 'Pumps', pumpSize, false, regional_material, regional_installation, quantity: pumpMult)
        if pump[:name] =~ /variable/i

          # Cost the VFD controller for the variable pump costed above.
          pumpCost += getLocalizedHVACCost(pumpName, 'VFD', pumpSize, false, reg_mat_elec, reg_lab_elec, quantity: pumpMult)
        end
      end
      if backupPump
        numPumps    = 2  # Reset the number of pumps for piping costs below.
        numChillers = 2
      end

      # Double the pump costs to accomodate the costing of backup pumps for
      # each chiller!
      # CK 2023-06-23: No longer costing backup pump

      # Chiller water piping cost: Add piping elbows, valves and insulation
      # from the chiller(s) to the pumps(s) assuming a pipe diameter of 1” and a
      # distance of 10 ft per pump.
      if numChillers > 0

        # Pump piping cost is doubled for AWHP chillers and multiplied by the
        # number of chillers.
        pipingToPumpCost = get_piping_to_pump_cost(numPumps * (awhp_chiller ? 2 : 1) * numChillers,
                                                   regional_material, regional_installation)

        hdrDistributionCost = getHeaderPipingDistributionCost(
          regional_material, regional_installation, reg_mat_elec, reg_lab_elec, pumpFlow)

      else
        pipingToPumpCost = 0
        hdrDistributionCost = 0
      end

      totalCost = chillerCost + flueCost + utilCost + pumpCost + pipingToPumpCost + hdrDistributionCost

      @costing_report['heating_and_cooling']['plant_equipment']  << {
          'type'                                   => 'chillers',
          'nom_flr2flr_hght_ft'                    => @attributes.geometry_data["nominal_flr2flr_height"].round(1),
          'ht_roof_ft'                             => @attributes.geometry_data["ht_roof"].round(1),
          'longest_distance_to_ext_ft'             => @attributes.geometry_data["horizontal_dist"].round(1),
          'wiring_and_gas_connections_distance_ft' => @attributes.geometry_data["util_dist"].round(1),
          'equipment_cost'                         => chillerCost.round(0),
          'flue_cost'                              => flueCost.round(0),
          'wiring_and_gas_connections_cost'        => utilCost.round(0),
          'pump_cost'                              => pumpCost.round(0),
          'piping_to_pump_cost'                    => pipingToPumpCost.round(0),
          'header_distribution_cost'               => hdrDistributionCost.round(0),
          'total_cost'                             => totalCost.round(0)
      }

      puts "\nHVAC Chiller costing data successfully generated. Total chiller costs: $#{totalCost.round(0)}"

      return totalCost
    end

    # --------------------------------------------------------------------------
    # Cooling tower (i.e., chiller condensor loop cooling) costing
    # --------------------------------------------------------------------------
    def coolingtower_costing(model, prototype_creator)

      totalCost = 0.0

      # Get regional mechanical and electrical cost factors for this province and city.
      regional_material, regional_installation, reg_mat_elec, reg_lab_elec = get_hvac_regional_factors

      template_type = prototype_creator.template

      cltowerCost = 0.0
      thisClTowerCost = 0.0
      utilCost = 0.0
      plant_loop_info = {}
      plant_loop_info[:coolingtowers] = []
      plant_loop_info[:coolingtowerpumps] = []
      plant_loop_info[:groundloops] = []
      cltowertype = 'cooling_towers'

      # Iterate through the plant loops to get cooling tower & pump data.
      model.getPlantLoops.each do |plant_loop|
        next unless (plant_loop.name.get.to_s =~ /Condenser Water Loop/i) || (plant_loop.name.get.to_s =~ /Condenser PlantLoop GLHX/i)
        plant_loop.supplyComponents.each do |supply_comp|
          if supply_comp.to_CoolingTowerSingleSpeed.is_initialized
            cltower = supply_comp.to_CoolingTowerSingleSpeed.get
            cltower_info = {}
            plant_loop_info[:coolingtowers] << cltower_info
            cltower_info[:name] = cltower.name.get
            cltower_info[:type] = 'ClgTwr'  # Material lookup name
            cltower_info[:fanPoweratDesignAirFlowRate] = cltower.fanPoweratDesignAirFlowRate.to_f / 1000 # kW
            cltower_info[:capacity] = model.sqlFile().get().execAndReturnFirstDouble("SELECT Value FROM " +
              "TabularDataWithStrings WHERE ReportName='EquipmentSummary' AND ReportForString='Entire Facility' AND " +
              "TableName='Central Plant' AND ColumnName='Nominal Capacity' AND " +
              "RowName='#{cltower_info[:name].upcase}' ").to_f / 1000 # kW
          elsif supply_comp.to_PumpConstantSpeed.is_initialized
            plant_loop_info[:coolingtowerpumps] << get_pump_info(supply_comp.to_PumpConstantSpeed.get)
          elsif supply_comp.to_PumpVariableSpeed.is_initialized
            plant_loop_info[:coolingtowerpumps] << get_pump_info(supply_comp.to_PumpVariableSpeed.get)
          elsif supply_comp.to_DistrictHeating.is_initialized
            groundLoop = supply_comp.to_DistrictHeating.get
            groundLoop_info = {}
            groundLoop_info[:name] = groundLoop.name.to_s
            groundLoop_info[:nominal_capacity] = get_sized_value(groundLoop, 'NominalCapacity')/1000.0
            # Get flow rate to ground loop
            groundLoop_info[:plant_loop_flow_rate_m3ps] = get_sized_value(plant_loop, 'MaximumLoopFlowRate')
            plant_loop_info[:groundloops] << groundLoop_info
          elsif supply_comp.to_DistrictCooling.is_initialized
            groundLoop = supply_comp.to_DistrictCooling.get
            groundLoop_info = {}
            groundLoop_info[:name] = groundLoop.name.to_s
            groundLoop_info[:nominal_capacity] = get_sized_value(groundLoop, 'NominalCapacity')/1000.0
            # Get flow rate to ground loop
            groundLoop_info[:plant_loop_flow_rate_m3ps] = get_sized_value(plant_loop, 'MaximumLoopFlowRate')
            plant_loop_info[:groundloops] << groundLoop_info
          end
        end
      end

      # Get costs associated with each cooling tower.
      numTowers = 0 ; multiplier = 1.0

      # Cooling tower equipment and piping costs are replaced by the ground
      # loop costs if there is a GSHP ground loop.
      hasGroundLoop = !plant_loop_info[:groundloops].empty?

      plant_loop_info[:coolingtowers].each do |cltower|

        # Get cooling tower cost based on capacity.
        numTowers += 1
        if hasGroundLoop
          thisClTowerCost = 0.0
        elsif numTowers == 1
          thisClTowerCost = getLocalizedHVACCost(cltower[:name], cltower[:type], cltower[:capacity], false, regional_material, regional_installation)
        else  # Multiple cooling towers
          if cltower[:capacity] <= 0.1

            # Cooling tower cost is zero!
            thisClTowerCost = 0.0
          else

            # A second cooling tower exists so use it for costing.
            thisClTowerCost = getLocalizedHVACCost(cltower[:name], cltower[:type], cltower[:capacity], false, regional_material, regional_installation)
          end
        end
        cltowerCost += thisClTowerCost

        # Electric utility costs (i.e., power lines) for cooling tower(s).
        utilCost += get_elec_utility_cost(@attributes.geometry_data["ht_roof"] + 20, reg_mat_elec, reg_lab_elec)
      end

      # Cooling Tower (condensor) pump costs.
      pumpCost = 0.0; pipingCost = 0.0; numPumps = 0; pumpName = ''; pumpSize = 0.0
      plant_loop_info[:coolingtowerpumps].each do |pump|
        numPumps += 1

        # Cost variable and constant volume pumps the same (VFD controller added
        # if variable)
        pumpSize = pump[:size]; pumpName = pump[:name]
        pumpCost += getLocalizedHVACCost(pumpName, 'Pumps', pumpSize, false, regional_material, regional_installation)
        if pump[:name] =~ /variable/i

          # Cost the VFD controller for the variable pump costed above.
          pumpSize = pump[:size]; pumpName = pump[:name]
          pumpCost += getLocalizedHVACCost(pumpName, 'VFD', pumpSize, false, reg_mat_elec, reg_lab_elec)
        end
      end

      # Chiller water piping cost: Add piping elbows, valves and insulation
      # from the chiller(s) to the pumps(s) assuming a pipe diameter of 1” and a
      # distance of 10 ft per pump.
      if numTowers > 0 && !hasGroundLoop
        pipeLength = @attributes.geometry_data["ht_roof"] * 2 + 10 * numPumps

        # 4 inch Steel pipe (vertical + horizontal)
        pipingCost += getLocalizedHVACCost('4 inch steel pipe', 'SteelPipe', 4, true, regional_material, regional_installation,
                                           quantity: pipeLength)

        # 4 inch Steel pipe insulation (vertical + horizontal)
        pipingCost += getLocalizedHVACCost('1 inch pipe insulation', 'PipeInsulation', 4, true, regional_material, regional_installation,
                                           quantity: pipeLength)

        # 4 inch Steel pipe elbow.
        pipingCost += getLocalizedHVACCost('4 inch steel pipe tee', 'SteelPipeTee', 4, true, regional_material, regional_installation,
                                           quantity: 1.0 * numPumps)

        # 4 inch valves.
        pipingCost += getLocalizedHVACCost('4 inch BFly valves', 'ValvesBFly', 4, true, regional_material, regional_installation,
                                           quantity: 1.0 * numPumps)
      end

      # NOTE: No extra costs for piping for backup condenser pump or multiple
      # cooling towers.

      # Calculate GSHP ground loop cost and interior piping.
      if hasGroundLoop

        # GSHP ground loop cost.
        # Not applying localization because costs are currently national
        # estimates only (2023-06-19)
        cltowertype = 'ground_loop'
        largest_loop = plant_loop_info[:groundloops].max_by { |groundloop| groundloop[:nominal_capacity] }
        nominal_capacity = largest_loop[:nominal_capacity].to_f
        # Material cost only (regional factors of 100% and labour excluded).
        cltowerCost = getLocalizedHVACCost('GSHP ground loop', 'gshp_ground_loop', '', true, 100.0, 0.0,
                                           quantity: nominal_capacity)

        # GSHP piping from building to bore field cost.
        # Not applying localization because costs are currently national
        # estimates only (2023-06-19)
        gshp_dist = 50
        loop_flow = largest_loop[:plant_loop_flow_rate_m3ps]
        pipe_dia_mm = d = Math.sqrt(1.273*loop_flow/2.0)*1000
        pipingCost = getLocalizedHVACCost('GSHP outdoor piping cost', 'gshp_buried_pipe', pipe_dia_mm, false, 100.0, 0.0,
                                          quantity: gshp_dist)

        # Interior piping cost.
        # Get mechanical room lacotion (assume this is where the GSHP is)
        mech_centroid = @attributes.mech_room["space_centroid"]

        # Determine the length to the largest exterior wall.
        ground_spaces = []
        pipe_dists = []

        # Determine the exterior ground walls touching the ground.
        # Get the spaces.
        model.getSpaces.sort.each do |space|
          ground_surf = false

          # Get the surfaces for the space and determine if any are contacting
          # the ground. If one is add it to the array of spaces.
          space.surfaces.sort.each do |surface|
            if surface.isGroundSurface
              ground_surf = true
            end
          end
          ground_spaces << space if ground_surf == true
        end

        # Go through all of the spaces contacting the ground.
        ground_spaces.sort.each do |ground_space|
          # Go through all of the surfaces for the space and determine which are
          # exterior or foundation walls.
          ext_walls = ground_space.surfaces.select{ |surf|
            surf.surfaceType == 'Wall' &&
            (surf.outsideBoundaryCondition == 'Outdoors' || surf.outsideBoundaryCondition == 'Foundation') }

          # Get the largest exterior wall and the distance to its centroid to
          # the mech room centroid.
          unless ext_walls.empty?
            ext_wall = ext_walls.max_by { |ext_wall| ext_wall.grossArea.to_f }
            pipe_dists << {
              wall: ext_wall,
              pipe_dist: ((ext_wall.centroid.x.to_f + ground_space.xOrigin.to_f - mech_centroid[0].to_f).abs + (ext_wall.centroid.y.to_f + ground_space.yOrigin.to_f - mech_centroid[1].to_f).abs + (ext_wall.centroid.z.to_f + ground_space.zOrigin.to_f - mech_centroid[2].to_f).abs)
            }
          end
        end

        # Find the shortest distance to the 3 largest walls and pick the
        # shortest one.
        largest_walls = pipe_dists.max_by(3) { |wall| wall[:wall].grossArea.to_f }
        pipe_dist = largest_walls.min_by { |wall| wall[:pipe_dist].to_f }
        pipe_dist_ft = (OpenStudio.convert(pipe_dist[:pipe_dist], 'm', 'ft').get)
        pipe_dia_mm = d = Math.sqrt(1.273*loop_flow/2.0)*1000
        pipe_dia_inch = (OpenStudio.convert(pipe_dia_mm/1000, 'm', 'ft').get)*12.0
        pipe_dia_inch = 8.0 if pipe_dia_inch >= 8.0

        # Include localization factors in interior piping and fixtures.
        # Cost the interior pipe.
        pipingCost += getLocalizedHVACCost('GSHP indoor piping cost', 'SteelPipe', pipe_dia_inch, false,
                                           regional_material, regional_installation, quantity: pipe_dist_ft * 2.0)

        # Cost the pipe insulation.
        pipe_dia_inch = 4.0 if pipe_dia_inch > 4.0
        pipingCost += getLocalizedHVACCost('GSHP indoor pipe insulation', 'PipeInsulation', pipe_dia_inch, false,
                                           regional_material, regional_installation, quantity: pipe_dist_ft * 2.0)

        # Cost 1 valve.
        pipingCost += getLocalizedHVACCost('GSHP indoor pipe valve', 'ValvesBig', 4.0, true, regional_material, regional_installation)

        # Cost 2 pipe tees.
        pipingCost += getLocalizedHVACCost('GSHP indoor pipe tees', 'SteelPipeTee', 4.0, true, regional_material, regional_installation,
                                           quantity: 2.0)

        # Cost 8 pipe tees.
        pipingCost += getLocalizedHVACCost('GSHP indoor pipe elbows', 'SteelPipeElbow', 4.0, true, regional_material, regional_installation,
                                           quantity: 8.0)
      end
      totalCost = cltowerCost + utilCost + pumpCost + pipingCost

      @costing_report['heating_and_cooling']['plant_equipment']  << {
          'type'                                   => cltowertype,
          'nom_flr2flr_hght_ft'                    => @attributes.geometry_data["nominal_flr2flr_height"].round(1),
          'ht_roof_ft'                             => @attributes.geometry_data["ht_roof"].round(1),
          'longest_distance_to_ext_ft'             => @attributes.geometry_data["horizontal_dist"].round(1),
          'wiring_and_gas_connections_distance_ft' => @attributes.geometry_data["util_dist"].round(1),
          'equipment_cost'                         => cltowerCost.round(0),
          'wiring_and_gas_connections_cost'        => utilCost.round(0),
          'pump_cost'                              => pumpCost.round(0),
          'piping_cost'                            => pipingCost.round(0),
          'total_cost'                             => totalCost.round(0)
      }

      puts "\nHVAC Cooling Tower costing data successfully generated. Total cooling tower costs: $#{totalCost.round(0)}"

      return totalCost
    end


    # This method determines how many pieces of equipment are required to
    # satisfy the required size if 1 piece is not enough.
    #
    # @param type     [String] The name to search for in the "Material" column.
    # @param quantity [Float]  The quantity to search for in the chosen column.
    # @param column   [String] The column to search for the chosen quantity
    #   (e.g. "Size", or "Fuel" for SHW tank volumes).
    # @param min_size [Float]  Optional. Only consider equipment whose "Size"
    #   is at least this value.
    # @return [Integer]
    def get_hvac_multiplier(type, quantity, column, min_size = nil)
      materials_hvac = @costing_database.materials_hvac_by_material(type).select {|data|
        min_size.nil? || data["Size"] >= min_size.to_f
      }
      if materials_hvac.empty?
        raise("Error: No HVAC information available for equipment type #{type}")
      end
      max_size = materials_hvac.max_by {|material| material[column].to_f}
      if max_size[column].to_f <= 0
        raise("Error: No results for equipment type \"#{type}\"")
      end
      return (quantity.to_f / max_size[column].to_f).ceil
    end

    # This method provides the material and labour cost for a required piece
    # of equimpment.
    #
    # @param name [String] The name of a piece of equipment. Is only used for
    #   error reporting and is not linked to anything else.
    #
    # @param materialLookup [String] The material type used to search the
    #   'Material' column of the materials_hvac sheet of the costing data.
    #
    # @param materialSize [Float] The size of the equipment in whichever units
    #   are required when searching the 'Size' column of the costing data.
    #
    # @param exactMatch [true/false] A flag to indicate if the hvac equipment
    #   must match the size provided exactly or if the size is a minimum
    #   equipment size.
    #
    # Does not record a costed item, use getLocalizedHVACCost for costs that
    # are included in the costing totals.
    #
    # @return [Float] The material cost and labor cost for the equipment
    #   including any multipliers.
    def getHVACCost(name, materialLookup, materialSize, exactMatch=true)
      matCost, labCost = getCachedHVACCostInfo(name, materialLookup, materialSize, exactMatch)[:costs]
      return matCost, labCost
    end

    # Returns the costing database information (see getHVACDBInfo) and the
    # material and labour costs (see getHVACCost) of a piece of equipment.
    # Results only depend on the lookup arguments (not name) so they are
    # cached; many fixed-size items are costed once per zone.
    # @return [Hash] { info: getHVACDBInfo hash, costs: [material, labour] }
    def getCachedHVACCostInfo(name, materialLookup, materialSize, exactMatch)
      @hvac_cost_cache ||= {}
      cache_key = [materialLookup.to_s.upcase, materialSize, exactMatch]
      @hvac_cost_cache[cache_key] ||= begin
        eqCostInfo = getHVACDBInfo(name: name, materialLookup: materialLookup, materialSize: materialSize, exactMatch: exactMatch)
        costs = get_material_cost_by_id(eqCostInfo[:name], eqCostInfo[:hvac_material], eqCostInfo[:multiplier])
        { info: eqCostInfo, costs: costs.freeze }
      end
    end

    # Returns the localized cost of a quantity of a piece of equipment (see
    # getHVACCost) and records it as a costed item.
    # @param name [String] Equipment name, used for error reporting.
    # @param materialLookup [String] 'Material' column of materials_hvac.
    # @param materialSize [Float] Size of the equipment.
    # @param exactMatch [true/false] If the size must match exactly.
    # @param reg_mat [Float] Regional material cost factor (percent).
    # @param reg_lab [Float] Regional labour cost factor (percent).
    # @param quantity [Numeric] Number of pieces of equipment.
    # @param tags [Array<String>]
    # @param material_scale [Float] Additional multiplier applied to the
    #   material cost.
    # @return [Float] The localized total cost.
    def getLocalizedHVACCost(name, materialLookup, materialSize, exactMatch, reg_mat, reg_lab,
                             quantity: 1.0, tags: [], material_scale: 1.0)
      cost_info = getCachedHVACCostInfo(name, materialLookup, materialSize, exactMatch)
      matCost, labCost = cost_info[:costs]
      add_costed_material(cost_info[:info][:hvac_material], quantity.to_f * cost_info[:info][:multiplier],
                          tags: tags, material_scale: material_scale)
      return localize_cost(matCost * material_scale, labCost, reg_mat, reg_lab) * quantity.to_f
    end

    # Records a quantity of a piece of equipment (see getHVACCost) as a costed
    # item without returning its cost. Used where the cost is calculated
    # separately (e.g. with getHVACCost).
    # @param name [String] Equipment name, used for error reporting.
    # @param materialLookup [String] 'Material' column of materials_hvac.
    # @param materialSize [Float] Size of the equipment.
    # @param exactMatch [true/false] If the size must match exactly.
    # @param quantity [Numeric] Number of pieces of equipment.
    # @param tags [Array<String>]
    # @return [void]
    def addCostedHVACItem(name, materialLookup, materialSize, exactMatch, quantity, tags: [])
      info = getCachedHVACCostInfo(name, materialLookup, materialSize, exactMatch)[:info]
      add_costed_material(info[:hvac_material], quantity.to_f * info[:multiplier], tags: tags)
    end

    # This method was originally part of getHVACCOST but was split out because
    # in some cases the information from the materials_hvac sheet of the costing
    # data was required but not the cost.
    # @param name [String] The name of a piece of equipment. Is only used for
    #   error reporting and is not linked to anything else.
    #
    # @param materialLookup [String] The material type used to search the
    #   'Material' column of the materials_hvac sheet of the costing data.
    #
    # @param materialSize [Float] The size of the equipment in whichever units
    #   are required when searching the 'Size' column of the costing data.
    #
    # @param exactMatch [True/False] A flag to indicate if the hvac equipment
    #   must match the size provided exactly or if the size is a minimum
    #   equipment size.
    #
    # @return [Hash] of the following composition:
    # {
    #   name          [String] Same as above.
    #   hvac_material [Hash]   The costing spreadsheet information for the hvac
    #     equipment being searched for.
    #
    #   multiplier    [Float]  Default is 1.  Will be higher if exactMatch
    #     is false, and no materialLookup could be found with a large enough
    #     materialSize in the costing spreadsheet. In this case, it is assumed
    #     that several pieced of equipment defined by hvact_material are used to
    #     satisfy the required materialSize. The multiplier defines the number
    #     of hvac_material required to meet the materialSize
    # }
    def getHVACDBInfo(name:, materialLookup:, materialSize:, exactMatch: true)
      multiplier = 1.0
      materials_hvac = @costing_database.materials_hvac_by_material(materialLookup)
      if materialSize == 'nil' || materialSize == '' || materialSize.nil?

        # When materialSize is blank because there is only one row in the data
        # sheet, the value is nil.
        hvac_material = materials_hvac.first
      elsif exactMatch
        hvac_material = materials_hvac.find { |data| data['Size'] == materialSize }
      else
        # Find the next largest size.
        hvac_material = materials_hvac.select { |data| data['Size'] >= materialSize }.min_by { |data| data['Size'] }
      end
      if hvac_material.nil?
        if exactMatch
          puts "HVAC material error! Could not find #{name} in materials_hvac!"
          raise
        end

        # The required size is greater than the largest size in the costing
        # data. Lookup cost for the required size divided by the multiple of
        # required size/max size.
        multiplier = get_hvac_multiplier(materialLookup, materialSize, 'Size')
        hvac_material = materials_hvac.select { |data|
          data['Size'] >= materialSize.to_f / multiplier.to_f
        }.min_by { |data| data['Size'] }
        if hvac_material.nil?
          puts "HVAC material error! Could not find next largest size for #{name} in materials_hvac!"
          raise
        end
      end

      # Create the return hash.
      costDBInfo = {
        name: name,
        hvac_material: hvac_material,
        multiplier: multiplier
      }
      return costDBInfo
    end

    # Returns the localized cost of a costing database material.
    # @param name [String] Name used for error reporting.
    # @param material_hash [Hash] Row from the costing database.
    # @param reg_mat [Float] Regional material cost factor (percent).
    # @param reg_lab [Float] Regional labour cost factor (percent).
    # @param quantity [Numeric] Number of units costed.
    # @param tags [Array<String>]
    # @return [Float]
    def get_localized_material_cost(name, material_hash, reg_mat, reg_lab, quantity: 1.0, tags: [])
      return cost_material(material_hash, reg_mat, reg_lab, quantity: quantity, tags: tags)
    end

    # Returns the localized cost of the 6 inch flue of fuel fired plant
    # equipment (flue running to the roof, an elbow and a top) and records it.
    # @param reg_mat [Float] Regional material cost factor (percent).
    # @param reg_lab [Float] Regional labour cost factor (percent).
    # @return [Float]
    def get_flue_cost(reg_mat, reg_lab)
      flueVentCost  = get_localized_material_cost('flue', get_cost_info(mat: 'Venting', size: 6), reg_mat, reg_lab, quantity: @attributes.geometry_data["ht_roof"]) # 384
      flueElbowCost = get_localized_material_cost('flue elbow', get_cost_info(mat: 'VentingElbow', size: 6), reg_mat, reg_lab) # 386
      flueTopCost   = get_localized_material_cost('flue top', get_cost_info(mat: 'VentingTop', size: 6), reg_mat, reg_lab) # 392
      return flueVentCost + flueElbowCost + flueTopCost
    end

    # Returns the localized cost of a gas/oil fuel line and its fitting
    # connections used by fuel fired plant equipment and records it.
    # @param length [Float] Length of fuel line (ft).
    # @param num_fittings [Numeric] Number of fitting connections.
    # @param reg_mat [Float] Regional material cost factor (percent).
    # @param reg_lab [Float] Regional labour cost factor (percent).
    # @return [Float]
    def get_fuel_line_cost(length, num_fittings, reg_mat, reg_lab)
      fuelLineCost    = get_localized_material_cost('fuel line', get_cost_info(mat: 'GasLine', unit: 'L.F.'), reg_mat, reg_lab, quantity: length) # 1
      fuelFittingCost = get_localized_material_cost('fuel line fitting connection', get_cost_info(mat: 'GasLine', unit: 'each'), reg_mat, reg_lab, quantity: num_fittings) # 2
      return fuelLineCost + fuelFittingCost
    end

    # Returns the localized cost of the electrical utility components
    # (600V #14 wire, costed per 100 ft, in 1 inch metal conduit) running to a
    # piece of equipment and records it.
    # @param length [Float] Length of the electrical utility line (ft).
    # @param reg_mat_elec [Float] Regional electrical material cost factor (percent).
    # @param reg_lab_elec [Float] Regional electrical labour cost factor (percent).
    # @return [Float]
    def get_elec_utility_cost(length, reg_mat_elec, reg_lab_elec)
      elecWireCost     = get_localized_material_cost('electrical wire - 600V #14', get_cost_info(mat: 'Wiring', size: 14), reg_mat_elec, reg_lab_elec, quantity: length / 100) # 848
      metalConduitCost = get_localized_material_cost('1 inch metal conduit', get_cost_info(mat: 'Conduit', unit: 'L.F.'), reg_mat_elec, reg_lab_elec, quantity: length) # 851
      return metalConduitCost + elecWireCost
    end

    # Returns the cost of a 6 inch flue header connecting multiple units,
    # assuming a 20 ft header and an elbow fitting for each unit, and records
    # it.
    # @param num_units [Integer] Number of units connected to the header.
    # @param reg_mat [Float] Regional material cost factor (percent).
    # @param reg_lab [Float] Regional labour cost factor (percent).
    # @return [Float]
    def get_flue_header_cost(num_units, reg_mat, reg_lab)
      headerVentCost  = get_localized_material_cost('flue header', get_cost_info(mat: 'Venting', size: 6), reg_mat, reg_lab, quantity: 20 * num_units) # 384
      headerElbowCost = get_localized_material_cost('flue header elbow', get_cost_info(mat: 'VentingElbow', size: 6), reg_mat, reg_lab, quantity: num_units) # 386
      return headerVentCost + headerElbowCost
    end

    # Returns the cost of 1 inch piping from plant equipment to its pumps,
    # assuming 10 ft of insulated pipe, 2 elbows and a gate valve per pump,
    # and records it.
    # @param num_pumps [Numeric] Number of pumps (including any multipliers).
    # @param reg_mat [Float] Regional material cost factor (percent).
    # @param reg_lab [Float] Regional labour cost factor (percent).
    # @return [Float]
    def get_piping_to_pump_cost(num_pumps, reg_mat, reg_lab)
      cost = getLocalizedHVACCost('1 inch steel pipe', 'SteelPipe', 1, true, reg_mat, reg_lab, quantity: 10.0 * num_pumps)
      cost += getLocalizedHVACCost('1 inch pipe insulation', 'PipeInsulation', 1, true, reg_mat, reg_lab, quantity: 10.0 * num_pumps)
      cost += getLocalizedHVACCost('1 inch steel pipe elbow', 'SteelPipeElbow', 1, true, reg_mat, reg_lab, quantity: 2.0 * num_pumps)
      cost += getLocalizedHVACCost('1 inch gate valves', 'ValvesGate', 1, true, reg_mat, reg_lab, quantity: 1.0 * num_pumps)
      return cost
    end

    # Returns the localized costs of the 1.25 inch gate valves, copper tees and copper elbows used to connect
    # zonal terminal units (convectors, fan coils, unit heaters) to their hydronic piping, and records them.
    # @param valves_per_unit [Integer] number of gate valves per unit
    # @param fittings_per_unit [Integer] number of tees (and of elbows) per unit
    # @param num_units [Numeric] number of units (including any zone multiplier)
    # @param reg_mat [Float] regional material cost factor
    # @param reg_lab [Float] regional installation cost factor
    # @return [Array<Float>] valves cost, tees cost and elbows cost
    def get_unit_fittings_costs(valves_per_unit, fittings_per_unit, num_units, reg_mat, reg_lab)
      valves = getLocalizedHVACCost('1.25 inch gate valve', 'ValvesGate', 1.25, true, reg_mat, reg_lab, quantity: valves_per_unit * num_units)
      tees = getLocalizedHVACCost('1.25 inch copper tees', 'CopperPipeTee', 1.25, true, reg_mat, reg_lab, quantity: fittings_per_unit * num_units)
      elbows = getLocalizedHVACCost('1.25 inch copper elbows', 'CopperPipeElbow', 1.25, true, reg_mat, reg_lab, quantity: fittings_per_unit * num_units)
      return valves, tees, elbows
    end

    # Returns the costing information of a constant or variable speed pump.
    # @param pump [OpenStudio::Model::PumpConstantSpeed, OpenStudio::Model::PumpVariableSpeed]
    # @return [Hash] name, size (rated power in W) and water_flow_m3_per_s.
    def get_pump_info(pump)
      size = get_sized_value(pump, 'RatedPowerConsumption')
      water_flow_m3_per_s = get_sized_value(pump, 'RatedFlowRate')
      return {
        name: pump.name.get,
        size: size, # Watts
        water_flow_m3_per_s: water_flow_m3_per_s
      }
    end

    # --------------------------------------------------------------------------
    # This function gets all costs associated zonal heating and cooling systems
    # (i.e., zonal units, pumps, flues & utility costs)
    # --------------------------------------------------------------------------
    def zonalsys_costing(model, prototype_creator)

      totalCost = 0.0

      # Get regional mechanical and electrical cost factors for this province and city.
      regional_material, regional_installation, reg_mat_elec, reg_lab_elec = get_hvac_regional_factors

      template_type = prototype_creator.template

      zone_loop_info = {}
      zone_loop_info[:zonesys] = []
      numZones = 0; floorNumber = 0
      vrfSystemFloors = {
        maxCeil: -Float::INFINITY,
        lowCeil: Float::INFINITY,
        vrfFloors: []
      }

      model.getThermalZonesSorted.each do |zone|
        numZones += 1
        zone.equipment.each do |equipment|
          obj_type = equipment.iddObjectType.valueName.to_s
          if equipment.to_ZoneHVACComponent.is_initialized
            # This is a zonal HVAC component
            zone_info = {}
            zone_loop_info[:zonesys] << zone_info

            # Get floor number from zone name string using regexp (Flr-N, where N is the storey number)
            zone_info[:zonename] = zone.name.get
            zone_info[:zonename].scan(/.*Flr-(\d+).*/) {|num| zone_info[:flrnum] = num[0].to_i}

            unless zone.isConditioned.empty?
              zone_info[:is_conditioned] = zone.isConditioned.get
            else
              zone_info[:is_conditioned] = 'N/A'
              puts "Warning: zone.isConditioned is empty for #{zone.name.get}!"
            end

            zone_info[:multiplier] = zone.multiplier

            # Get the zone ceiling height value from the sql file...
            query = "SELECT CeilingHeight FROM Zones WHERE ZoneName='#{zone_info[:zonename].upcase}'"
            ceilHeight = model.sqlFile().get().execAndReturnFirstDouble(query)
            zone_info[:ceilingheight] = OpenStudio.convert(ceilHeight.to_f,"m","ft").get  # feet

            zone_info[:heatcost] = 0.0
            zone_info[:coolcost] = 0.0
            zone_info[:heatcoolcost] = 0.0
            zone_info[:pipingcost] = 0.0
            zone_info[:wiringcost] = 0.0
            zone_info[:multiplier] = zone.multiplier
            zone_info[:sysname] = equipment.name.get

            # Get the heat capacity values from the sql file - ZoneSizes table...
            query = "SELECT UserDesLoad FROM ZoneSizes WHERE ZoneName='#{zone_info[:zonename].upcase}' AND LoadType='Heating'"
            heatCapVal = model.sqlFile().get().execAndReturnFirstDouble(query)
            zone_info[:heatcapacity] = heatCapVal.to_f / 1000.0 # Watts -> kW

            component = equipment.to_ZoneHVACComponent.get
            if component.to_ZoneHVACPackagedTerminalAirConditioner.is_initialized
              heating_coil_name = component.to_ZoneHVACPackagedTerminalAirConditioner.get.heatingCoil.name.to_s
              query = "SELECT Value FROM TabularDataWithStrings WHERE ReportName='CoilSizingDetails' AND RowName='#{heating_coil_name.upcase}' AND ColumnName='Coil Final Gross Total Capacity'"
              zone_info[:heatcapacity] = model.sqlFile.get.execAndReturnFirstDouble(query).to_f/1000.0
              cooling_coil_name = component.to_ZoneHVACPackagedTerminalAirConditioner.get.coolingCoil.name.to_s
              query = "SELECT Value FROM TabularDataWithStrings WHERE ReportName='CoilSizingDetails' AND RowName='#{cooling_coil_name.upcase}' AND ColumnName='Coil Final Gross Total Capacity'"
              zone_info[:coolcapacity] = model.sqlFile.get.execAndReturnFirstDouble(query).to_f/1000.0
            elsif component.to_ZoneHVACFourPipeFanCoil.is_initialized # 2PFC & 4PFC
              heating_coil_name = component.to_ZoneHVACFourPipeFanCoil.get.heatingCoil.name.to_s
              query = "SELECT Value FROM TabularDataWithStrings WHERE ReportName='CoilSizingDetails' AND RowName='#{heating_coil_name.upcase}' AND ColumnName='Coil Final Gross Total Capacity'"
              zone_info[:heatcapacity] = model.sqlFile.get.execAndReturnFirstDouble(query).to_f/1000.0
              cooling_coil_name = component.to_ZoneHVACFourPipeFanCoil.get.coolingCoil.name.to_s
              query = "SELECT Value FROM TabularDataWithStrings WHERE ReportName='CoilSizingDetails' AND RowName='#{cooling_coil_name.upcase}' AND ColumnName='Coil Final Gross Total Capacity'"
              zone_info[:coolcapacity] = model.sqlFile.get.execAndReturnFirstDouble(query).to_f/1000.0
            elsif component.to_ZoneHVACPackagedTerminalHeatPump.is_initialized
              heating_coil_name = component.to_ZoneHVACPackagedTerminalHeatPump.get.heatingCoil.name.to_s
              query = "SELECT Value FROM TabularDataWithStrings WHERE ReportName='CoilSizingDetails' AND RowName='#{heating_coil_name.upcase}' AND ColumnName='Coil Final Gross Total Capacity'"
              zone_info[:heatcapacity] = model.sqlFile.get.execAndReturnFirstDouble(query).to_f/1000.0
              cooling_coil_name = component.to_ZoneHVACPackagedTerminalHeatPump.get.coolingCoil.name.to_s
              query = "SELECT Value FROM TabularDataWithStrings WHERE ReportName='CoilSizingDetails' AND RowName='#{cooling_coil_name.upcase}' AND ColumnName='Coil Final Gross Total Capacity'"
              zone_info[:coolcapacity] = model.sqlFile.get.execAndReturnFirstDouble(query).to_f/1000.0
            elsif component.to_ZoneHVACTerminalUnitVariableRefrigerantFlow.is_initialized
              # Use separate method to get zonal VRF system info
              zonalSys = component.to_ZoneHVACTerminalUnitVariableRefrigerantFlow.get
              vrfSystemFloors = getZonalVRFInfo(zone: zone, prototype_creator: prototype_creator, zonalSys: zonalSys, vrfSystemFloors: vrfSystemFloors, regMat: regional_material, regLab: regional_installation, numZones: numZones)
              # When done, go to the next piece of equipment.  Will do VRF costing once all thermal zones are
              # investigated.
              next
            else
              cooling_coil_name = 'nil'
            end

            unless (obj_type.to_s == 'OS_ZoneHVAC_FourPipeFanCoil') || (obj_type.to_s == 'OS_ZoneHVAC_PackagedTerminalHeatPump') || (obj_type.to_s == 'OS_ZoneHVAC_PackagedTerminalAirConditioner')
              # Get the cooling total capacity (sen+lat) value from the sql file - ComponentSizes table
              query = "SELECT Value FROM ComponentSizes WHERE CompName='#{cooling_coil_name.upcase}' AND Units='W'"
              coolCapVal = model.sqlFile().get().execAndReturnFirstDouble(query)
              zone_info[:coolcapacity] = coolCapVal.to_f / 1000.0 # Watts -> kW
            end

            if (zone_info[:sysname] =~ /Baseboard Convective Water/i) or (zone_info[:sysname] =~ /BaseboardConvectiveWater/i)
              zone_info[:systype] = 'HW'
              # HW convector length based on 0.425 kW/foot
              if zone_info[:heatcapacity] > 0
                heatCapacity = zone_info[:heatcapacity] / zone.multiplier
                convLength = (heatCapacity / 0.425).round(0)
                # HW convector 1" copper core pipe cost
                convPipeCost = getLocalizedHVACCost(zone_info[:sysname], 'ConvectCopper', 1.25, true, regional_material, regional_installation,
                                                    quantity: convLength * zone.multiplier)
                # For each convector there will be a shut-off valve, 2 Tee connections and 2 elbows to
                # isolate the convector from the hot water loop distribution for servicing and balancing.
                # Hot water convectors are manufactured in maximum 8 ft lengths, therefore the number of
                # convectors per thermal zone is (rounded up to nearest integer):
                ratio = convLength.to_f / 8.0
                numConvectors = (ratio - ratio.floor) > 0.10 ? ratio.ceil : ratio.floor
                # Cost of valves, tees and elbows:
                convValvesCost, convTeesCost, convElbowsCost = get_unit_fittings_costs(1, 2, numConvectors * zone.multiplier, regional_material, regional_installation)
                # Total convector cost for this zone (excluding distribution piping):
                convCost = convPipeCost + convValvesCost + convTeesCost + convElbowsCost
                zone_info[:heatcost] = convCost
                zone_info[:num_units] = numConvectors

                # Single pipe supply and return
                perimPipingCost = getPerimDistPipingCost(zone, regional_material, regional_installation)

                zone_info[:pipingcost] = perimPipingCost

                totalCost += convCost + perimPipingCost
              end

            elsif (zone_info[:sysname]=~ /Baseboard Convective Electric/i) or (zone_info[:sysname]=~ /BaseboardConvectiveElectric/i)
              zone_info[:systype] = 'BB'
              # BB number based on 0.935 kW/unit
              if zone_info[:heatcapacity] > 0
                heatCapacity = zone_info[:heatcapacity] / zone.multiplier
                ratio = heatCapacity / 0.935
                numConvectors = (ratio - ratio.floor) > 0.10 ? ratio.ceil : ratio.floor
                # BB electric convector unit cost (Just one in sheet)
                elecBBCost = getLocalizedHVACCost(zone_info[:sysname], 'ElectricBaseboard', 'nil', true, regional_material, regional_installation,
                                                  quantity: numConvectors * zone.multiplier)
                # For each baseboard there will be an electrical junction box
                elecBoxCost = getLocalizedHVACCost('Electrical Outlet Box', 'Box', 1, true, reg_mat_elec, reg_lab_elec,
                                                   quantity: numConvectors * zone.multiplier)
                # Total electric basbeboard cost for this zone:
                elecConvCost = elecBBCost + elecBoxCost
                zone_info[:heatcost] = elecConvCost
                zone_info[:num_units] = numConvectors

                perimWiringCost = getPerimDistWiringCost(zone, reg_mat_elec, reg_lab_elec)

                zone_info[:wiringcost] = perimWiringCost

                totalCost += elecConvCost + perimWiringCost
              end

            elsif (zone_info[:sysname] =~ /PTAC/i) || (obj_type.to_s == 'OS_ZoneHVAC_PackagedTerminalAirConditioner')
              zone_info[:systype] = 'PTAC'
              # Heating cost of PTAC is handled by Baseboard Convective Electric Heater entry in Equipment list!
              # Cooling cost of PTAC ...
              if zone_info[:coolcapacity] > 0
                # DX cooling unit
                coolCapacity = zone_info[:coolcapacity] / zone.multiplier
                numUnits = get_hvac_multiplier('PTAC', coolCapacity, 'Size')
                # PTAC unit cost (Note that same numUnits multiple applied within getHVACCost())
                thePTACUnitCost = getLocalizedHVACCost(zone_info[:sysname], 'PTAC', coolCapacity, false, regional_material, regional_installation,
                                                       quantity: zone.multiplier)
                # For each PTAC unit there will be an electrical junction box (wiring costed with distribution - not here)
                elecBoxCost = getLocalizedHVACCost('Electrical Outlet Box', 'Box', 1, true, reg_mat_elec, reg_lab_elec,
                                                   quantity: numUnits * zone.multiplier)
                # Total PTAC cost for this zone (excluding distribution piping):
                thePTACCost = thePTACUnitCost + elecBoxCost
                zone_info[:coolcost] = thePTACCost
                zone_info[:num_units] = numUnits

                perimWiringCost = getPerimDistWiringCost(zone, reg_mat_elec, reg_lab_elec)

                zone_info[:wiringcost] = perimWiringCost

                totalCost += thePTACCost + perimWiringCost
              end

            elsif (zone_info[:sysname] =~ /PTHP/i) || (obj_type.to_s =~ /OS_ZoneHVAC_PackagedTerminalHeatPump/)
              zone_info[:systype] = 'HP'
              # Cost of PTAC based on heating capacity...
              if zone_info[:heatcapacity] > 0
                # DX heat pump unit
                capacityHPUnit = zone_info[:coolcapacity] > zone_info[:heatcapacity] ?
                                  zone_info[:coolcapacity] / zone.multiplier : zone_info[:heatcapacity] / zone.multiplier
                numUnits = get_hvac_multiplier('ashp', capacityHPUnit, 'Size')
                # HP unit cost (Note that same numUnits multiple applied within getHVACCost())
                theHPUnitsCost = getLocalizedHVACCost(zone_info[:sysname], 'ashp', capacityHPUnit, false, regional_material, regional_installation,
                                                      quantity: zone.multiplier)
                # For each HP unit there will be an electrical junction box (wiring costed with distribution - not here)
                elecBoxCost = getLocalizedHVACCost('Electrical Outlet Box', 'Box', 1, true, reg_mat_elec, reg_lab_elec,
                                                   quantity: numUnits * zone.multiplier)
                # Total HP cost for this zone (excluding distribution piping):
                theHPCost = theHPUnitsCost + elecBoxCost
                # Only the HP unit cost (without the zone multiplier) is reported.
                zone_info[:heatcoolcost] = theHPUnitsCost / zone.multiplier
                zone_info[:num_units] = numUnits

                perimWiringCost = getPerimDistWiringCost(zone, reg_mat_elec, reg_lab_elec)

                zone_info[:wiringcost] = perimWiringCost

                totalCost += theHPCost + perimWiringCost
              end

            elsif zone_info[:sysname] =~ /2-pipe Fan Coil/i
              zone_info[:systype] = '2FC'
              if zone_info[:heatcapacity] > 0 || zone_info[:coolcapacity] > 0
                # Hot water heating and chilled water cooling type fan coil unit
                capacityFCUnit = zone_info[:coolcapacity] > zone_info[:heatcapacity] ?
                                zone_info[:coolcapacity] / zone.multiplier : zone_info[:heatcapacity] / zone.multiplier
                numFCUnits = get_hvac_multiplier('FanCoilHtgClgVent', capacityFCUnit, 'Size')
                # 2PFC unit cost (Note that same numFCUnits multiple applied within getHVACCost())
                fcUnitCost = getLocalizedHVACCost(zone_info[:sysname], 'FanCoilHtgClgVent', capacityFCUnit, false, regional_material, regional_installation,
                                                  quantity: zone.multiplier)
                # For each 2PFC unit there will be a shut-off valve, 2 Tee connections and 2 elbows to
                # isolate the convector from the hot water loop distribution for servicing and balancing.
                # Assumed unit piping is 1.25 inches in diameter.
                # Cost of valves, tees and elbows:
                fcValvesCost, fcTeesCost, fcElbowsCost = get_unit_fittings_costs(1, 2, numFCUnits * zone.multiplier, regional_material, regional_installation)
                # For each 2PFC unit there will be an electrical junction box (wiring costed with distribution - not here)
                elecBoxCost = getLocalizedHVACCost('Electrical Outlet Box', 'Box', 1, true, reg_mat_elec, reg_lab_elec,
                                                   quantity: numFCUnits * zone.multiplier)
                # Total 2PFC cost for this zone (excluding distribution piping):
                fcCost = fcUnitCost + fcValvesCost + fcTeesCost + fcElbowsCost + elecBoxCost
                zone_info[:heatcoolcost] = fcCost
                zone_info[:num_units] = numFCUnits

                # Cost for one set supply/return piping
                perimPipingCost = getPerimDistPipingCost(zone, regional_material, regional_installation)

                zone_info[:pipingcost] = perimPipingCost

                perimWiringCost = getPerimDistWiringCost(zone, reg_mat_elec, reg_lab_elec)

                zone_info[:wiringcost] = perimWiringCost

                totalCost += fcCost + perimPipingCost + perimWiringCost
              end

            elsif (zone_info[:sysname] =~ /4-pipe Fan Coil/i) || (obj_type =~ /OS_ZoneHVAC_FourPipeFanCoil/)
              zone_info[:systype] = '4FC'
              if (zone_info[:heatcapacity] > 0) || (zone_info[:coolcapacity] > 0)
                # Hot water heating and chilled water cooling type fan coil unit
                capacityFCUnit = zone_info[:coolcapacity] > zone_info[:heatcapacity] ?
                                    zone_info[:coolcapacity] / zone.multiplier : zone_info[:heatcapacity] / zone.multiplier
                numFCUnits = get_hvac_multiplier('FanCoilHtgClgVent', capacityFCUnit, 'Size')
                # 4PFC unit cost (Note that same numFCUnits multiple applied within getHVACCost())
                fcUnitCost = getLocalizedHVACCost(zone_info[:sysname], 'FanCoilHtgClgVent', capacityFCUnit, false, regional_material, regional_installation,
                                                  quantity: zone.multiplier)
                # For each 4PFC unit there will be 2 shut-off valves, 4 Tee connections and 4 elbows to
                # isolate the convector from the hot water loop distribution for servicing and balancing.
                # Assumed unit piping is 1.25 inches in diameter.
                # Cost of valves, tees and elbows:
                fcValvesCost, fcTeesCost, fcElbowsCost = get_unit_fittings_costs(2, 4, numFCUnits * zone.multiplier, regional_material, regional_installation)
                # For each 4PFC unit there will be an electrical junction box (wiring costed with distribution - not here)
                elecBoxCost = getLocalizedHVACCost('Electrical Outlet Box', 'Box', 1, true, reg_mat_elec, reg_lab_elec,
                                                   quantity: numFCUnits * zone.multiplier)
                # Total 4PFC cost for this zone (excluding distribution piping):
                fcCost = fcUnitCost + fcValvesCost + fcTeesCost + fcElbowsCost + elecBoxCost
                zone_info[:heatcoolcost] = fcCost
                zone_info[:num_units] = numFCUnits

                # Cost for two sets supply/return piping
                perimPipingCost = getPerimDistPipingCost(zone, regional_material, regional_installation, 2)

                zone_info[:pipingcost] = perimPipingCost

                perimWiringCost = getPerimDistWiringCost(zone, reg_mat_elec, reg_lab_elec)

                zone_info[:wiringcost] = perimWiringCost

                totalCost += fcCost + perimPipingCost + perimWiringCost
              end

            elsif zone_info[:sysname] =~ /Unit Heater/i || zone_info[:sysname] =~ /Unitary/i
              zone_info[:systype] = 'FUR'
              # Two types of unit heaters: electric and gas
              unitHeater = component.to_ZoneHVACUnitHeater.get
              heatCoil = unitHeater.heatingCoil
              if heatCoil.to_CoilHeatingGas.is_initialized   # TODO: Need to test this!
                # The gas unit heaters are cabinet type with a burner and blower rather than the radiant type
                gasCoil = heatCoil.to_CoilHeatingGas.get
                if heatCoil.isNominalCapacityAutosized.to_bool
                  zone_info[:heatcapacity] = gasCoil.autosizedNominalCapacity.to_f/1000.0
                else
                  zone_info[:heatcapacity] = gasCoil.nominalCapacity.to_f/1000.0
                end
                if zone_info[:heatcapacity] > 0
                  heatCapacity = zone_info[:heatcapacity] / zone.multiplier
                  numUnits = get_hvac_multiplier('gasheater', heatCapacity, 'Size')
                  # Unit cost (Note that same unit multiple applied within getHVACCost())
                  unitCost = getLocalizedHVACCost(zone_info[:sysname], 'gasheater', heatCapacity, false, regional_material, regional_installation,
                                                  quantity: zone.multiplier)
                  # For each unit heater there will be an electrical junction box (wiring costed with distribution - not here)
                  elecBoxCost = getLocalizedHVACCost('Electrical Outlet Box', 'Box', 1, true, reg_mat_elec, reg_lab_elec,
                                                   quantity: numUnits * zone.multiplier)
                  # It is assumed that the gas unit heater(s) are located in the centre of this zone. An 8 in exhaust duct
                  # must be costed from the unit heater to the exterior via the roof. The centroid of this zone:
                  if zone_info[:flrnum] > 1
                    zoneCentroidToRoof_Ft = 10 + @attributes.geometry_data["nominal_flr2flr_height"] *
                                            zone_info[:flrnum]
                  else
                    zoneCentroidToRoof_Ft = 10
                  end
                  exhaustductCost = getLocalizedHVACCost('Unit heater exhaust duct', 'Ductwork-S', 8, true, regional_material, regional_installation,
                                                         quantity: zoneCentroidToRoof_Ft * zone.multiplier)
                  zone_info[:heatcost] = unitCost + elecBoxCost + exhaustductCost
                  zone_info[:num_units] = numUnits

                  # Cost of gas line header for zone. Header is located in the centre of this zone's floor
                  numFlrs = @attributes.geometry_data["num_of_above_ground_stories"] + (@attributes.geometry_data["mech_rm_in_bsmt"] ? 1 : 0)
                  hdrGasLen = numFlrs * @attributes.geometry_data["nominal_flr2flr_height"]
                  # Gas line - first one in spreadsheet
                  hdrGasLineCost = getLocalizedHVACCost('Central header gas line', 'GasLine', '', true, regional_material, regional_installation,
                                                        quantity: hdrGasLen)

                  # Cost of gas line from header (centre of flr) to unit heater (centre of zone)
                  #centreOfFloor = get_story_cent_to_edge( building_story: zone_info[:flrnum], target_cent: target_cent, full_length: false )
                  #centreOfSpace = get_space_floor_centroid(space:)
                  #gasLineLen = ABS(centreOfFloor - centreOfSpace)

                  # Cost of wiring header for zone

                  # Cost of wiring from header to unit heater


                  totalCost += zone_info[:heatcost] + hdrGasLineCost
                end
              elsif heatCoil.to_CoilHeatingElectric.is_initialized # Electric Unit Heater
                elecCoil = heatCoil.to_CoilHeatingElectric.get
                zone_info[:heatcapacity] = get_sized_value(elecCoil, 'NominalCapacity')/1000.0
                if zone_info[:heatcapacity] > 0
                  heatCapacity = zone_info[:heatcapacity] / zone.multiplier
                  numUnits = get_hvac_multiplier('elecheat', heatCapacity, 'Size')
                  # Unit cost (Note that same unit multiple applied within getHVACCost())
                  unitCost = getLocalizedHVACCost(zone_info[:sysname], 'elecheat', heatCapacity, false, regional_material, regional_installation,
                                                  quantity: zone.multiplier)
                  # For each unit heater there will be an electrical junction box (wiring costed with distribution - not here)
                  elecBoxCost = getLocalizedHVACCost('Electrical Outlet Box', 'Box', 1, true, reg_mat_elec, reg_lab_elec,
                                                   quantity: numUnits * zone.multiplier)
                  zone_info[:heatcost] = unitCost + elecBoxCost
                  zone_info[:num_units] = numUnits
                  # Cost of wiring to electric unit heater


                  totalCost += zone_info[:heatcost]
                end
              elsif heatCoil.to_CoilHeatingWater.is_initialized  # Hot water unit heater
                waterCoil = heatCoil.to_CoilHeatingWater.get
                zone_info[:heatcapacity] = get_sized_value(waterCoil, 'RatedCapacity')/1000.0
                if zone_info[:heatcapacity] > 0
                  heatCapacity = zone_info[:heatcapacity] / zone.multiplier
                  # Max capacity for hot water heater is 75300 Watts
                  numUnits = get_hvac_multiplier('hotwateruh', heatCapacity, 'Size')
                  unitHtrCost = getLocalizedHVACCost(zone_info[:sysname], 'hotwateruh', heatCapacity, false, regional_material, regional_installation,
                                                     quantity: zone.multiplier)
                  # For each unit heater there will be a shut-off valve, 2 Tee connections and 2 elbows to
                  # isolate the convector from the hot water loop distribution for servicing and balancing.
                  # Cost of valves, tees and elbows:
                  unitHtrValvesCost, unitHtrTeesCost, unitHtrElbowsCost = get_unit_fittings_costs(1, 2, numUnits * zone.multiplier, regional_material, regional_installation)
                  # For each unit heater there will be an electrical junction box (wiring costed with distribution - not here)
                  elecBoxCost = getLocalizedHVACCost('Electrical Outlet Box', 'Box', 1, true, reg_mat_elec, reg_lab_elec,
                                                   quantity: numUnits * zone.multiplier)
                  # Total convector cost for this zone (excluding distribution piping):
                  unitHeaterCost = unitHtrCost + unitHtrValvesCost + unitHtrTeesCost + unitHtrElbowsCost + elecBoxCost
                  zone_info[:heatcost] = unitHeaterCost
                  zone_info[:num_units] = numUnits
                  # Cost of distribution piping from header to unit heater


                  totalCost += unitHeaterCost
                end
              end
            elsif zone_info[:sysname] =~ /WindowAC/i
              zone_info[:systype] = 'WinAC'
              # Cooling cost of WindowAC ...
              if cooling_coil_name == 'nil'
                # The cooling coil name doesn't exist so must use a different method to determine cooling
                # capacity for window AC units!
                query = "SELECT Value FROM ComponentSizes WHERE CompName='WindowAC' AND Units='W'"
                coolCapVal = model.sqlFile().get().execAndReturnFirstDouble(query)
                zone_info[:coolcapacity] = coolCapVal.to_f / 1000.0 # Watts -> kW
              end
              if zone_info[:coolcapacity] > 0
                # DX cooling unit. WINAC sizes in the costing database are in Watts.
                coolCapacity_W = zone_info[:coolcapacity] * 1000.0 / zone.multiplier
                numUnits = get_hvac_multiplier('WINAC', coolCapacity_W, 'Size')
                # Window AC unit cost (Note that same numUnits multiple applied within getHVACCost())
                unitWinACCost = getLocalizedHVACCost(zone_info[:sysname], 'WINAC', coolCapacity_W, false, regional_material, regional_installation,
                                                     quantity: zone.multiplier)
                # For each WinAC unit there will be an electrical junction box (wiring costed with distribution - not here)
                elecBoxCost = getLocalizedHVACCost('Electrical Outlet Box', 'Box', 1, true, reg_mat_elec, reg_lab_elec,
                                                   quantity: numUnits * zone.multiplier)
                # Total WinAC cost for this zone:
                theWinACCost = unitWinACCost + elecBoxCost
                zone_info[:coolcost] = theWinACCost
                zone_info[:num_units] = numUnits
                totalCost += theWinACCost
              end
            elsif zone_info[:sysname] =~ /Split/i
              zone_info[:systype] = 'MiniSplit'
              # Cooling cost of Mini-split AC ...
              if cooling_coil_name == 'nil'
                # The cooling coil name doesn't exist so must use a different method to determine cooling
                # capacity for mini-split units!
                query = "SELECT Value FROM ComponentSizes WHERE CompName='#{zone_info[:sysname].to_s.upcase}' AND Units='W'"
                coolCapVal = model.sqlFile().get().execAndReturnFirstDouble(query)
                zone_info[:coolcapacity] = coolCapVal.to_f / 1000.0 # Watts -> kW
              end
              if zone_info[:coolcapacity] > 0
                # Mini-split cooling unit. SplitSZWall sizes in the costing database are in Watts.
                coolCapacity_W = zone_info[:coolcapacity] * 1000.0 / zone.multiplier
                numUnits = get_hvac_multiplier('SplitSZWall', coolCapacity_W, 'Size')
                # Mini-split unit cost (Note that same numUnits multiple applied within getHVACCost())
                theMiniSplitUnitCost = getLocalizedHVACCost(zone_info[:sysname], 'SplitSZWall', coolCapacity_W, false, regional_material, regional_installation,
                                                            quantity: zone.multiplier)
                # For each mini-split unit there will be an electrical junction box (wiring costed with distribution - not here)
                elecBoxCost = getLocalizedHVACCost('Electrical Outlet Box', 'Box', 1, true, reg_mat_elec, reg_lab_elec,
                                                   quantity: numUnits * zone.multiplier)
                # Total mini-split cost for this zone (excluding distribution piping):
                theMiniSplitCost = theMiniSplitUnitCost + elecBoxCost
                zone_info[:coolcost] = theMiniSplitCost
                zone_info[:num_units] = numUnits
                totalCost += theMiniSplitCost
              end

            end
            # Add information to zonal costing report.
            @costing_report['heating_and_cooling']['zonal_systems'] << {
              'systype' => zone_info[:systype],
              'zone_number' => numZones,
              'zone_name' => zone_info[:zonename],
              'zone_multiple' => zone_info[:multiplier],
              'heat_capacity(kW)' => zone_info[:heatcapacity].round(1),
              'cool_capacity(kW)' => zone_info[:coolcapacity].round(1),
              'heat_cost' => zone_info[:heatcost].round(0),
              'cool_cost' => zone_info[:coolcost].round(0),
              'heatcool_cost' => zone_info[:heatcoolcost].round(0),
              'piping_cost' => zone_info[:pipingcost].round(0),
              'wiring_cost' => zone_info[:wiringcost].round(0),
              'num_units' => zone_info[:num_units],
              'cummultive_zonal_cost' => totalCost.round(0)
            }
          end # End of check of check of if zonal equipment exists
        end # End of equipment loop
      end # End of zone loop

      # Get cost of zonal vrf systems
      unless vrfSystemFloors[:vrfFloors].empty?
        totalCost += getZonalVRFCosting(vrfSystemFloors: vrfSystemFloors, model: model, prototype_creator: prototype_creator, regMat: regional_material, regLab: regional_installation, cumulCost: totalCost)
      end
      puts "\nZonal systems costing data successfully generated. Total zonal systems costs: $#{totalCost.round(0)}"

      return totalCost
    end

    # Returns the cost of the central hot water header piping (supply and
    # return) and of the central electrical header used by zonal units, and
    # records it. Note that the piping distribution cost of zone piping is
    # done in the zonalsys_costing function.
    # @param regional_material [Float] Regional material cost factor (percent).
    # @param regional_installation [Float] Regional labour cost factor (percent).
    # @param reg_elec_mat [Float] Regional electrical material cost factor (percent).
    # @param reg_elec_inst [Float] Regional electrical labour cost factor (percent).
    # @param pumpFlow [Float] Total pump flow (m3/s) of the hydronic loop.
    # @return [Float]
    def getHeaderPipingDistributionCost(regional_material, regional_installation, reg_elec_mat, reg_elec_inst, pumpFlow)
      # Central header piping Cost
      numFlrs = @attributes.geometry_data["num_of_above_ground_stories"] + (@attributes.geometry_data["mech_rm_in_bsmt"] ? 1 : 0)
      if numFlrs < 3
        # Header pipe is same diameter as distribution pipes to zone floors
        hdrPipeSize = 1.25
        supHdrLen = numFlrs * @attributes.geometry_data["nominal_flr2flr_height"]
        names = ['Header 1.25 inch steel pipe', 'Header 1.25 inch pipe insulation', 'Header 1.25 inch gate valves', 'Header 1.25 inch steel tee']
      else  # Greater than 3 floors (including basement)

        # Header pipe size (inches) used for a given hydronic loop pump flow, as
        # [max pump flow (m3/s), pipe size] pairs.
        hdrPipeSize = [
          [0.0001262, 0.5],
          [0.0002524, 0.75],
          [0.0005047, 1.0],
          [0.0010090, 1.25],
          [0.0015773, 1.5],
          [0.0031545, 2.0],
          [Float::INFINITY, 2.5]
        ].find { |max_flow, _size| pumpFlow <= max_flow }[1]

        supHdrLen = @attributes.geometry_data["horizontal_dist"] +
                    @attributes.geometry_data["nominal_flr2flr_height"] * numFlrs
        names = ["Header Steel Pipe - #{hdrPipeSize} inch", "Header Pipe Insulation - #{hdrPipeSize} inch",
                 "Header Gate Valves - #{hdrPipeSize} inch", "Header Steel Tee - #{hdrPipeSize} inch"]
      end

      # Supply and return headers each have a steel pipe with insulation, a
      # gate valve and a tee.
      hdrPipeCost = getLocalizedHVACCost(names[0], 'SteelPipe', hdrPipeSize, true, regional_material, regional_installation, quantity: supHdrLen * 2)
      hdrPipeCost += getLocalizedHVACCost(names[1], 'PipeInsulation', hdrPipeSize, true, regional_material, regional_installation, quantity: supHdrLen * 2)
      hdrPipeCost += getLocalizedHVACCost(names[2], 'ValvesGate', hdrPipeSize, true, regional_material, regional_installation, quantity: 2)
      hdrPipeCost += getLocalizedHVACCost(names[3], 'SteelPipeTee', hdrPipeSize, true, regional_material, regional_installation, quantity: 2)

      # Electrical header costs. Central electric header cost for zonal heatingunits
      hdrLen = numFlrs * @attributes.geometry_data["nominal_flr2flr_height"]

      # Conduit - only one spreadsheet entry
      hdrConduitCost = getLocalizedHVACCost('Header Metal conduit', 'Conduit', '', true, reg_elec_mat, reg_elec_inst, quantity: hdrLen)

      # Wiring - size 10
      hdrWireCost = getLocalizedHVACCost('Header No 10 Wiring', 'Wiring', 10, true, reg_elec_mat, reg_elec_inst, quantity: hdrLen / 100)

      # Box - size 4
      hdrBoxCost = getLocalizedHVACCost('Header 4 inch deep Box', 'Box', 4, true, reg_elec_mat, reg_elec_inst, quantity: numFlrs)

      elecHdrCost = hdrConduitCost + hdrWireCost + hdrBoxCost

      # Central gas header cost will be determined in zonalsys_costing function since
      # this cost depends on existence of at least one gas-fired unit heater in building.

      hdrDistributionCost = hdrPipeCost + elecHdrCost

      return hdrDistributionCost
    end

    # Returns the length (ft) of exterior wall perimeter in a thermal zone
    # (including the zone multiplier), estimated as the exterior wall area
    # divided by the floor to floor height.
    # @param zone [OpenStudio::Model::ThermalZone]
    # @return [Float]
    def getZonePerimeterLength(zone)
      extWallArea = 0.0
      zone.getSpacesSorted.each do |space|
        if space.spaceType.empty? or space.spaceType.get.standardsSpaceType.empty? or space.spaceType.get.standardsBuildingType.empty?
          raise ("standards Space type and building type is not defined for space:#{space.name.get}. Skipping this space for costing.")
        end
        extWallArea += OpenStudio.convert(space.exteriorWallArea.to_f,"m^2","ft^2").get  # sq.ft.
      end
      return ( extWallArea / @attributes.geometry_data["nominal_flr2flr_height"] ) * zone.multiplier
    end

    # Returns the cost of the 1.25 inch insulated perimeter distribution
    # piping of a thermal zone and records it.
    # @param zone [OpenStudio::Model::ThermalZone]
    # @param regional_material [Float] Regional material cost factor (percent).
    # @param regional_installation [Float] Regional labour cost factor (percent).
    # @param num_sets [Integer] Number of sets of supply/return piping.
    # @return [Float]
    def getPerimDistPipingCost(zone, regional_material, regional_installation, num_sets = 1)
      # Get perimeter distribution piping cost
      perimTotal = getZonePerimeterLength(zone) * num_sets

      # 1.25 inch Steel pipe
      perimPipingCost = getLocalizedHVACCost('Perimeter Distribution - 1.25 inch steel pipe', 'SteelPipe', 1.25, true, regional_material, regional_installation,
                                             quantity: perimTotal)

      # 1.25 inch Steel pipe insulation
      perimPipingCost += getLocalizedHVACCost('Perimeter Distribution - 1.25 inch pipe insulation', 'PipeInsulation', 1.25, true, regional_material, regional_installation,
                                              quantity: perimTotal)

      return perimPipingCost
    end

    # Returns the cost of the perimeter distribution wiring (No 10 wire in
    # metal conduit) of a thermal zone and records it.
    # @param zone [OpenStudio::Model::ThermalZone]
    # @param regional_material [Float] Regional material cost factor (percent).
    # @param regional_installation [Float] Regional labour cost factor (percent).
    # @return [Float]
    def getPerimDistWiringCost(zone, regional_material, regional_installation)
      # Get perimeter distribution wiring cost
      perimTotal = getZonePerimeterLength(zone)

      # Conduit - only one spreadsheet entry
      perimWiringCost = getLocalizedHVACCost('Perimeter Distribution - Metal conduit', 'Conduit', '', true, regional_material, regional_installation,
                                             quantity: perimTotal)

      # Wiring - size 10
      perimWiringCost += getLocalizedHVACCost('Perimeter Distribution - No 10 Wiring', 'Wiring', 10, true, regional_material, regional_installation,
                                              quantity: perimTotal / 100)

      return perimWiringCost
    end

    # Get information on Zonal VRF System in a Thermal Zone
    def getZonalVRFInfo(zone:, prototype_creator:, zonalSys:, vrfSystemFloors:, regMat:, regLab:, numZones:)
      #Get heating and cooling coil objects
      heatingCoil = zonalSys.heatingCoil.get.to_CoilHeatingDXVariableRefrigerantFlow.get
      coolingCoil = zonalSys.coolingCoil.get.to_CoilCoolingDXVariableRefrigerantFlow.get

      # Get heating capacity
      heatingCapkW = get_sized_value(heatingCoil, 'RatedTotalHeatingCapacity')/1000.0

      # Get cooling capacity
      if coolingCoil.isRatedTotalCoolingCapacityAutosized.to_bool
        coolingCapkW = coolingCoil.autosizedRatedTotalCoolingCapacity.to_f/1000.0
      else
        coolingCapkW = coolingCoil.grossRatedTotalCoolingCapacityAtSelectedNominalSpeedLevel.to_f/1000.0
      end

      # Get the multiplier for the thermal zone
      zoneMult = zone.multiplier

      # Set capacity to the highest of the heating or cooling capacity and adjust for the thermal zone multiplier
      heatingCapkW >= coolingCapkW ? totalCapkW = heatingCapkW/zoneMult : totalCapkW = coolingCapkW/zoneMult

      # Get the thermal zone (TZ) and collect information on:
      # The TZ name.
      # The TZ capacity.
      # The spaces associated with the TZ.
      # The floors the spaces occupy.
      # The total ceiling area and floor area for each floor the spaces occupy.
      # The centroid of all of the spaces on a given floor (this may be outside of the spaces for some geometries)
      # The building story names and objects associated with a thermal zone.
      # the ceiling and floor area of the spaces associated with it for each floor they occupy
      # The capacity of the TZ on a given floor (calculated at total capacity * floor area of TZ spaces on floor/total TZ floor area)
      # The VRF ceiling mounts required and associated cost
      # The VRF system controllers cost
      tzFloorsInfo = prototype_creator.thermal_zone_get_centroid_per_floor(zone)
      tzFloorsInfo.each do |tzFloor|
        tzStoryFloorArea_m2 = 0
        tzSpaceMults = []
        tzFloor[:spaces].each do |tz_space|
          tzStoryFloorArea_m2 += tz_space.floorArea.to_f
          tzSpaceMults << tz_space.multiplier.to_f
        end
        tzFloorCapkW = totalCapkW * tzStoryFloorArea_m2 / zone.floorArea.to_f
        # Get the VRF Ceiling mount information and cost
        vrfCeilMountInfo = getHVACDBInfo(name: "VRF Ceiling Mount", materialLookup: "VRF-CeilingMount", materialSize: tzFloorCapkW, exactMatch: false)
        # Get VRF Ceiling mount cost.
        material, labour = get_material_cost_by_id(vrfCeilMountInfo[:name], vrfCeilMountInfo[:hvac_material], vrfCeilMountInfo[:multiplier])
        # The multiplier (number of units required to meet the demand) is already included in the material and labour cost.
        vrfCeilMountCost = (material*regMat + labour*regLab) / 100.0
        # Get the VRF System Controller Cost (for 1 controller)
        material, labour = getHVACCost("VRF System Controller", 'VRF-Sys-Controller', nil, true)
        # Since material and labour are for 1 controller the multiplier is added here.
        vrfSysContCost = (material * regMat + labour * regLab) * vrfCeilMountInfo[:multiplier] / 100.0

        # Put the thermal zone information for the floor into a hash.
        tzFloorInfo = {
          tzName: zone.name.to_s,
          tzNum: numZones,
          tzFloorName: tzFloor[:story_name],
          tzFloorCeilingAream2: tzFloor[:ceiling_area],
          tzMult: zoneMult,
          tzSpaces: tzFloor[:spaces],
          tzSpaceMults: tzSpaceMults,
          tzFloorArea_m2: tzStoryFloorArea_m2,
          tzFloorCapkW: tzFloorCapkW,
          tzCentroid: tzFloor[:centroid],
          vrfCeilMountInfo: vrfCeilMountInfo,
          vrfCeilMountCost: vrfCeilMountCost,
          vrfSysContCost: vrfSysContCost
        }

        # Add the TZ information for the floor to a hash containing all of the thermal zones.
        vrfSystemFloors = compileZonalVRFFloors(vrfSystemFloors: vrfSystemFloors, tzFloor: tzFloorInfo)
      end
      return vrfSystemFloors
    end

    # Cost zonal VRF systems including zone equipment (ceiling units and associated tubing and wiring), floor equipment (
    # branch distributor on each floor), VRF system condenser (assumed one on rooftop and another every 50m), and piping
    # and wiring linking the branch distributors to one another and to the condensers.
    #
    # Takes in:
    # vrfSystemFloors = {
    #         maxCeil(float):  The height of the thermal zone served by a VRF system with the highest ceiling in the
    #                          building.  This is referenced to the global origin for the building.  The units are m.
    #         lowCeil(float):  The height of the thermal zone served by a VRF system with the lowest ceiling in the
    #                          building.  This is referenced to the global origin for the building.  The units are m.
    #         vrfFloors(array):  [
    #           storyName(string):  Name of the current floor (story).
    #           buildStoryObj(Obj):  The OpenStudio object associated with the current floor (story).
    #           floorAream2:  Total floor area (m2) of thermal zones on the current floor served by VRF systems.  Does not
    #                         include multipliers.
    #           floorCeillingAream2:  The Total ceiling area (m2) of thermal zones on the current floor served by VRF
    #                                 systems.  Does not include multipliers.
    #           floorTZs(array):  An array containing each tzFloor hash described above for the current floor.
    #
    #         ]
    #       }
    # model(hash):  OpenStudio building model.
    # prototype_creator(object):  OpenStudio-Standards object for whichever version of NECB was used to create the model.
    # regMat(float):  HVAC regional cost factor for materiel.
    # regLab(float):  HVAC regional cost factor for labour.
    # cumulCost(float):  Cumulative zonal system cost.
    #
    # Output(float):  Total cost for VRF system.  Also adds information to @costing_report for condenser(s), VRF zonal
    #                 systems, and branch distributors.
    def getZonalVRFCosting(vrfSystemFloors:, model:, prototype_creator:, regMat:, regLab:, cumulCost:)
      # Include empty array in costing report for branch distributor costs on each floor
      @costing_report['heating_and_cooling']['floor_systems'] = []
      total_cost = 0
      vrfWireInfo = getHVACDBInfo(name: "VRF Wiring", materialLookup: "wiring", materialSize: 10, exactMatch: true)
      regMatElec, regLabElec = get_regional_cost_factors(@costing_report['province_state'], @costing_report['city'], vrfWireInfo[:hvac_material])

      # Find the center of the highest roof
      roof_cent_info = prototype_creator.find_highest_roof_centre(model)
      roof_cent = roof_cent_info[:roof_centroid]
      # Find the distance between the highest roof and the ceiling of the lowest space served by a VRF system
      maxHeightDiff = (roof_cent[2] - vrfSystemFloors[:lowCeil]).to_f.round(8)
      # Get the condenser cost
      vrfCondenserCost = costVRFCondenser(model: model, maxHeightDiff: maxHeightDiff, regMat: regMat, regLab: regLab, regMatElec: regMatElec, regLabElec:regLabElec)
      total_cost += vrfCondenserCost
      vrfSystemFloors[:vrfFloors].each do |currFloor|
        vrfDistWallInfo = getWallWithLargestArea(currFloor: currFloor)
        vrfDistWallCent = vrfDistWallInfo[:wallCent]
        totalFloorCapkW = 0
        totalFloorCeilUnits = 0
        floorMults = []
        currFloor[:floorTZs].each do |floorTZ|
          zoneWallLengthm = (vrfDistWallCent[0] - floorTZ[:tzCentroid][0]).abs + (vrfDistWallCent[1] - floorTZ[:tzCentroid][1]).abs
          zoneWallLengthft = (OpenStudio.convert(zoneWallLengthm, 'm', 'ft').get)
          elecLength = zoneWallLengthft + 10.0 * (floorTZ[:vrfCeilMountInfo][:multiplier] - 1)

          # Get the zone refrigerant tubing cost (tubing running from the ceiling units to the brancd distributers).  A
          # Size of 50 is used for interior refrigerant tubing while 10 is used for the exterior tubing used between the
          # branch distributors and the condensers.
          zoneRefrigTubingMat, zoneRefrigTubingLab = getHVACCost("VRF Zone Refrigerant Tubing", 'Refrig-tubing', 50, true)
          # Refrigerant tubing comes in 50 ft rolls
          zoneRefrigTubingCost = ((zoneRefrigTubingMat * regMat + zoneRefrigTubingLab * regLab) / 100) * elecLength / 50.0

          # Include condensate line tubing cost
          zoneCondTubingMat, zoneCondTubingLab = getHVACCost('VRF Zone Condensate Line Tubing', 'PEX_tubing', 0.5, true)
          zoneCondTubingCost = ((zoneCondTubingMat * regMat + zoneCondTubingLab * regLab) / 100) * elecLength

          # Include coupler cost for condensate line
          zoneCondCouplingMat, zoneCondCouplingLab = getHVACCost('VRF Zone Condensate Line Couplers', 'PVC_coupling', 0.5, true)
          zoneCondCouplingCost = ((zoneCondCouplingMat * regMat + zoneCondCouplingLab * regLab) / 100) * floorTZ[:vrfCeilMountInfo][:multiplier]

          # Include tee cost for condensate line
          zoneCondTeeMat, zoneCondTeeLab = getHVACCost('VRF Zone Condensate Line Tees', 'PVC_tee', 0.5, true)
          zoneCondTeeCost = ((zoneCondTeeMat * regMat + zoneCondTeeLab * regLab) / 100) * floorTZ[:vrfCeilMountInfo][:multiplier]

          # Total condensate line cost
          zoneCondLineCost = zoneCondTubingCost + zoneCondCouplingCost + zoneCondTeeCost

          # Get the wiring cost
          zoneWiringMat, zoneWiringLab = get_material_cost_by_id(vrfWireInfo[:name], vrfWireInfo[:hvac_material], vrfWireInfo[:multiplier])
          zoneWiringCost = ((zoneWiringMat*regMatElec + zoneWiringLab*regLabElec)/100)*elecLength/100

          # Get the conduit cost
          zoneConduitMat, zoneConduitLab = getHVACCost("VRF Zone Conduit", 'Conduit', nil, true)
          zoneConduitCost = ((zoneConduitMat*regMatElec + zoneConduitLab*regLabElec)/100)*elecLength

          # Get the total cost
          totalZoneCost = (zoneRefrigTubingCost + zoneCondLineCost + zoneWiringCost + zoneConduitCost + floorTZ[:vrfCeilMountCost] + floorTZ[:vrfSysContCost])*floorTZ[:tzMult]

          total_cost += totalZoneCost

          # Record the zone VRF items (including the thermal zone multiplier).
          ceilMult = floorTZ[:vrfCeilMountInfo][:multiplier]
          tzMult = floorTZ[:tzMult]
          add_costed_material(floorTZ[:vrfCeilMountInfo][:hvac_material], ceilMult * tzMult)
          addCostedHVACItem("VRF System Controller", 'VRF-Sys-Controller', nil, true, ceilMult * tzMult)
          addCostedHVACItem("VRF Zone Refrigerant Tubing", 'Refrig-tubing', 50, true, elecLength / 50.0 * tzMult)
          addCostedHVACItem('VRF Zone Condensate Line Tubing', 'PEX_tubing', 0.5, true, elecLength * tzMult)
          addCostedHVACItem('VRF Zone Condensate Line Couplers', 'PVC_coupling', 0.5, true, ceilMult * tzMult)
          addCostedHVACItem('VRF Zone Condensate Line Tees', 'PVC_tee', 0.5, true, ceilMult * tzMult)
          add_costed_material(vrfWireInfo[:hvac_material], vrfWireInfo[:multiplier] * elecLength / 100 * tzMult)
          addCostedHVACItem("VRF Zone Conduit", 'Conduit', nil, true, elecLength * tzMult)

          cumulCost += total_cost
          # Add zonal cost to report
          @costing_report['heating_and_cooling']['zonal_systems'] << {
            'systype' => 'zonalVRF',
            'zone_number' => floorTZ[:tzNum],
            'zone_name' => floorTZ[:tzName],
            'zone_multiple' => floorTZ[:tzMult],
            'heat_capacity(kW)' => floorTZ[:tzFloorCapkW].round(1),
            'cool_capacity(kW)' => floorTZ[:tzFloorCapkW].round(1),
            'heat_cost' => 0.00,
            'cool_cost' => 0.00,
            'heatcool_cost' => ((floorTZ[:vrfCeilMountCost] + floorTZ[:vrfSysContCost]) * floorTZ[:tzMult]).round(0),
            'piping_cost' => ((zoneRefrigTubingCost + zoneCondLineCost) * floorTZ[:tzMult]).round(0),
            'wiring_cost' => ((zoneWiringCost + zoneConduitCost) * floorTZ[:tzMult]).round(0),
            'num_units' => floorTZ[:vrfCeilMountInfo][:multiplier],
            'cumulative_zonal_cost' => cumulCost.round(0)
          }
          totalFloorCapkW += floorTZ[:tzFloorCapkW]
          totalFloorCeilUnits += floorTZ[:vrfCeilMountInfo][:multiplier]
          # Determine the distribution of thermal zone multipliers on the floor.  For each thermal zone on the floor get
          # the multiplier.  If the same multiplier is already in the arry then add 1 to the number of occurrences of that
          # multiplier.  If the multiplier is not in the array then add the multiplier to the array with an occurrence of
          # one.
          if floorMults.empty?
            floorMults << {
              zoneMult: floorTZ[:tzMult],
              numMults: 1
            }
          else
            numFloorMult = floorMults.select{|data| data[:zoneMult] == floorTZ[:tzMult]}
            if numFloorMult.empty?
              floorMults << {
                zoneMult: floorTZ[:tzMult],
                numMults: 1
              }
            else
              numFloorMult[0][:numMults] += 1
            end
          end
        end
        # Find the number of and type of branch distributors which meet the number of ceiling unit criteria and capacity
        # criteria.  Costing for a separate, smaller, branch distributor may be returned if multiple branch distributors
        # are required to meet the connection or load requirements.  In this case this smaller branch distributor will
        # meet any connection or capacity remaining from the main equipment*(multiplier - 1).  In some cases most of the
        # requirements may be met by the (multiplier - 1)*equipment and a much smaller piece of equipment can be used for
        # the remaining requipments.
        vrfBranchDistInfo, vrfBranchDistInfoRed= getHVACMultiSizeDBInfo(name: 'VRF Branch Distributors', materialLookup: 'VRF-Solenoid', materialCap: totalFloorCapkW, materialCon: totalFloorCeilUnits)
        # Get the branch distributor cost
        vrfBranchDistMat, vrfBranchDistLab = get_material_cost_by_id(vrfBranchDistInfo[:name], vrfBranchDistInfo[:hvac_material], vrfBranchDistInfo[:multiplier])
        vrfBranchDistCost = (vrfBranchDistMat*regMat + vrfBranchDistLab*regLab)/100
        # Using the distribution of zone multipliers on the floor find which appears most often.
        initMaxMult = floorMults.max_by{|data| data[:numMults]}
        # If several different zone multipliers appear the same number of times then choose the largest zone multiplier
        floorMultsMatch = floorMults.select{|data| data[:numMults] == initMaxMult[:numMults]}
        if floorMultsMatch.size > 1
          maxMult = floorMultsMatch.max_by{|data| data[:zoneMult]}[:zoneMult]
        else
          maxMult = initMaxMult[:zoneMult]
        end
        # multiply the branch distributer cost by the floor multiplier
        totalVRFBranchDistCost = vrfBranchDistCost*maxMult
        add_costed_material(vrfBranchDistInfo[:hvac_material], vrfBranchDistInfo[:multiplier] * maxMult)

        # Add branch distributor cost to report
        @costing_report['heating_and_cooling']['floor_systems'] << {
          'systype' => 'VRFBranchDistributor',
          'floor_name' => currFloor[:storyName],
          'floor_multiple' => maxMult,
          'heat_capacity(kW)' => totalFloorCapkW.round(1),
          'cool_capacity(kW)' => totalFloorCapkW.round(1),
          'num_ceiling_units' => totalFloorCeilUnits,
          'heatcool_cost' => totalVRFBranchDistCost.round(0),
          'num_units' => vrfBranchDistInfo[:multiplier],
          'total_floor_cost' => totalVRFBranchDistCost.round(0)
        }

        total_cost += totalVRFBranchDistCost

        # Check if a smaller piece of equipment was found to meet the requirements remaining after removing the
        # (multiplier-1) requirements.
        unless vrfBranchDistInfoRed.nil?
          # Get the branch distributor cost
          vrfBranchDistRedMat, vrfBranchDistRedLab = get_material_cost_by_id(vrfBranchDistInfo[:name], vrfBranchDistInfoRed[:red_ret_hash], 1.0)
          vrfBranchDistRedCost = (vrfBranchDistRedMat*regMat + vrfBranchDistRedLab*regLab)/100

          # multiply the branch distributer cost by the floor multiplier
          totalVRFBranchDistRedCost = vrfBranchDistRedCost*maxMult
          add_costed_material(vrfBranchDistInfoRed[:red_ret_hash], maxMult)

          # Add branch distributor cost to report
          @costing_report['heating_and_cooling']['floor_systems'] << {
            'systype' => 'VRFBranchDistributor',
            'floor_name' => currFloor[:storyName],
            'floor_multiple' => maxMult,
            'heat_capacity(kW)' => vrfBranchDistInfoRed[:numCap].to_f.round(1),
            'cool_capacity(kW)' => vrfBranchDistInfoRed[:numCap].to_f.round(1),
            'num_ceiling_units' => vrfBranchDistInfoRed[:numCon].to_f.round(1),
            'heatcool_cost' => totalVRFBranchDistRedCost.round(0),
            'num_units' => 1.0,
            'total_floor_cost' => totalVRFBranchDistRedCost.round(0)
          }
          total_cost += totalVRFBranchDistRedCost
        end
      end
      return total_cost
    end

    # This method takes information about a thermal zone served by a VRF system (tzFloor) and adds it to the collection of
    # thermal zones also served by VRF systems on the same floor.  The ultimate output (once all thermal zones are read)
    # is an array of hashes.  Each entry in the array represents a floor of the building.  Each floor entry contains
    # information about thermal zones served by VRF systems on that floor.
    #
    # The information on the thermal zone served by a VRF system on a given floor is contained in tzFloor.  The overall
    # collection of thermal zone information by floors is contained in vrfSystemFloors.  This method modifies
    # vrfSystemFloors which is why that is an input and output for the method.  Both tzFloor and vrfSystemFloors are
    # described below:
    # Input:
    #       tzFloor = {
    #         tzName(string): Name of the thermal zone.
    #         tzFloorName(string): Name of the floor the thermal zone is on (or if the TZ is on multiple floors the
    #                              name of the current floor being looked at for the thermal zone).
    #         tzFloorCeilingAream2(float): The ceiling area (m2) of the thermal zone on the given floor (this is for the
    #                                      current thermal zone only and does not include multiples).
    #         tzMult(float): The multiplier for the thermal zone (that is the thermal zone is modeled as tzMult number
    #                        of identical thermal zones).
    #         tzSpaces(array): An array containing all of the space objects contained by the thermal zone on the given
    #                          floor.
    #         tzSpaceMults(array): An array containing all of the multipliers for the spaces in tzSpaces (probably all the
    #                              same as tzMult but I added it anyway).
    #         tzFloorArea_m2(float): The floor area (m2) of all of the spaces in the thermal zone on the given floor (this
    #                                is for the current thermal zone only and does not include multiples).
    #         tzFloorCapkW(float): The capacity (kW) of the thermal zone VRF system for the current floor.  It is the
    #                              highest of the heating and cooling capacities for the VRF system.  It dose not include
    #                              multipliers and is only for the current floor.  If the same thermal zone spans multiple
    #                              floors then this is the total copacity for the thermal zone times tzFloorArea_m2
    #                              divided by the total floor area for the thermal zone.
    #         tzCentroid(array):  This is an array containing three items.  These items ore x, y and z coordinates of the
    #                             centroid of the current thermal zone on the current floor referenced to the global
    #                             origin for the building.  The units are in m.  Note that, depending on the shape of the
    #                             thermal zone on the current floor, the centroid may not actually lie in the thermal
    #                             zone (e.g. for an L shaped thermal zone the centroid may be outside the L).
    #         vrfCeilMountInfo(hash): This is a hash containing the costing information, from the costing spreadsheet, for
    #                                 the VRF ceiling mounts serving the thermal zone on the current floor.  It is only
    #                                 for the current floor and does not include tz multipliers.
    #         vrfCeilMountCost(float): The cost of the VRF ceiling mounts serving the thermal zone on the current floor.
    #                                  It is only for the current floor and does not include tz multipliers.
    #         vrfSysContCost: The cost of the VRF system controllers that are associated with each VRF ceiling mount.  It
    #                         is only for the current floor and does not include tz multipliers.
    #       }
    #
    #       vrfSystemFloors = {
    #         maxCeil(float):  The height of the thermal zone served by a VRF system with the highest ceiling in the
    #                          building.  This is referenced to the global origin for the building.  The units are m.
    #         lowCeil(float):  The height of the thermal zone served by a VRF system with the lowest ceiling in the
    #                          building.  This is referenced to the global origin for the building.  The units are m.
    #         vrfFloors(array):  [
    #           storyName(string):  Name of the current floor (story).
    #           buildStoryObj(Obj):  The OpenStudio object associated with the current floor (story).
    #           floorAream2:  Total floor area (m2) of thermal zones on the current floor served by VRF systems.  Does not
    #                         include multipliers.
    #           floorCeillingAream2:  The Total ceiling area (m2) of thermal zones on the current floor served by VRF
    #                                 systems.  Does not include multipliers.
    #           floorTZs(array):  An array containing each tzFloor hash described above for the current floor.
    #
    #         ]
    #       }
    #
    def compileZonalVRFFloors(vrfSystemFloors:, tzFloor:)
      # Check for the highest ceiling and lowest ceiling.
      vrfSystemFloors[:maxCeil] = tzFloor[:tzCentroid][2].to_f if tzFloor[:tzCentroid][2].to_f >= vrfSystemFloors[:maxCeil].to_f
      vrfSystemFloors[:lowCeil] = tzFloor[:tzCentroid][2].to_f if tzFloor[:tzCentroid][2].to_f <= vrfSystemFloors[:lowCeil].to_f
      # If this is the first time vrfSystemFloors has been used add a new floor and enter the information for tzFloor in
      # it.
      if vrfSystemFloors[:vrfFloors].empty?
        vrfSystemFloors[:vrfFloors] << {
          storyName: tzFloor[:tzFloorName],
          buildStoryObj: tzFloor[:tzSpaces][0].buildingStory.get,
          floorAream2: tzFloor[:tzFloorArea_m2],
          floorCeilingAream2: tzFloor[:tzFloorCeilingAream2],
          floorTZs: [tzFloor]
        }
      else
        # If vrfSystemFloors has been used check if the the floor that tzFloor is on has an entry already.
        vrfFloor = vrfSystemFloors[:vrfFloors].select{|sysFloor| sysFloor[:storyName].to_s.upcase == tzFloor[:tzFloorName].to_s.upcase}
        # If no entry has been made for the floor tzFloor is on then add a new floor and include the tzFloor info.
        if vrfFloor.empty?
          vrfSystemFloors[:vrfFloors] << {
            storyName: tzFloor[:tzFloorName],
            buildStoryObj: tzFloor[:tzSpaces][0].buildingStory.get,
            floorAream2: tzFloor[:tzFloorArea_m2],
            floorCeilingAream2: tzFloor[:tzFloorCeilingAream2],
            floorTZs: [tzFloor]
          }
        else
          # If the floor that tzFloor is on has already been made then adjust the floor information to include tzFloor.
          vrfFloor[0][:floorAream2] += tzFloor[:tzFloorArea_m2]
          vrfFloor[0][:floorCeilingAream2] += tzFloor[:tzFloorCeilingAream2]
          vrfFloor[0][:floorTZs] << tzFloor
        end
      end
      return vrfSystemFloors
    end

    # This method finds and returns the outside wall with the largest area on a given building story.  It takes in:
    #         currFloor = {
    #           storyName(string):  Name of the current floor (story).
    #           buildStoryObj(Obj):  The OpenStudio object associated with the current floor (story).
    #           floorAream2:  Total floor area (m2) of thermal zones on the current floor served by VRF systems.  Does not
    #                         include multipliers.
    #           floorCeillingAream2:  The Total ceiling area (m2) of thermal zones on the current floor served by VRF
    #                                 systems.  Does not include multipliers.
    #           floorTZs(array):  An array containing each tzFloor hash described above for the current floor.
    #
    #         }
    # It returns a hash containing the following:
    # wallRetHash = {
    #         largestOutsideWallObj(OS Object):  OpenStudio surface object with the largest gross area that has a 'wall'
    #                                            surface type and an 'Outdoors' outside boundary condition.
    #         wallCentObj(array of floats):  OpenStudio point3d object containing the x, y, z coordinates of the wall above
    #                                  wall's centroid.  In local coordinate system.
    #         wallCentOrigin(array of OS Objects):  Coordinates of the local wall origin in the absolute building
    #                                               coordinate system.
    #         wallCent(array of floats):  Coordinates of the wall's centroid in floats referenced to the building
    #                                     coordinate system.
    # }
    def getWallWithLargestArea(currFloor:)
      outsideWalls = []
      # Get all the spaces associated with the building story
      floorSpaces = currFloor[:buildStoryObj].spaces
      # Cycle through each space associated with the building story.
      floorSpaces.each do |floorSpace|
        # Get the surfaces in the spcae which have a 'Wall' Surface Type and an 'Outdoors' outside boundary condition.
        spaceOutWalls = floorSpace.surfaces.select{|surf| surf.surfaceType.to_s.upcase == 'WALL' && ((surf.outsideBoundaryCondition.to_s.upcase == 'OUTDOORS') || (surf.outsideBoundaryCondition.to_s.upcase == 'GROUND') || (surf.outsideBoundaryCondition.to_s.upcase == 'FOUNDATION'))}
        # Add these surfaces to the array containing outdoor walls.
        spaceOutWalls.each{|outWall| outsideWalls << outWall}
      end
      # Find and return the outside wall object with the largest gross area.
      largestWall = outsideWalls.sort.max_by{|outWall| outWall.grossArea.to_f}
      largestWallSpace = largestWall.space.get
      largestWallSpaceOrigin = [
        largestWallSpace.xOrigin,
        largestWallSpace.yOrigin,
        largestWallSpace.zOrigin
      ]
      wallCentObj = largestWall.centroid
      wallCent = [
        wallCentObj.x.to_f + largestWallSpaceOrigin[0].to_f,
        wallCentObj.y.to_f + largestWallSpaceOrigin[1].to_f,
        wallCentObj.z.to_f + largestWallSpaceOrigin[2].to_f
      ]
      wallRetHash = {
        largestOutsideWallObj: largestWall,
        wallCentObj: wallCentObj,
        wallCentOrigin: largestWallSpaceOrigin,
        wallCent: wallCent
      }
      return wallRetHash
    end

    # Costing for the VRF Condenser(s) and the wiring and piping conecting the Condenser(s) to the branch distributors
    # on each floor of the building with thermal zones served by a VRF system.
    #
    # Taking in:
    # model(hash): OpenStudio building model
    # maxHeightDiff(float, m):  Difference between height of highest ceiling and ceiling of lowest space served by a VRF
    #                           system.
    # regMat(float):  HVAC regional cost factor for material.
    # regLab(float):  HVAC regional cost factor for labour.
    # RegMatElec(float):  Electrical regional cost factor for material.
    # RegLabElec(float):  Electrical regional cost factor for labour.
    #
    # Returns:
    # Total VRF condensor cost (also adds information to @costing_report).
    def costVRFCondenser(model:, maxHeightDiff:, regMat:, regLab:, regMatElec:, regLabElec:)
      # VRF systems have a maximum height difference of 50m.  If the height difference calculated above is greater than
      # 50m then determine how many VRF condensers are required (one every 50m)
      numVRFheight = 1.0
      if maxHeightDiff > 50.0
        (maxHeightDiff % 50.0).round(1) > 0.0 ? numVRFheight = (maxHeightDiff / 50.0).to_i.to_f + 1.0 : numVRFheight = (maxHeightDiff / 50.0).to_f.round(0)
      end
      # Get the VRF condenser and calculate the overall capacity as the largest of the heating or cooling capacities.
      vrfCond = model.getAirConditionerVariableRefrigerantFlows[0]
      heatingCapkW = get_sized_value(vrfCond, 'GrossRatedHeatingCapacity')/1000.0
      coolingCapkW = get_sized_value(vrfCond, 'GrossRatedTotalCoolingCapacity')/1000.0
      heatingCapkW >= coolingCapkW ? vrfCondCapkW = heatingCapkW : vrfCondCapkW = coolingCapkW
      # If more than one VRF condenser is present because of a large height difference then assume each VRF condenser will
      # serve the same fraction of the load.  Divide the revised capacity as the original capacity divided by the number
      # of VRF condensers required to compensate for a height difference (the default is 1).
      modVRFCondCapkW = vrfCondCapkW / numVRFheight
      vrfCondInfo = getHVACDBInfo(name: "VRF Condenser Unit", materialLookup: "VRF-HP-HRV-Outdoor", materialSize: modVRFCondCapkW, exactMatch: false)
      vrfSizeMult = vrfCondInfo[:multiplier]
      vrfMat, vrfLab = get_material_cost_by_id(vrfCondInfo[:name], vrfCondInfo[:hvac_material], vrfCondInfo[:multiplier])
      vrfCondCost = (vrfMat * regMat + vrfLab * regLab) / 100

      # Cost the refrigerant tubing (assume 20' of 0.5" supply and 1.0833" return tubing)
      # vrfCondSizeTon = (OpenStudio.convert(modVRFCondCapkW.to_f, 'kW', 'kBtu/hr').get)/12.0
      refrigPipeMat, refrigPipeLab = getHVACCost("Refrigerant Piping", 'refrig-tubing-large', 20, true)
      refrigPipingCost = (refrigPipeMat * regMat + refrigPipeLab * regLab) / 100

      # Cost insulation for tubing (assume 20' of 1.25" pipe insulation for both the supply and return refrigerant tubing)
      refrigInsMat, refrigInsLab = getHVACCost('Refrigerant Insulation', 'pipeinsulation', 1.25, true)
      refrigInsulationCost = (refrigInsMat * regMat + refrigInsLab * regLab) * 2 * 20 / 100

      # Cost the wiring
      vrfWireMat, vrfWireLab = getHVACCost('VRF Wiring', 'wiring', 10, true)
      vrfWireLength = 20
      vrfWiringCost = ((vrfWireMat*regMatElec + vrfWireLab*regLabElec)/100)*vrfWireLength/100

      # Cost the Conduit
      vrfConduitMat, vrfConduitLab = getHVACCost('VRF Wiring Conduit', 'Conduit', nil, true)
      vrfConduitCost = ((vrfConduitMat*regMatElec + vrfConduitLab*regLabElec)/100)*vrfWireLength

      # Cost the disconnect
      vrfDiscMat, vrfDiscLab = getHVACCost('VRF Wiring Disconnect', 'Safety_switch', 60, true)
      vrfDiscCost = (vrfDiscMat*regMatElec + vrfDiscLab*regLabElec)/100

      # Determine the Tubing and wiring between the branch distributors and the condenser unit on the roof.  This cost is
      # included with the condenser cost since this is for the entire building and only depends on the distance between
      # the height difference between the lowest space served by a VRF system and the roof center height.  It will be the
      # same cost even if there are several condensers because of height restrictions).
      #
      # Get the refrigerant tubing cost.  Exterior refrigerant tubing is given in 10' lengths of 0.5" supply and 1-1/8"
      # return tubing.  The tubing is assumed to run inside the building so no insulation or all-weather protection is
      # provided.
      buildRefrigTubingMat, buildRefrigTubingLab = getHVACCost("VRF Building Refrigerant Tubing", 'refrig-tubing-large', 10, true)
      # Get distance between lowest floor served by the VRF system and the roof in feet
      maxHeightDiffFt = OpenStudio.convert(maxHeightDiff, 'm', 'ft').get
      # Tubing cost divided by ten because tubing costing is provided in 10 ft rolls
      buildRefrigCost = ((buildRefrigTubingMat * regMat + buildRefrigTubingLab * regLab) / 100) * maxHeightDiffFt / 10.0

      # Get the cost of condensate tubing for the whole building.  A different height is used than the that for
      # refrigerant tubing since the condensate line must extend from the height of the roof (where the condenser is) to
      # the ground floor (if maxHeightDiff does not extend the entire building height) or basement ()if maxHeightDiff
      # includes a basement).
      buildCondMat, buildCondLab = getHVACCost('Building Condensate pipe', 'PEX_tubing', 0.5, true)
      buildCondCost = ((buildCondMat * regMat + buildCondLab * regLab) / 100) * maxHeightDiffFt

      # Get the wiring cost (note wiring comes in 100 ft lengths)
      buildWiringMat, buildWiringLab = getHVACCost('VRF Wiring', 'wiring', 10, true)
      buildWiringCost = ((buildWiringMat * regMatElec + buildWiringLab * regLabElec) / 100) * maxHeightDiffFt / 100.0

      # Get the conduit cost
      buildConduitMat, buildConduitLab = getHVACCost("VRF Building Conduit", 'Conduit', nil, true)
      buildConduitCost = ((buildConduitMat * regMatElec + buildConduitLab * regLabElec) / 100) * maxHeightDiffFt

      # Find totals
      totalVRFCondCost = vrfCondCost * numVRFheight
      totalVRFPipingCost = (refrigPipingCost + refrigInsulationCost) * numVRFheight * vrfSizeMult + buildRefrigCost + buildCondCost
      totalVRFWiringCost = (vrfWiringCost + vrfConduitCost + vrfDiscCost) * numVRFheight * vrfSizeMult + buildWiringCost + buildConduitCost
      totalVRFEquipCost = totalVRFCondCost + totalVRFPipingCost + totalVRFWiringCost

      # Record the condenser, piping and wiring items (including the number of
      # condensers and the condenser size multiplier).
      numCond = numVRFheight * vrfSizeMult
      add_costed_material(vrfCondInfo[:hvac_material], vrfSizeMult * numVRFheight)
      addCostedHVACItem("Refrigerant Piping", 'refrig-tubing-large', 20, true, numCond)
      addCostedHVACItem('Refrigerant Insulation', 'pipeinsulation', 1.25, true, 2 * 20 * numCond)
      addCostedHVACItem('VRF Wiring', 'wiring', 10, true, vrfWireLength / 100.0 * numCond)
      addCostedHVACItem('VRF Wiring Conduit', 'Conduit', nil, true, vrfWireLength * numCond)
      addCostedHVACItem('VRF Wiring Disconnect', 'Safety_switch', 60, true, numCond)
      addCostedHVACItem("VRF Building Refrigerant Tubing", 'refrig-tubing-large', 10, true, maxHeightDiffFt / 10.0)
      addCostedHVACItem('Building Condensate pipe', 'PEX_tubing', 0.5, true, maxHeightDiffFt)
      addCostedHVACItem('VRF Wiring', 'wiring', 10, true, maxHeightDiffFt / 100.0)
      addCostedHVACItem("VRF Building Conduit", 'Conduit', nil, true, maxHeightDiffFt)


      # Add to VRF Condenser cost report.  I was not sure where to put this since it was really neither a plant unit or a
      # zonal unit.  I guess it supplies several zones so that makes it plant equipment.
      @costing_report['heating_and_cooling']['plant_equipment']  << {
        'type' => 'VRF Zonal System Condenser',
        'nom_flr2flr_hght_ft' => 0.0,
        'ht_roof_ft' => maxHeightDiffFt.round(1),
        'longest_distance_to_ext_ft' => 0.0,
        'wiring_and_gas_connections_distance_ft' => (vrfWireLength*numVRFheight*vrfSizeMult + maxHeightDiffFt).round(1),
        'equipment_cost' => totalVRFCondCost.round(0),
        'wiring_and_gas_connections_cost' => totalVRFWiringCost.round(0),
        'pump_cost' => 0.00,
        'piping_cost' => totalVRFPipingCost.round(0),
        'total_cost' => totalVRFEquipCost.round(0)
      }

      return totalVRFEquipCost
    end

    # This method was originally part of getHVACCOST but was split out because in some cases the information from the
    # materials_hvac sheet of the costing spreadsheet was required but not tho cost.
    # The method takes in:
    # name(String):  The name of a piece of equipment.  Is only used for error reporting and is not linked to anything
    #                else.
    # materialLookup(String):  The material type used to search hte 'Material' column of the materials_hvac sheet of the
    #                          costing spreadsheet.
    # materialSize(float):  The size of the equipment in whichever units are required when searching the 'Size' column of
    #                       the costing spreadsheet.
    # exactMatch(true/false):  A flag to indicate if the hvac equipment must match the size provided exactly or if the
    #                          size is a minimum equipment size.
    #
    # The method returns a hash with the following composition:
    # {
    # name(string):  Same as above.
    # hvac_material(hash):  The costing spreadsheet information for the hvac equipment being searched for.
    # multiplier(float):  Default is 1.  Will be higher if exactMatch is false, and no materialLookup could be found with
    #                     a large enough materialSize in the costing spreadsheet. In this case, it is assumed that several
    #                     pieced of equipment defined by hvact_material are used to satisfy the required materialSize.
    #                     The multiplier defines the number of hvac_material required to meet the materialSize
    # }
    def getHVACMultiSizeDBInfo(name:, materialLookup:, materialCap:, materialCon:)
      multiplier = 1.0
      numConLoops = 1.0
      # Get the materials_hvac sheet info from the costing spreadsheet
      materials_hvac = @costing_database.materials_hvac_by_material(materialLookup)
      # Find material that meet the materialCon requirement
      hvac_material_con_info = materials_hvac.select {|data|
        data['Fuel'].to_f >= materialCon
      }
      hvac_material = []
      unless hvac_material_con_info.empty?
        # If the materialCon criteria check if any of the selected material meet the mateterialCap criteria
        hvac_material_cap_info = hvac_material_con_info.select {|data| data['Size'] >= materialCap}
        if hvac_material_cap_info.nil? || hvac_material_cap_info.empty?
          # If none do then select the material with the largest capacity that met the materialCon criteria
          hvac_material << hvac_material_con_info.max_by {|data| data['Size']}
          con_per_loop = hvac_material[0]['Fuel'].to_f
        else
          # If something met both the materialCon and materialCap then return a hash containing the material and other
          # information and we are done.
          hvac_material = hvac_material_cap_info.min_by {|data| data['Size']}
          ret_hash = {
            name: name,
            hvac_material: hvac_material,
            multiplier: 1
          }
          return ret_hash
        end
      end
      if hvac_material.empty?
        # If no equipment met the materialCon criteria then find all with the material type we want
        hvac_material_info = materials_hvac
        # If you cannot find even the material type then something has gone very wrong.  Stop everything and tell the user.
        raise "HVAC material error! Could not find next largest size for #{name} in the materials_hvac sheet of the costing spreadsheet of #{materialLookup} type." if hvac_material_info.empty?
        # Find the equipment with the largest 'Fuel' (this is what defines the materialCon options for this material type)
        hvac_material = hvac_material_info.max_by{|data| data['Fuel'].to_f}
        # Find the number of pieces of equipment will be needed to meet the materialCon requirement
        (((materialCon.to_f) % (hvac_material['Fuel'].to_f)).round(3) > 0.0) ? numConLoops = ((materialCon.to_f/(hvac_material['Fuel'].to_f)).to_i + 1).to_f.round(0) : numConLoops = (materialCon.to_f/(hvac_material['Fuel'].to_f)).round(0)
        # Revise the materialCon requirement now that several pieces of equipment are being used
        con_per_loop = materialCon / numConLoops
        # Find all the appropriate equipment in the costing spreadsheet that meet the revised materialCon requirement
        hvac_material = hvac_material_info.select{|data| data['Fuel'].to_f >= con_per_loop}
      end

      # Now that we have some equipment that meet the required materialCon requirement revise the materialCap requirement
      # in case multiple pieces of equipment were to meet the materialCon requirement.
      reqMatSize = materialCap/numConLoops
      # Of the equipment that met the (modified or original) materialCan requirement select the equipment the meets the
      # (modified or original) capacity requirement.
      material_cap = hvac_material.select{|data| data['Size'] >= reqMatSize}
      if material_cap.empty?
        # If none of the selected materials meet the materialCap requirement find the one with the largest capacity
        largestMat = hvac_material.max_by{|data| data['Size']}
        maxAvailCap = largestMat['Size']
        # Find out how many are required to meet the materialCap requirement
        (reqMatSize%maxAvailCap).to_f.round(3) > 0 ? numCapLoops = (((reqMatSize/maxAvailCap).to_i) + 1).to_f.round(0) : numCapLoops = (reqMatSize/maxAvailCap).to_f.round(0)
        # Calculate how many pieces of equipment are now required to meet both the materialCon and materialCap
        # requirements
        totLoops = numConLoops*numCapLoops
        # Revise the materialCap and materialCon requirements to reflect that even more pieces of equipment will be used
        # to meet both requirements
        modMatCap = (materialCap / totLoops).to_f
        modMatCon = (materialCon / totLoops).to_f
        # Search for equipment that meet both the modMatCap and modMatCon criteria
        hvac_material_info = materials_hvac
        material_cap = hvac_material_info.select{|data| (data['Size'] >= modMatCap) && (data['Fuel'].to_f >= modMatCon)}
        if material_cap.empty?
          # It should have gotten something.  If it didn't then select the one with largest capacity and use that.
          ret_mat = largestMat
        else
          # Find the equipment with the smallest capacity that meets the requirement
          ret_mat = material_cap.min_by{|data| data['Size']}
        end
      else
        # If something now meets the materialCon and materialCap requirement select the one with the smallest capacity.
        totLoops = numConLoops
        ret_mat = material_cap.min_by{|data| data['Size']}
      end
      # If multiple branch distributors are required check if the last one can be smaller than the others and return that
      # in addition to the other branch distributors.
      if totLoops.round(0) > 1.0
        # Check check the remaining size requirements for the last branch distributor
        (materialCon - (totLoops - 1.0)*(ret_mat['Fuel'].to_f)) > 0 ? redCon = (materialCon - (totLoops - 1.0)*(ret_mat['Fuel'].to_f)) : redCon = 0.0
        (materialCap - (totLoops - 1.0)*(ret_mat['Size'])) > 0 ? redCap = (materialCap - (totLoops - 1.0)*(ret_mat['Size'])) : redCap = 0.0
        # If either are greater than zero (as should be the case) then look for equipment that can meet the remaining
        # connection or capacity requipments.
        if (redCon > 0) || (redCap > 0)
          # Find material that meet the remaining connection and capacity requirements.
          hvac_material_red = materials_hvac.select {|data|
            data['Fuel'].to_f >= redCon && data['Size'] >= redCap
          }
          if hvac_material_red.size == 0
            # If no equipment could be found which meet the remaining connection and capacity requirements then return
            # the the number and type of equipment without adjust for a smaller final piece of equipment.
            red_ret_hash = nil
          else
            # If equipment could be found then select the one with the minimum number of connections.
            red_ret = hvac_material_red.min_by{|data| data['Fuel'].to_f}
            min_hvac_sel = hvac_material_red.select{|data| data['Fuel'].to_f == red_ret['Fuel'].to_f}
            # If more than one piece of equipment can meet the minimum connection requirement then select the one with the
            # minimum capacity requirement.
            if min_hvac_sel.size > 1
              red_ret = min_hvac_sel.min_by{|data| data['Size']}
            end
            red_ret_hash = {
              red_ret_hash: red_ret,
              numCon: redCon,
              numCap: redCap
            }
          end
        end
      end
      # If multiple pieces of equipment are required to meet the connection and capacity requirements check if a smaller
      # piece of equipment was found to get the final remaining requirements.  If one is found then adjust the multiplier
      # for the main equipment to be reduced by one and return the smaller remaining piece of equipment.
      red_ret_hash.nil? ? retLoops = totLoops : retLoops = totLoops - 1.0
      # Create a hash with the results and return it.
      ret_hash = {
        name: name,
        hvac_material: ret_mat,
        multiplier: retLoops
      }
      return ret_hash, red_ret_hash
    end

    # This method is for the calculation of VSD chiller cost
    def vsd_chiller_cost(primaryCap:)
      # Gather a list of VSD chillers that exist in the costing spreadsheet
      vsd_chiller_sizes = @costing_database.materials_hvac_by_material('ChillerElectricEIR_VSDCentrifugalWaterChiller').map { |data| data['Size'] }

      # Look for a VSD in the list of VSDs that has the closest size, and calculate its cost
      vsd_chiller_closet_to_current_kw = vsd_chiller_sizes.sort_by { |item| (primaryCap-item).abs }.first(1)
      quantity_chiller_electric_eir = 1.0
      search_chiller_electric_eir = {
          row_id_1: 'ChillerElectricEIR_VSDCentrifugalWaterChiller',
          row_id_2: vsd_chiller_closet_to_current_kw[0].to_s
      }
      sheet_name = 'materials_hvac'
      column_1 = 'Material'
      column_2 = 'Size'
      tags = ['heating_and_cooling','plant_equipment','chiller']
      thisChillerCost = assembly_cost(cost_info:search_chiller_electric_eir,
                                      sheet_name:sheet_name,
                                      column_1:column_1,
                                      column_2:column_2,
                                      quantity:quantity_chiller_electric_eir,
                                      tags: tags)
      # puts "thisVSDChillerCost is #{thisChillerCost}"
      return thisChillerCost
    end
  end
end
