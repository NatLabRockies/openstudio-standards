module OpenstudioStandards
  module QAQC
    # Compare selected explicit HVAC size and operating limits.
    # @note This is an input-consistency screen, not a standards requirement.
    #   Autosized or unspecified values and equipment types outside this screen are not resolved.
    # @param category [String] reporting category
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] result or metadata
    def self.check_hvac_hard_sized_inputs(category, name_only: false)
      controls_check(__method__, 'HVAC Hard-Sized Input Consistency', category,
                     'Review selected explicit plant, pump, fan, chiller, boiler, and coil flow, capacity, and operating limits.', name_only) do |result|
        @model.getPlantLoops.sort.each do |loop|
          hvac_input_limits(result, loop, :minimumLoopFlowRate, :maximumLoopFlowRate, 'plant loop flow')
          hvac_input_limits(result, loop, :minimumLoopTemperature, :maximumLoopTemperature, 'plant loop temperature')
        end
        @model.getPumpVariableSpeeds.sort.each do |pump|
          hvac_input_limits(result, pump, :minimumFlowRate, :ratedFlowRate, 'pump flow')
        end
        @model.getFanVariableVolumes.sort.each do |fan|
          next unless fan.fanPowerMinimumFlowRateInputMethod == 'FixedFlowRate'

          hvac_input_limits(result, fan, :fanPowerMinimumAirFlowRate, :maximumFlowRate, 'fan flow')
        end
        (@model.getChillerElectricEIRs + @model.getBoilerHotWaters).sort.each do |equipment|
          hvac_input_limits(result, equipment, :minimumPartLoadRatio, :maximumPartLoadRatio, 'part-load ratio')
        end
        capacities = [
          [@model.getChillerElectricEIRs, :referenceCapacity],
          [@model.getBoilerHotWaters, :nominalCapacity],
          [@model.getCoilHeatingElectrics, :nominalCapacity],
          [@model.getCoilCoolingDXSingleSpeeds, :ratedTotalCoolingCapacity]
        ]
        capacities.each do |objects, property|
          objects.sort.each do |equipment|
            value = hvac_input_number(equipment.public_send(property))
            if value.nil?
              controls_flag(result, equipment, :info, 'The equipment capacity is autosized or unspecified; its explicit value was not assessed.',
                            fix: 'Review the resulting capacity after sizing and confirm that it matches the intended equipment design.')
            elsif !value.finite? || value <= 0
              controls_flag(result, equipment, :warning, "The explicit #{property} is not positive and finite.",
                            actual: value.finite? ? value : value.to_s,
                            fix: 'Correct the equipment capacity using the intended design data, or document that zero capacity intentionally disables the equipment.')
            end
          end
        end
      end
    end

    # @api private
    def self.hvac_input_number(value)
      return value if value.is_a?(Numeric)
      return value.get if value.respond_to?(:is_initialized) && value.is_initialized

      nil
    end
    private_class_method :hvac_input_number

    # @api private
    def self.hvac_input_limits(result, object, lower_property, upper_property, label)
      lower = hvac_input_number(object.public_send(lower_property))
      upper = hvac_input_number(object.public_send(upper_property))
      if lower.nil? || upper.nil?
        controls_flag(result, object, :info, "The #{label} limits cannot both be compared before sizing.",
                      fix: 'Review the autosized or unspecified limits after sizing and confirm that the minimum does not exceed the maximum.')
      elsif !lower.finite? || !upper.finite? || lower > upper
        controls_flag(result, object, :error, "The #{label} minimum and maximum are nonfinite or in reversed order.",
                      actual: lower.finite? ? lower : lower.to_s, expected: upper.finite? ? upper : upper.to_s,
                      fix: 'Correct the explicit minimum and maximum values using the intended equipment and system design.')
      end
    end
    private_class_method :hvac_input_limits
  end
end
