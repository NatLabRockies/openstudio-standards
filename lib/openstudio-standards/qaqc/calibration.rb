# Module to apply QAQC checks to a model
module OpenstudioStandards
  module QAQC
    # @!group Calibration

    # Check the calibration against utility bills
    #
    # @note This check raises :error severity flags, since failing to meet ASHRAE Guideline 14
    #   NMBE/CVRMSE calibration tolerances means the model does not represent actual building performance.
    # @standards_reference ASHRAE Guideline 14-2014 defines monthly calibration tolerances of
    #   NMBE within ±5% and CV(RMSE) within 15% (not verified against a local copy of Guideline 14
    #   in this pass, since it is a measurement and verification guideline rather than an energy
    #   code and was not available in the referenced energy code document folder; the default
    #   thresholds here, max_nmbe: 5.0 and max_cvrmse: 15.0, match this widely cited criteria).
    # @param category [String] category to bin this check into
    # @param target_standard [String, nil] optional standard template for flag metadata
    # @param max_nmbe [Double] maximum allowable normalized mean bias error (NMBE), default 5.0%
    # @param max_cvrmse [Double] maximum allowable coefficient of variation of the root mean square error (CVRMSE), default 15.0%
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [CheckResult, Array<String>] structured check result or metadata when name_only
    def self.check_calibration(category, target_standard = nil, max_nmbe: 5.0, max_cvrmse: 15.0, name_only: false)
      # summary of the check
      result = CheckResult.new(check_method: __method__.to_s)
      result.name = 'Calibration'
      result.category = category
      result.description = 'Check that the model is calibrated to the utility bills.'

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        return [result.name, result.category, result.description]
      end

      Standard.build(target_standard) unless target_standard.nil?
      check_method = 'check_calibration'

      begin
        # Check that there are utility bills in the model
        if @model.getUtilityBills.empty?
          result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :error,
            message: 'The model contains no utility bills; calibration could not be assessed.',
            object_type: 'Building',
            object_name: @model.getBuilding.name.to_s,
            check_method: check_method,
            standard: target_standard,
            fix: 'Add utility bills with the appropriate fuel types, units, billing dates, and measured consumption before assessing calibration.'
          )
        end

        # Check the calibration for each utility bill
        @model.getUtilityBills.each do |bill|
          bill_name = bill.name.get
          fuel = bill.fuelType.valueDescription

          # Consumption

          # NMBE
          if bill.NMBE.is_initialized
            nmbe = bill.NMBE.get
            if nmbe > max_nmbe || nmbe < -1.0 * max_nmbe
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :error,
                message: "For the #{fuel} bill called #{bill_name}, the consumption NMBE of #{nmbe.round(1)}% is outside the limit of +/- #{max_nmbe}%, so the model is not calibrated.",
                object_type: 'UtilityBill',
                object_name: bill_name,
                check_method: check_method,
                standard: target_standard,
                actual_value: nmbe,
                expected_value: max_nmbe,
                fix: 'Verify billing-period alignment, meter units, weather, and modeled operating conditions. Investigate systematic consumption bias before adjusting supported model inputs.'
              )
            end
          end

          # CVRMSE
          if bill.CVRMSE.is_initialized
            cvrmse = bill.CVRMSE.get
            if cvrmse > max_cvrmse
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :error,
                message: "For the #{fuel} bill called #{bill_name}, the consumption CVRMSE of #{cvrmse.round(1)}% is above the limit of #{max_cvrmse}%, so the model is not calibrated.",
                object_type: 'UtilityBill',
                object_name: bill_name,
                check_method: check_method,
                standard: target_standard,
                actual_value: cvrmse,
                expected_value: max_cvrmse,
                fix: 'Review billing-period alignment and seasonal or operational variations in loads and schedules to identify the cause of the consumption mismatch.'
              )
            end
          end

          # Peak Demand (for some fuels)
          if bill.peakDemandUnitConversionFactor.is_initialized
            peak_conversion = bill.peakDemandUnitConversionFactor.get

            # Get modeled and actual values
            actual_vals = []
            modeled_vals = []
            bill.billingPeriods.each do |billing_period|
              actual_peak = billing_period.peakDemand
              if actual_peak.is_initialized
                actual_vals << actual_peak.get
              end

              modeled_peak = billing_period.modelPeakDemand
              if modeled_peak.is_initialized
                modeled_vals << modeled_peak.get
              end
            end

            # Check that both arrays are the same size
            unless actual_vals.size == modeled_vals.size
              result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                severity: :error,
                message: "For the #{fuel} bill called #{bill_name}, the numbers of modeled and measured peak-demand values differ; peak-demand calibration could not be assessed.",
                object_type: 'UtilityBill',
                object_name: bill_name,
                check_method: check_method,
                standard: target_standard,
                fix: 'Align modeled and measured peak-demand values to the same billing periods, units, and demand-averaging intervals before calculating calibration metrics.'
              )
            end

            # NMBE and CMRMSE
            ysum = 0
            sum_err = 0
            squared_err = 0
            n = actual_vals.size

            actual_vals.each_with_index do |actual, i|
              modeled = modeled_vals[i]
              actual *= peak_conversion # Convert actual demand to model units
              ysum += actual
              sum_err += (actual - modeled)
              squared_err += (actual - modeled)**2
            end

            if n > 1
              ybar = ysum / n

              # NMBE
              demand_nmbe = 100.0 * (sum_err / (n - 1)) / ybar
              if demand_nmbe > max_nmbe || demand_nmbe < -1.0 * max_nmbe
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :error,
                  message: "For the #{fuel} bill called #{bill_name}, the peak demand NMBE of #{demand_nmbe.round(1)}% is outside the limit of +/- #{max_nmbe}%, so the model is not calibrated.",
                  object_type: 'UtilityBill',
                  object_name: bill_name,
                  check_method: check_method,
                  standard: target_standard,
                  actual_value: demand_nmbe,
                  expected_value: max_nmbe,
                  fix: 'Verify peak-demand units, billing periods, demand-averaging intervals, and coincident equipment operation before addressing systematic demand bias.'
                )
              end

              # CVRMSE
              demand_cvrmse = 100.0 * ((squared_err / (n - 1))**0.5) / ybar
              if demand_cvrmse > max_cvrmse
                result.flags << OpenstudioStandards::QAQC::QAQCFlag.new(
                  severity: :error,
                  message: "For the #{fuel} bill called #{bill_name}, the peak demand CVRMSE of #{demand_cvrmse.round(1)}% is above the limit of #{max_cvrmse}%, so the model is not calibrated.",
                  object_type: 'UtilityBill',
                  object_name: bill_name,
                  check_method: check_method,
                  standard: target_standard,
                  actual_value: demand_cvrmse,
                  expected_value: max_cvrmse,
                  fix: 'Review peak-demand timing, schedules, weather, and equipment staging to identify the cause of period-to-period demand differences.'
                )
              end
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
  end
end
