class NECB2011
  ##
  # Adds MURB OA ventilation systems, as well as heating/cooling systems.
  #
  # @author: denis@rd2.ca
  #
  # @param model [OpenStudio::Model::Model] a model
  # @param oa [String] "one_sys_per_dwelling_unit" or "one_sys_per_bldg"
  # @param afuel [String] AHU heating fuel (e.g. "electric", "gas", "hot water")
  # @param zfuel [String] terminal heating fuel (e.g. "electric", "hot water")
  # @param hwloop [OpenStudio::Model::PlantLoop] space-heating hot water loop
  # @param cwloop [OpenStudio::Model::PlantLoop] space-cooling chilled water loop
  # @param hp [Boolean] true if PTHP (else PTAC)
  # @param exh [Boolean] whether to apply heat recovery on toxic exhaust air
  #
  # @return [Boolean] true if successful (false if fail)
  def add_murb_hvac(model: nil,
                    oa: "one_sys_per_bldg",
                    afuel: "electric",
                    zfuel: "electric",
                    hwloop: nil,
                    cwloop: nil,
                    hp: false,
                    exh: false)

    return false unless model.is_a?(OpenStudio::Model::Model)

    # Temporary.
    hdd = @hdd18
    # hdd = 4000

    # HDD18 > 5000:
    #   - require HRV if insuite ventilation
    #   - all OA requirements served by HRV
    #   - no OA supply for PTHP or PTAC
    #
    # Warmer locations than HDD18 5000:
    #   - all OA requirements served by PTHP or PTAC
    # if hdd < 5000
    #   oaCLG = q
    #   pthp.setOutdoorAirFlowRateDuringCoolingOperation(0.0)
    #   pthp.setOutdoorAirFlowRateDuringHeatingOperation(0.0)
    #   pthp.setOutdoorAirFlowRateWhenNoCoolingorHeatingisNeeded(0.0)
    # else
    # end

    on  = model.alwaysOnDiscreteSchedule
    off = model.alwaysOffDiscreteSchedule
    oa  = oa.respond_to?(:to_sym) ? oa.to_s.downcase : "one_sys_per_bldg"
    oa  = "one_sys_per_dwelling_unit" unless oa == "one_sys_per_bldg"
    hp  = false unless  hp == true
    exh = false unless exh == true

    # eff = @hdd18 < 5000 ? 0.0 : 0.65
    # ctl = @hdd18 < 5000 ? "None" :
    # ctl = "None"
    # eff = 0.0

    # Temporary, for testing.
    oa = "one_sys_per_dwelling_unit"

    afuel = afuel.respond_to?(:to_sym) ? afuel.to_s.downcase : "electric"
    zfuel = zfuel.respond_to?(:to_sym) ? zfuel.to_s.downcase : "electric"
    zfuel = "electric" unless zfuel.include?("water")
    zfuel = "electric" unless hwloop.is_a?(OpenStudio::Model::PlantLoop)

    afuel = case afuel
            when afuel.include?("water") then "water"
            when afuel.include?("gas")   then "gas"
            else                              "electric"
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

    jEXH = jEXH.empty? ? 0.0 : OpenStudio.convert(jEXH.get, "cfm", "m^3/s").get
    wEXH = wEXH.empty? ? 0.0 : OpenStudio.convert(wEXH.get, "cfm", "m^3/s").get

    other = model.getSpaces.select { |space| other?(space) }
    units = model.getSpaces.select { |space| dwelling?(space) }
    return false if units.empty?

    # Initialize central air loop, if either:
    #   - user-requested single central rooftop AHU
    #   - one or more common/ancillary spaces
    airloop = nil

    if oa == "one_sys_per_bldg" || other.any?
      # airloop = OpenStudio::Model::AirLoopHVAC.new(model)
      # sizing  = airloop.sizingSystem
      # airloop.setName("MURB central AHU")
    end

    # BTAP: 1x thermal zone per dwelling unit space.
    units.each do |unit|
      m2   = unit.floorArea
      zone = unit.thermalZone
      next if zone.empty?

      zone = zone.get
      zID  = zone.nameString
      # zone.setUseIdealAirLoads(false)

      # Fetch:
      #   - OA supply rates
      #   - kitchen hood EXH rates
      #   - clothes dryer EXH rates
      spec = unit.designSpecificationOutdoorAir
      next if spec.empty?

      # Dwelling-specific OA rates (m3/s).
      spec = spec.get
      qOA  = spec.outdoorAirFlowRate
      next unless qOA > 0

      # Kitchen hood and clothes dryer EXH rates.
      note = spec.additionalProperties
      qHOD = note.getFeatureAsDouble("HOOD EXH cfm")
      qDRY = note.getFeatureAsDouble("DRYER EXH cfm")
      qHOD = qHOD.empty? ? 0 : OpenStudio.convert(qHOD.get, "cfm", "m^3/s").get
      qDRY = qDRY.empty? ? 0 : OpenStudio.convert(qDRY.get, "cfm", "m^3/s").get

      # Add separate exhaust fan (kitchen hood + clothes dryer).
      exh = OpenStudio::Model::FanZoneExhaust.new(model)
      exh.setName("#{zID} Exhaust")
      exh.addToThermalZone(zone)
      exh.setAvailabilitySchedule(on)
      exh.setPressureRise(25.0)
      exh.setMaximumFlowRate(qHOD + qDRY)

      # If HDD < 5000, add simple air exchanger (with heating coil). If colder,
      # add HRV, e.g.:
      #   65% (NZERTF Venmar AVS HRV EKO 1.5), see NIST:
      #   nvlpubs.nist.gov/nistpubs/SpecialPublications/NIST.SP.1182.pdf
      unless hdd < 5000
        # fan = OpenStudio::Model::FanOnOff.new(model, on)
        # fan.setName("#{zID} air exchanger fan")
        # fan.setPressureRise(100.0)
        # fan.setMaximumFlowRate(qOA)
        #
        # hCOIL = OpenStudio::Model::CoilHeatingElectric.new(model, on)
        # hCOIL.setName("#{zID} air exchanger electric HTG coil")
        #
        # v = OpenStudio::Model::ZoneHVACUnitVentilator.new(model, fan)
        # v.setName("#{zID} air exchanger")
        # v.addToThermalZone(zone)
        # v.setOutdoorAirControlType("FixedAmount")
        # v.setMinimumOutdoorAirSchedule(on)
        # v.setMaximumSupplyAirFlowRate(qOA)
        # v.setMinimumOutdoorAirFlowRate(qOA)
        # v.setMaximumOutdoorAirFlowRate(qOA)
        # v.setSupplyAirFanOperatingModeSchedule(on)
        # v.setMaximumOutdoorAirFractionorTemperatureSchedule(on)
        # v.setHeatingCoil(hCOIL)
      # else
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
        hx.setLatentEffectivenessat100CoolingAirFlow(0.0)
        hx.setLatentEffectivenessat100HeatingAirFlow(0.0)
        hx.setSensibleEffectivenessat100CoolingAirFlow(0.65)
        hx.setSensibleEffectivenessat100HeatingAirFlow(0.65)
        hx.setEconomizerLockout(true)
        hx.setFrostControlType("ExhaustAirRecirculation")
        hx.setThresholdTemperature(-5.0)
        hx.setInitialDefrostTimeFraction(0.21875)
        hx.setRateofDefrostTimeFractionIncrease(0.004261)
        # hx.setNominalElectricPower(16.0) # ?

        # if eff.round == 0
        #   hCOIL = OpenStudio::Model::CoilHeatingElectric.new(model, on)
        #   hCOIL.setName("#{zID} air exchanger electric HTG coil")
        # end
      end

      # Add in-suite PTHP or PTAC. Reset Pa - not 640 for terminal units!
      if hp
        sFAN = OpenStudio::Model::FanOnOff.new(model, on)
        sFAN.setName("#{zID} PTHP Fan")
        sFAN.setPressureRise(100.0)

        cCOIL = add_onespeed_DX_coil(model, on)
        hCOIL = add_onespeed_htg_DX_coil(model, on)
        sCOIL = add_onespeed_htg_DX_coil(model, off)
        cCOIL.setName("#{zID} PTHP DX Cooling Coil")
        hCOIL.setName("#{zID} PTHP DX Heating Coil")
        sCOIL.setName("#{zID} PTHP Backup Heating Coil")

        pthp = OpenStudio::Model::ZoneHVACPackagedTerminalHeatPump.new(
                 model, on, sFAN, hCOIL, cCOIL, sCOIL)

        pthp.setName("#{zID} PTHP")
        pthp.addToThermalZone(zone)
        pthp.setMinimumOutdoorDryBulbTemperatureforCompressorOperation(-10.0)

        if hdd < 5000
          pthp.setOutdoorAirFlowRateDuringCoolingOperation(qOA)
          pthp.setOutdoorAirFlowRateDuringHeatingOperation(qOA)
          pthp.setOutdoorAirFlowRateWhenNoCoolingorHeatingisNeeded(qOA)
        else
          pthp.setOutdoorAirFlowRateDuringCoolingOperation(0.0)
          pthp.setOutdoorAirFlowRateDuringHeatingOperation(0.0)
          pthp.setOutdoorAirFlowRateWhenNoCoolingorHeatingisNeeded(0.0)
        end
      else
        ptac = add_ptac_dx_cooling(model, zone, true)
        ptac.setName("#{zID} PTAP")
        ptac.supplyAirFan.to_FanOnOff.get.setPressureRise(100.0)

        if hdd < 5000
          ptac.setSupplyAirFlowRateWhenNoCoolingorHeatingisNeeded(qOA)
          ptac.setOutdoorAirFlowRateDuringCoolingOperation(qOA)
          ptac.setOutdoorAirFlowRateDuringHeatingOperation(qOA)
          ptac.setOutdoorAirFlowRateWhenNoCoolingorHeatingisNeeded(qOA)
        else
          ptac.setSupplyAirFlowRateWhenNoCoolingorHeatingisNeeded(0.0)
          ptac.setOutdoorAirFlowRateDuringCoolingOperation(0.0)
          ptac.setOutdoorAirFlowRateDuringHeatingOperation(0.0)
          ptac.setOutdoorAirFlowRateWhenNoCoolingorHeatingisNeeded(0.0)
        end
      end

      add_zone_baseboards(baseboard_type: zfuel, hw_loop: hwloop, zone: zone)
    end

    # All ancillary spaces: 1x central DOAS AHU/ERV + PTACs.
    other.each do |space|
    end

    true
  end
end
