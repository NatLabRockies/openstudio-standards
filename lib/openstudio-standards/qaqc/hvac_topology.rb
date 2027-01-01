module OpenstudioStandards
  module QAQC
    # Review zone and air-terminal connections without assuming every zone is conditioned.
    # @note This is an input-consistency screen, not a standards requirement. Equipment
    #   capacity and heating/cooling capability are not established by a connection.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_zone_hvac_connectivity(category, name_only: false)
      controls_check(__method__, 'Zone HVAC Connectivity', category,
                     'Review conditioned-zone service paths and disconnected zone equipment and air terminals.', name_only) do |result|
        @model.getThermalZones.sort.each do |zone|
          next if zone.thermostat.empty? || zone.useIdealAirLoads

          equipment = zone.equipment.reject { |item| item.iddObjectType.valueName == 'OS_Fan_ZoneExhaust' }
          if equipment.empty? && zone.airLoopHVACs.empty?
            controls_flag(result, zone, :warning, 'A zone with a thermostat has no identified conditioning equipment or serving air loop.',
                          fix: 'Connect the intended heating or cooling system, enable ideal loads when appropriate, or document that the zone is intentionally free-running.')
          elsif !zone.airLoopHVACs.empty? &&
                equipment.all? { |item| item.iddObjectType.valueName.match?(/\AOS_AirTerminal_.*(NoReheat|Uncontrolled)\z/) } &&
                zone.airLoopHVACs.all? { |loop| loop.supplyComponents.all? { |item| item.iddObjectType.valueName.match?(/\AOS_(Node|Connector_|Fan_)/) } }
            controls_flag(result, zone, :warning, 'The serving air loop and zone terminal have no identified heating or cooling equipment.',
                          fix: 'Connect the intended conditioning equipment, or document the intentional ventilation-only or free-running arrangement.')
          end
        end
        @model.getZoneHVACComponents.sort.each do |equipment|
          next if equipment.thermalZone.is_initialized || equipment.containingHVACComponent.is_initialized ||
                  equipment.containingZoneHVACComponent.is_initialized || equipment.airLoopHVAC.is_initialized

          controls_flag(result, equipment, :info, 'Zone HVAC equipment is not connected to a zone or a recognized parent system.',
                        fix: 'Assign the equipment to its intended zone or parent system, or remove it only if it is unused.')
        end
        @model.getHVACComponents.sort.each do |component|
          next unless component.iddObjectType.valueName.start_with?('OS_AirTerminal_')

          terminal = component.to_StraightComponent
          if terminal.empty?
            controls_flag(result, component, :info, 'This air-terminal connection type was not assessed.',
                          fix: 'Review the terminal connections and served zones using the documentation for this terminal type.')
          elsif terminal.get.inletModelObject.empty? || terminal.get.outletModelObject.empty? || terminal.get.airLoopHVAC.empty?
            controls_flag(result, component, :warning, 'An air terminal is missing an inlet, outlet, or serving air-loop connection.',
                          fix: 'Connect the terminal to the intended air loop and zone, or remove it only if the terminal is unused.')
          end
        end
        (@model.getCoilCoolingDXSingleSpeeds + @model.getCoilHeatingElectrics).sort.each do |coil|
          next if coil.airLoopHVAC.is_initialized || coil.containingHVACComponent.is_initialized ||
                  coil.containingZoneHVACComponent.is_initialized || coil.containingStraightComponent.is_initialized

          controls_flag(result, coil, :info, 'This air-side coil is not connected to an air loop or a recognized parent system.',
                        fix: 'Connect the coil to its intended air loop or packaged system, or remove it only if it is unused.')
        end
      end
    end

    # Review plant-loop circulation, setpoint control, and selected disconnected components.
    # @note This is an input-consistency screen, not a standards requirement. Detailed
    #   operation schemes, external controls, and uncommon component types are not assessed.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_plant_hvac_connectivity(category, name_only: false)
      controls_check(__method__, 'Plant HVAC Connectivity and Controls', category,
                     'Review plant circulation, supply and demand equipment, setpoint management, and selected disconnected water components.', name_only) do |result|
        @model.getPlantLoops.sort.each do |loop|
          supply = loop.supplyComponents
          demand = loop.demandComponents
          equipment = lambda do |components|
            components.reject do |component|
              component.iddObjectType.valueName.match?(/\AOS_(Node|Connector_|Pipe_|Pump_|HeaderedPumps_)/)
            end
          end
          supply_equipment = equipment.call(supply)
          demand_equipment = equipment.call(demand)
          if supply_equipment.empty? && !demand_equipment.empty?
            controls_flag(result, loop, :warning, 'The plant loop has demand equipment but no identified supply equipment.',
                          fix: 'Connect the intended heat source or sink to the supply side, or verify that the loop is intentionally incomplete.')
          elsif demand_equipment.empty? && !supply_equipment.empty?
            controls_flag(result, loop, :info, 'The plant loop has supply equipment but no identified demand equipment.',
                          fix: 'Connect the intended loads or document that the plant loop is intentionally unused or incomplete.')
          end
          if loop.sizingPlant.loopType == 'Cooling' && supply_equipment.any? { |component| component.to_BoilerHotWater.is_initialized }
            controls_flag(result, loop, :warning, 'A hot-water boiler is on the supply side of a plant loop sized as Cooling.',
                          fix: 'Review the boiler connection and plant sizing loop type; retain the arrangement only when the intended operation supports it.')
          end
          next if supply_equipment.empty? && demand_equipment.empty?

          pumps = (supply + demand).any? { |component| component.iddObjectType.valueName.match?(/\AOS_(Pump_|HeaderedPumps_)/) }
          unless pumps
            controls_flag(result, loop, :warning, 'No supported pump was found on the plant circulation path.',
                          fix: 'Add or connect the intended circulation pump, or verify the applicable plant-flow representation.')
          end
          if loop.loopTemperatureSetpointNode.setpointManagers.empty?
            controls_flag(result, loop, :info, 'The plant temperature setpoint node has no setpoint manager; external controls were not assessed.',
                          fix: 'Provide the intended plant temperature setpoint manager, or verify and document the external control that supplies the setpoint.')
          end
        end
        loads = @model.getCoilHeatingWaters + @model.getCoilCoolingWaters
        supplies = @model.getBoilerHotWaters + @model.getChillerElectricEIRs
        (loads + supplies).sort.each do |component|
          next if component.plantLoop.is_initialized

          controls_flag(result, component, :info, 'This water-side HVAC component is not connected to a plant loop.',
                        fix: 'Connect the component to the appropriate plant loop when it is used, or remove it only if it is unused.')
        end
      end
    end
  end
end
