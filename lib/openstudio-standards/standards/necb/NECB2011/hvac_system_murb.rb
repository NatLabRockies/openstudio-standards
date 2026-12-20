class NECB2011
  ##
  # Adds MURB OA ventilation systems, as well as heating/cooling systems.
  #
  # @author: denis@rd2.ca
  #
  # @param model [OpenStudio::Model::Model] a model
  # @param oa [String] "one_sys_per_dwelling_unit" or "one_sys_per_bldg"
  # @param fuel [String] heating fuel (e.g. "electric", "gas", "hot water")
  # @param hp [Boolean] true if PTHP (else PTAC)
  # @param exh [Boolean] whether to apply heat recovery on toxic exhaust air
  #
  # @return [Boolean] true if successful (false if fail)
  def add_murb_hvac(model: nil,
                    oa: "one_sys_per_bldg",
                    fuel: "electric",
                    hp: false,
                    exh: false)

    # A) INSUITE dwelling HVAC (i.e. "one_sys_per_dwelling_unit"):
    #   - dwellings:
    #     - NBC 2025 9.32 OA/EXH rates
    #     - all cooling/heating via PTHP/PTAC with baseboards
    #     - if HDD18 > 5000:
    #       - OA supplied by HRV (100 Pa) - no OA supply by PTHP/PTAC
    #       - HRV recirculation defrost - no HRV preheat coils
    #     - warmer locations than HDD18 5000:
    #       - no HRV - dwelling OA supplied by PTHP/PTAC
    #       - PTHP/PTAC inherit 3 kW supplementary heating coil

    # B) CENTRAL AHU (i.e. "one_sys_per_bldg"):
    #   - 100% OA rooftop ~DOAS with ERV (640 Pa):
    #     - precondition cooling:
    #       - DX HP
    #       - chiller
    #     - precondition heating:
    #       - DX HP: supplementary electric-resistance or gas heating
    #       - chiller: electric-resistance or gas heating
    #   - dwellings:
    #     - OA supply either ducted or via pressurized corridor
    #     - OA rate option set by user:
    #       - ANSI/ASHRAE 2016 62.1
    #       - ANSI/ASHRAE 2016 62.2
    #       - NBC 2025 9.32
    #     - zone/terminal heating/cooling: PTHP/PTAC + baseboards

    # Ancillary spaces:
    #   - see option B) CENTRAL AHU
    #   - PTHP/PTAC (100 Pa) + baseboards

    # Baseboards: electric resistance, or gas-fueled HW/boiler loop
    return false unless model.is_a?(OpenStudio::Model::Model)

    # oa  = "one_sys_per_dwelling_unit" # for testing
    hdd = @hdd18
    # hdd = 4000 # for testing

    on  = model.alwaysOnDiscreteSchedule
    off = model.alwaysOffDiscreteSchedule
    oa  = oa.respond_to?(:to_sym) ? oa.to_s.downcase : "one_sys_per_bldg"
    oa  = "one_sys_per_dwelling_unit" unless oa == "one_sys_per_bldg"
    hp  = false unless  hp == true
    exh = false unless exh == true

    fuel = fuel.respond_to?(:to_sym) ? fuel.to_s.downcase : "electric"
    fuel = "gas" unless fuel.include?("electric")

    # Initialize fuel_type_set if not already set.
    set = @fuel_type_set

    if set.nil?
      fuel = 'NaturalGas'
      data = @standards_data
      set  = SystemFuels.new
      set.set_defaults(standards_data: data, primary_heating_fuel: fuel)
    end

    unless fuel == "electric"
      fuel = "gas"
      @hw_loop = OpenStudio::Model::PlantLoop.new(model)
      @hw_loop.setName("MURB Heating Hot Water Loop")
      setup_hw_loop_with_components(model, @hw_loop, fuel, fuel, on)
    end

    # Fetch building roof height (for rooftop AHU) + common area exhaust rates.
    bldg = model.getBuilding
    note = bldg.additionalProperties
    hght = note.getFeatureAsDouble("roof_height")
    jEXH = note.getFeatureAsDouble("Janitor closet EXH cfm")
    wEXH = note.getFeatureAsDouble("Waste collection EXH cfm")

    if hght.empty?
      res  = find_highest_roof_centre(model)
      hght = res[:roof_centroid][2]
      note.setFeature("roof_height", hght)
    else
      hght = hght.get
    end

    jEXH = jEXH.empty? ? 0 : OpenStudio.convert(jEXH.get, "cfm", "m^3/s").get
    wEXH = wEXH.empty? ? 0 : OpenStudio.convert(wEXH.get, "cfm", "m^3/s").get

    other = model.getSpaces.select { |space| other?(space) }
    units = model.getSpaces.select { |space| dwelling?(space) }
    return false if units.empty?

    # If insuite dwelling HVAC, set HRV/PTAC/PTHP parameters:
    sch = hdd < 5000 ?  on : off  # PTAC/PTHP supplementary HTG coil schedule
    cap = hdd < 5000 ?   3 : 0    # HRV post HX heating coil (kW)
    eff = hdd < 5000 ?   0 : 0.65 # insuite HRV HX efficiency

    # Initialize central air loop, if either:
    #   - user-requested single central rooftop AHU
    #   - one or more common/ancillary spaces
    airloop = nil
    ahuOA   = 0

    if oa == "one_sys_per_bldg" || other.any?
      if fuel == "electricity"
        ahuHcoil = OpenStudio::Model::CoilHeatingElectric.new(model, on)
      else
        ahuHcoil = OpenStudio::Model::CoilHeatingGas.new(model, on)
      end

      ahuHcoil.setName("MURB central AHU preheating coil")
      ahuCcoil = add_onespeed_DX_coil(model, on)
      ahuCcoil.setName("MURB central AHU precooling coil")

      hx = OpenStudio::Model::HeatExchangerAirToAirSensibleAndLatent.new(model)
      hx.setName("MURB Central AHU HX")
      hx.setHeatExchangerType("Rotary")
      hx.setSensibleEffectivenessat100HeatingAirFlow(0.5)
      hx.setLatentEffectivenessat100HeatingAirFlow(0.5)
      hx.setSensibleEffectivenessat100CoolingAirFlow(0.5)
      hx.setLatentEffectivenessat100CoolingAirFlow(0.5)
      hx.setSupplyAirOutletTemperatureControl(true)
      hx.setFrostControlType("ExhaustOnly")

      oaCTL = OpenStudio::Model::ControllerOutdoorAir.new(model)
      oaCTL.setName("MURB Central AHU OA Controller")
      oaCTL.setMinimumFractionofOutdoorAirSchedule(on)
      oaCTL.setMaximumFractionofOutdoorAirSchedule(on)
      oaCTL.setEconomizerControlType("NoEconomizer")

      airloop = OpenStudio::Model::AirLoopHVAC.new(model)
      airloop.setName("MURB Central AHU Loop")

      sizing = airloop.sizingSystem
      sizing.setName("MURB Central AHU Loop Sizing System")
      sizing.setAllOutdoorAirinCooling(true)
      sizing.setAllOutdoorAirinHeating(true)
      sizing.setTypeofLoadtoSizeOn("VentilationRequirement")

      oaSYS = OpenStudio::Model::AirLoopHVACOutdoorAirSystem.new(model, oaCTL)
      oaSYS.setName("MURB Central AHU OA System")
      oaSYS.addToNode(airloop.supplyOutletNode)

      oaNODE = oaSYS.outboardOANode.get
      hx.addToNode(oaNODE)
      hxOUT = hx.primaryAirOutletModelObject.get.to_Node.get
      hxSCH = OpenStudio::Model::ScheduleRuleset.new(model, 18.0)
      hxSCH.setName("MURB Central AHU HX Outlet TdegC")
      hxSPM = OpenStudio::Model::SetpointManagerScheduled.new(model, hxSCH)
      hxSPM.setControlVariable("Temperature")
      hxSPM.addToNode(hxOUT)

      ahuCcoil.addToNode(oaNODE)
      ahuHcoil.addToNode(oaNODE)
      ccoilOUT = ahuCcoil.outletModelObject.get.to_Node.get
      hcoilOUT = ahuHcoil.outletModelObject.get.to_Node.get

      cSCH = OpenStudio::Model::ScheduleRuleset.new(model, 21)
      cSPM = OpenStudio::Model::SetpointManagerScheduled.new(model, cSCH)
      cSPM.addToNode(ccoilOUT)
      cSCH.setName("MURB Central AHU Precool TdegC")
      cSPM.setName("MURB Central AHU Precool SPM")

      hSCH = OpenStudio::Model::ScheduleRuleset.new(model, 12)
      hSPM = OpenStudio::Model::SetpointManagerScheduled.new(model, hSCH)
      hSPM.addToNode(hcoilOUT)
      hSCH.setName("MURB Central AHU Preheat TdegC")
      hSPM.setName("MURB Central AHU Preheat SPM")

      ahuFan = OpenStudio::Model::FanConstantVolume.new(model, on)
      ahuFan.setName("MURB Central AHU Supply Fan")
      ahuFan.setPressureRise(640)
      ahuFan.addToNode(airloop.supplyOutletNode)
    end

    # BTAP: 1x thermal zone per dwelling unit space.
    units.each do |unit|
      m2   = unit.floorArea
      zone = unit.thermalZone
      next if zone.empty?

      zone = zone.get
      zID  = zone.nameString

      # Fetch:
      #   - OA supply rates
      #   - kitchen hood EXH rates
      #   - clothes dryer EXH rates
      spec = unit.designSpecificationOutdoorAir
      next if spec.empty?

      # Dwelling-specific OA rates (m3/s).
      spec = spec.get
      qOA  = spec.outdoorAirFlowRate
      q    = hdd < 5000 ? qOA : 0

      # Kitchen hood and clothes dryer EXH rates.
      note = spec.additionalProperties
      qHOD = note.getFeatureAsDouble("HOOD EXH cfm")
      qDRY = note.getFeatureAsDouble("DRYER EXH cfm")
      qHOD = qHOD.empty? ? 0 : OpenStudio.convert(qHOD.get, "cfm", "m^3/s").get
      qDRY = qDRY.empty? ? 0 : OpenStudio.convert(qDRY.get, "cfm", "m^3/s").get
      next unless qOA > qHOD + qDRY

      # Add separate exhaust fan (kitchen hood + clothes dryer).
      if (qHOD + qDRY).round(4) > 0
        exh = OpenStudio::Model::FanZoneExhaust.new(model)
        exh.setName("#{zID} Exhaust")
        exh.addToThermalZone(zone)
        exh.setAvailabilitySchedule(on)
        exh.setPressureRise(25.0)
        exh.setMaximumFlowRate(qHOD + qDRY)
      end

      if oa == "one_sys_per_bldg"
        ahuOA   += qOA
        diffuser = OpenStudio::Model::AirTerminalSingleDuctUncontrolled.new(model, on)
        diffuser.setName("#{zID} Diffuser")
        airloop.addBranchForZone(zone, diffuser.to_StraightComponent)
      else
        # Add insuite HRV. If HDD < 5000, set HRV HX efficiencies to 0% - a
        # proxy for a simpler air ventilator with backup heating coil (no HX).
        #
        # If colder, add HRV 65% (NZERTF Venmar AVS HRV EKO 1.5):
        #   nvlpubs.nist.gov/nistpubs/SpecialPublications/NIST.SP.1182.pdf

        # Set HRV controller.
        ctl = OpenStudio::Model::ZoneHVACEnergyRecoveryVentilatorController.new(model)
        ctl.setTemperatureHighLimit(19.0)
        ctl.setTemperatureLowLimit(14.0)
        ctl.setDewpointTemperatureLimit(15.55)

        hrv = OpenStudio::Model::ZoneHVACEnergyRecoveryVentilator.new(model)
        hrv.setName("#{zID} HRV")
        hrv.addToThermalZone(zone)
        hrv.setSupplyAirFlowRate(qOA)
        hrv.setExhaustAirFlowRate(qOA - qHOD - qDRY)
        hrv.setVentilationRateperUnitFloorArea(0)
        hrv.setVentilationRateperOccupant(0)
        hrv.setController(ctl)

        hx = hrv.heatExchanger.to_HeatExchangerAirToAirSensibleAndLatent.get
        sF = hrv.supplyAirFan.to_FanOnOff.get
        eF = hrv.exhaustAirFan.to_FanOnOff.get
        hx.setName("#{zID} HX")
        sF.setName("#{zID} HRV Supply Fan")
        eF.setName("#{zID} HRV Exhaust Fan")
        sF.setPressureRise(50.0)
        eF.setPressureRise(50.0)
        sF.setMaximumFlowRate(qOA)
        eF.setMaximumFlowRate(qOA - qHOD - qDRY)

        hx.setSupplyAirOutletTemperatureControl(false)
        hx.setHeatExchangerType("Plate")
        hx.setLatentEffectivenessat100CoolingAirFlow(0)
        hx.setLatentEffectivenessat100HeatingAirFlow(0)
        hx.setSensibleEffectivenessat100CoolingAirFlow(eff)
        hx.setSensibleEffectivenessat100HeatingAirFlow(eff)
        hx.setEconomizerLockout(true)
        hx.setFrostControlType("ExhaustAirRecirculation")
        hx.setThresholdTemperature(-5.0)
        hx.setInitialDefrostTimeFraction(0.21875)
        hx.setRateofDefrostTimeFractionIncrease(0.004261)
        # hx.setNominalElectricPower(16.0) # ?
      end

      # Insuite PTHP/PTAC heating/cooling supply air fan.
      fan = OpenStudio::Model::FanOnOff.new(model, on)
      fan.setName("#{zID} PTAC/PTHP Fan")
      fan.setPressureRise(100.0) # not 640 Pa (see NECB 2025 8.4.5.18.6)

      cCOIL = add_onespeed_DX_coil(model, on)
      cCOIL.setName("#{zID} PTAC/PTHP DX Cooling Coil")

      # Add in-suite PTHP or PTAC.
      if hp
        hCOIL = add_onespeed_htg_DX_coil(model, on)
        hCOIL.setName("#{zID} PTHP DX Heating Coil")

        # if fuel == "electric"
          sCOIL = OpenStudio::Model::CoilHeatingElectric.new(model, sch)
          sCOIL.setNominalCapacity(cap)
          sCOIL.setName("#{zID} PTHP 3kW Backup Heating Coil")
        # else
        # end

        pthp = OpenStudio::Model::ZoneHVACPackagedTerminalHeatPump.new(
                 model, on, fAN, hCOIL, cCOIL, sCOIL)

        pthp.setName("#{zID} PTHP")
        pthp.addToThermalZone(zone)
        pthp.setMinimumOutdoorDryBulbTemperatureforCompressorOperation(-10.0)
        pthp.setOutdoorAirFlowRateDuringCoolingOperation(q)
        pthp.setOutdoorAirFlowRateDuringHeatingOperation(q)
        pthp.setOutdoorAirFlowRateWhenNoCoolingorHeatingisNeeded(q)
      else
        # if fuel == "electric"
          hCOIL = OpenStudio::Model::CoilHeatingElectric.new(model, sch)
          # hCOIL.setNominalCapacity(cap) # if set to 3 kW (rather than autosized),
                                        # this generates +900 (slightly?) unmet
                                        # hours, yet only a tiny hike in annual
                                        # energy use ...
        # else
          # hCoil.setRatedCapacity(cap)
        # end

        hCOIL.setName("#{zID} PTAC 3kW Backup Heating Coil")

        ptac = OpenStudio::Model::ZoneHVACPackagedTerminalAirConditioner.new(
                 model, on, fan, hCOIL, cCOIL)

        ptac.addToThermalZone(zone)
        ptac.setName("#{zID} PTAC")
        ptac.setSupplyAirFlowRateWhenNoCoolingorHeatingisNeeded(q)
        ptac.setOutdoorAirFlowRateWhenNoCoolingorHeatingisNeeded(q)
        ptac.setOutdoorAirFlowRateDuringCoolingOperation(q)
        ptac.setOutdoorAirFlowRateDuringHeatingOperation(q)
        ptac.setSupplyAirFanOperatingModeSchedule(sch)
      end

      add_zone_baseboards(zone: zone, baseboard_type: fuel, hw_loop: @hw_loop)
    end

    # All ancillary spaces: 1x central DOAS AHU/ERV + PTACs.
    other.each do |space|
      m2   = space.floorArea
      zone = space.thermalZone
      next if zone.empty?

      zone = zone.get
      zID  = zone.nameString

      spec = space.designSpecificationOutdoorAir
      next if spec.empty?

      spec = spec.get
      qOA  = spec.outdoorAirFlowperPerson * space.numberOfPeople
      qOA += spec.outdoorAirFlowperFloorArea * m2

      ahuOA   += qOA
      diffuser = OpenStudio::Model::AirTerminalSingleDuctUncontrolled.new(model, on)
      diffuser.setName("#{zID} Diffuser")
      airloop.addBranchForZone(zone, diffuser.to_StraightComponent)

      # Insuite PTHP/PTAC heating/cooling supply air fan.
      fan = OpenStudio::Model::FanOnOff.new(model, on)
      fan.setName("#{zID} PTAC/PTHP Fan")
      fan.setPressureRise(100.0) # not 640 Pa (see NECB 2025 8.4.5.18.6)

      cCOIL = add_onespeed_DX_coil(model, on)
      cCOIL.setName("#{zID} PTAC/PTHP DX Cooling Coil")

      # Add in-suite PTHP or PTAC.
      if hp
        hCOIL = add_onespeed_htg_DX_coil(model, on)
        hCOIL.setName("#{zID} PTHP DX Heating Coil")

        # if fuel == "electric"
          sCOIL = OpenStudio::Model::CoilHeatingElectric.new(model, sch)
          sCOIL.setNominalCapacity(cap)
          sCOIL.setName("#{zID} PTHP 3kW Backup Heating Coil")
        # else
        # end

        pthp = OpenStudio::Model::ZoneHVACPackagedTerminalHeatPump.new(
                 model, on, fan, hCOIL, cCOIL, sCOIL)

        pthp.setName("#{zID} PTHP")
        pthp.addToThermalZone(zone)
        pthp.setMinimumOutdoorDryBulbTemperatureforCompressorOperation(-10.0)
        pthp.setOutdoorAirFlowRateDuringCoolingOperation(0)
        pthp.setOutdoorAirFlowRateDuringHeatingOperation(0)
        pthp.setOutdoorAirFlowRateWhenNoCoolingorHeatingisNeeded(0)
      else
        # if fuel == "electric"
          hCOIL = OpenStudio::Model::CoilHeatingElectric.new(model, sch)
          # hCOIL.setNominalCapacity(cap) # if set to 3 kW (rather than autosized),
                                        # this generates +900 (slightly?) unmet
                                        # hours, yet only a tiny hike in annual
                                        # energy use ...
        # else
          # hCoil.setRatedCapacity(cap)
        # end

        hCOIL.setName("#{zID} PTAC 3kW Backup Heating Coil")

        ptac = OpenStudio::Model::ZoneHVACPackagedTerminalAirConditioner.new(
                 model, on, fan, hCOIL, cCOIL)

        ptac.addToThermalZone(zone)
        ptac.setName("#{zID} PTAC")
        ptac.setSupplyAirFlowRateWhenNoCoolingorHeatingisNeeded(0)
        ptac.setOutdoorAirFlowRateWhenNoCoolingorHeatingisNeeded(0)
        ptac.setOutdoorAirFlowRateDuringCoolingOperation(0)
        ptac.setOutdoorAirFlowRateDuringHeatingOperation(0)
        ptac.setSupplyAirFanOperatingModeSchedule(off)
      end

      add_zone_baseboards(zone: zone, baseboard_type: fuel, hw_loop: @hw_loop)
    end

    if airloop
      oaCTL.setMinimumOutdoorAirFlowRate(ahuOA)
      oaCTL.setMaximumOutdoorAirFlowRate(ahuOA)
    end

    true
  end
end
