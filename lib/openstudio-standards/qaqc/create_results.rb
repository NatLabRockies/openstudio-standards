# Module to apply QAQC checks to a model
module OpenstudioStandards
  module QAQC
    # @!group Make Results

    # Reports out the detailed simulation results needed by EDAPT and other QAQC programs
    # Results are nested Ruby hashes. Quantities have :value and :units;
    # repeated cash-flow years and months are arrays with explicit year/month numbers.
    #
    # @param skip_weekends [Bool] if true, weekends will not be included in the peak demand window
    # @param skip_holidays [Bool] if true, holidays will not be included in the peak demand window
    # @param start_mo [String] the start month for the peak demand window
    # @param start_day [Integer] the start day for the peak demand window
    # @param start_hr [Integer] the start hour for the peak demand window, using 24-hr clock
    # @param end_mo [String] the end month for the peak demand window
    # @param end_day [Integer] the end day for the peak demand window
    # @param end_hr [Integer] the end hour for the peak demand window, using 24-hr clock
    # @param electricity_consumption_tou_periods [Array<Hash>] optional array of hashes to add
    # time-of-use electricity consumption values to the annual consumption information.
    # Periods may overlap, but should be listed in the order in which they must be checked,
    # where the value will be assigned to the first encountered period it falls into.
    # An example hash looks like this:
    #       {
    #         'tou_name' => 'system_peak',
    #         'tou_id' => 1,
    #         'skip_weekends' => true,
    #         'skip_holidays' => true,
    #         'start_mo' => 'July',
    #         'start_day' => 1,
    #         'start_hr' => 14,
    #         'end_mo' => 'August',
    #         'end_day' => 31,
    #         'end_hr' => 18
    #       }
    # @param sql [OpenStudio::SqlFile, nil] connected simulation SQL
    # @return [Hash] floor area, cash_flows, annual, and monthly results
    # @raise [ArgumentError, RuntimeError] if required results cannot be extracted
    def self.extract_simulation_results(skip_weekends: true,
                                        skip_holidays: true,
                                        start_mo: 'June',
                                        start_day: 1,
                                        start_hr: 14,
                                        end_mo: 'September',
                                        end_day: 30,
                                        end_hr: 18,
                                        electricity_consumption_tou_periods: [], sql: nil)
      raise ArgumentError, 'A connected SQL file is required.' if sql.nil? || !sql.connectionOpen

      # get the current version of OS being used to determine if sql query
      # changes are needed (for when E+ changes).
      os_version = OpenStudio::VersionString.new(OpenStudio.openStudioVersion)

      # Collect simulation metrics.
      result_elems = {}

      # floor_area
      floor_area_query = "SELECT Value FROM tabulardatawithstrings WHERE ReportName='AnnualBuildingUtilityPerformanceSummary' AND ReportForString='Entire Facility' AND TableName='Building Area' AND RowName='Net Conditioned Building Area' AND ColumnName='Area' AND Units='m2'"
      floor_area = sql.execAndReturnFirstDouble(floor_area_query)
      if floor_area.is_initialized
        result_elems['floor_area'] = { value: floor_area.get, units: 'm^2' }
      else
        OpenStudio.logFree(OpenStudio::Warn, 'openstudio.standards.qaqc.create_results', 'Building floor area not found')
        raise 'Unable to extract simulation results; see preceding QAQC log message.'
      end

      # inflation approach
      inf_appr_query = "SELECT Value FROM tabulardatawithstrings WHERE ReportName='Life-Cycle Cost Report' AND ReportForString='Entire Facility' AND TableName='Life-Cycle Cost Parameters' AND RowName='Inflation Approach' AND ColumnName='Value'"
      inf_appr = sql.execAndReturnFirstString(inf_appr_query)
      if inf_appr.is_initialized
        if inf_appr.get == 'ConstantDollar'
          inf_appr = 'Constant Dollar'
        elsif inf_appr.get == 'CurrentDollar'
          inf_appr = 'Current Dollar'
        else
          OpenStudio.logFree(OpenStudio::Error, 'openstudio.standards.qaqc.create_results', "Inflation approach: #{inf_appr.get} not recognized")
          raise 'Unable to extract simulation results; see preceding QAQC log message.'
        end
        OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.qaqc.create_results', "Inflation approach = #{inf_appr}")
      else
        OpenStudio.logFree(OpenStudio::Error, 'openstudio.standards.qaqc.create_results', 'Could not determine inflation approach used')
        raise 'Unable to extract simulation results; see preceding QAQC log message.'
      end

      # base year
      base_yr_query = "SELECT Value FROM tabulardatawithstrings WHERE ReportName='Life-Cycle Cost Report' AND ReportForString='Entire Facility' AND TableName='Life-Cycle Cost Parameters' AND RowName='Base Date' AND ColumnName='Value'"
      base_yr = sql.execAndReturnFirstString(base_yr_query)
      if base_yr.is_initialized
        if base_yr.get =~ /\d\d\d\d/
          base_yr = base_yr.get.match(/\d\d\d\d/)[0].to_f
        else
          OpenStudio.logFree(OpenStudio::Error, 'openstudio.standards.qaqc.create_results', "Could not determine the analysis start year from #{base_yr.get}")
          raise 'Unable to extract simulation results; see preceding QAQC log message.'
        end
      else
        OpenStudio.logFree(OpenStudio::Error, 'openstudio.standards.qaqc.create_results', 'Could not determine analysis start year')
        raise 'Unable to extract simulation results; see preceding QAQC log message.'
      end

      # analysis length
      length_yrs_query = "SELECT Value FROM tabulardatawithstrings WHERE ReportName='Life-Cycle Cost Report' AND ReportForString='Entire Facility' AND TableName='Life-Cycle Cost Parameters' AND RowName='Length of Study Period in Years' AND ColumnName='Value'"
      length_yrs = sql.execAndReturnFirstInt(length_yrs_query)
      if length_yrs.is_initialized
        OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.QAQC', "Analysis length = #{length_yrs.get} yrs")
        length_yrs = length_yrs.get
      else
        OpenStudio.logFree(OpenStudio::Error, 'openstudio.standards.qaqc.create_results', 'Could not determine analysis length')
        raise 'Unable to extract simulation results; see preceding QAQC log message.'
      end

      # cash flows
      cash_flow_elems = []

      # setup a vector for each type of cash flow
      cap_cash_flow_elems = {}
      om_cash_flow_elems = {}
      energy_cash_flow_elems = {}
      water_cash_flow_elems = {}
      tot_cash_flow_elems = {}

      # add the type to the element
      cap_cash_flow_elems['type'] = "#{inf_appr} Capital Costs"
      om_cash_flow_elems['type'] = "#{inf_appr} Operating Costs"
      energy_cash_flow_elems['type'] = "#{inf_appr} Energy Costs"
      water_cash_flow_elems['type'] = "#{inf_appr} Water Costs"
      tot_cash_flow_elems['type'] = "#{inf_appr} Total Costs"

      # record the cash flow in these hashes
      cap_cash_flow = {}
      om_cash_flow = {}
      energy_cash_flow = {}
      water_cash_flow = {}
      tot_cash_flow = {}

      # loop through each year and record the cash flow
      for i in 0..(length_yrs - 1) do
        new_yr = base_yr + i

        yr = nil
        if os_version > OpenStudio::VersionString.new('1.5.3')
          yr = "January         #{new_yr.round}"
        else
          yr = "January           #{new_yr.round}"
        end

        ann_cap_cash = 0.0
        ann_om_cash = 0.0
        ann_energy_cash = 0.0
        ann_water_cash = 0.0
        ann_tot_cash = 0.0

        # capital cash flow
        cap_cash_query = "SELECT Value FROM tabulardatawithstrings WHERE ReportName='Life-Cycle Cost Report' AND ReportForString='Entire Facility' AND TableName='Capital Cash Flow by Category (Without Escalation)' AND RowName='#{yr}' AND ColumnName='Total'"
        cap_cash = sql.execAndReturnFirstDouble(cap_cash_query)
        if cap_cash.is_initialized
          ann_cap_cash += cap_cash.get
          ann_tot_cash += cap_cash.get
        end

        # o&m cash flow (excluding utility costs)
        om_types = ['Maintenance', 'Repair', 'Operation', 'Replacement', 'MinorOverhaul', 'MajorOverhaul', 'OtherOperational']
        om_types.each do |om_type|
          om_cash_query = "SELECT Value FROM tabulardatawithstrings WHERE ReportName='Life-Cycle Cost Report' AND ReportForString='Entire Facility' AND TableName='Operating Cash Flow by Category (Without Escalation)' AND RowName='#{yr}' AND ColumnName='#{om_type}'"
          om_cash = sql.execAndReturnFirstDouble(om_cash_query)
          if om_cash.is_initialized
            ann_om_cash += om_cash.get
            ann_tot_cash += om_cash.get
          end
        end

        # energy cash flow
        energy_cash_query = "SELECT Value FROM tabulardatawithstrings WHERE ReportName='Life-Cycle Cost Report' AND ReportForString='Entire Facility' AND TableName='Operating Cash Flow by Category (Without Escalation)' AND RowName='#{yr}' AND ColumnName='Energy'"
        energy_cash = sql.execAndReturnFirstDouble(energy_cash_query)
        if energy_cash.is_initialized
          ann_energy_cash += energy_cash.get
          ann_tot_cash += energy_cash.get
        end

        # water cash flow
        water_cash_query = "SELECT Value FROM tabulardatawithstrings WHERE ReportName='Life-Cycle Cost Report' AND ReportForString='Entire Facility' AND TableName='Operating Cash Flow by Category (Without Escalation)' AND RowName='#{yr}' AND ColumnName='Water'"
        water_cash = sql.execAndReturnFirstDouble(water_cash_query)
        if water_cash.is_initialized
          ann_water_cash += water_cash.get
          ann_tot_cash += water_cash.get
        end

        # log the values for this year
        cap_cash_flow[yr] = ann_cap_cash
        om_cash_flow[yr] = ann_om_cash
        energy_cash_flow[yr] = ann_energy_cash
        water_cash_flow[yr] = ann_water_cash
        tot_cash_flow[yr] = ann_tot_cash

        (cap_cash_flow_elems['years'] ||= []) << { value: ann_cap_cash, units: 'dollars', year: new_yr.to_i }
        (om_cash_flow_elems['years'] ||= []) << { value: ann_om_cash, units: 'dollars', year: new_yr.to_i }
        (energy_cash_flow_elems['years'] ||= []) << { value: ann_energy_cash, units: 'dollars', year: new_yr.to_i }
        (water_cash_flow_elems['years'] ||= []) << { value: ann_water_cash, units: 'dollars', year: new_yr.to_i }
        (tot_cash_flow_elems['years'] ||= []) << { value: ann_tot_cash, units: 'dollars', year: new_yr.to_i }
      end

      # end cash flows
      cash_flow_elems << cap_cash_flow_elems
      cash_flow_elems << om_cash_flow_elems
      cash_flow_elems << energy_cash_flow_elems
      cash_flow_elems << water_cash_flow_elems
      cash_flow_elems << tot_cash_flow_elems
      result_elems['cash_flows'] = cash_flow_elems

      # list of all end uses in OpenStudio
      end_use_cat_types = OpenStudio::EndUseCategoryType.getValues.map do |end_use_val|
        OpenStudio::EndUseCategoryType.new(end_use_val)
      end

      # list of all end use fule types in OpenStudio
      end_use_fuel_types = OpenStudio::EndUseFuelType.getValues.map do |end_use_fuel_type_val|
        OpenStudio::EndUseFuelType.new(end_use_fuel_type_val)
      end
      raise 'End-use results are required for simulation results extraction.' unless sql.endUses.is_initialized

      other_fuels = end_use_fuel_types.reject do |fuel|
        ['Electricity', 'Gas', 'DistrictCooling', 'DistrictHeating', 'DistrictHeatingSteam', 'Water'].include?(fuel.valueName)
      end
      other_energy_total = other_fuels.sum do |fuel|
        end_use_cat_types.sum { |category| sql.endUses.get.getEndUse(fuel, category) }
      end

      # list of the 12 months of the year in OpenStudio
      months = []
      OpenStudio::MonthOfYear.getValues.each do |month_of_year_val|
        if (month_of_year_val >= 1) && (month_of_year_val <= 12)
          months << OpenStudio::MonthOfYear.new(month_of_year_val)
        end
      end

      # Names used in the exported result hash.
      end_use_map = {
        OpenStudio::EndUseCategoryType.new('Heating').value => 'heating',
        OpenStudio::EndUseCategoryType.new('Cooling').value => 'cooling',
        OpenStudio::EndUseCategoryType.new('InteriorLights').value => 'lighting_interior',
        OpenStudio::EndUseCategoryType.new('ExteriorLights').value => 'lighting_exterior',
        OpenStudio::EndUseCategoryType.new('InteriorEquipment').value => 'equipment_interior',
        OpenStudio::EndUseCategoryType.new('ExteriorEquipment').value => 'equipment_exterior',
        OpenStudio::EndUseCategoryType.new('Fans').value => 'fans',
        OpenStudio::EndUseCategoryType.new('Pumps').value => 'pumps',
        OpenStudio::EndUseCategoryType.new('HeatRejection').value => 'heat_rejection',
        OpenStudio::EndUseCategoryType.new('Humidifier').value => 'humidification',
        OpenStudio::EndUseCategoryType.new('HeatRecovery').value => 'heat_recovery',
        OpenStudio::EndUseCategoryType.new('WaterSystems').value => 'water_systems',
        OpenStudio::EndUseCategoryType.new('Refrigeration').value => 'refrigeration',
        OpenStudio::EndUseCategoryType.new('Generators').value => 'generators'
      }

      fuel_type_alias_map = end_use_fuel_types.to_h do |fuel|
        [fuel.value, fuel.valueName.gsub(/([a-z])([A-Z])/, '\\1_\\2').downcase]
      end

      # annual "annual"
      annual_elems = {}

      # consumption "consumption"
      cons_elems = {}

      # electricity
      electricity = sql.electricityTotalEndUses
      if electricity.is_initialized
        cons_elems['electricity'] = { value: electricity.get, units: 'GJ' }
      else
        cons_elems['electricity'] = { value: 0.0, units: 'GJ' }
      end

      # gas
      gas = sql.naturalGasTotalEndUses
      if gas.is_initialized
        cons_elems['gas'] = { value: gas.get, units: 'GJ' }
      else
        cons_elems['gas'] = { value: 0.0, units: 'GJ' }
      end

      # other_energy
      cons_elems['other_energy'] = { value: other_energy_total, units: 'GJ' }

      # district_cooling
      district_cooling = sql.districtCoolingTotalEndUses
      if district_cooling.is_initialized
        cons_elems['district_cooling'] = { value: district_cooling.get, units: 'GJ' }
      else
        cons_elems['district_cooling'] = { value: 0.0, units: 'GJ' }
      end

      # district_heating
      district_heating = sql.districtHeatingTotalEndUses
      if district_heating.is_initialized
        cons_elems['district_heating'] = { value: district_heating.get, units: 'GJ' }
      else
        cons_elems['district_heating'] = { value: 0.0, units: 'GJ' }
      end

      # water
      water = sql.waterTotalEndUses
      if water.is_initialized
        cons_elems['water'] = { value: water.get, units: 'm^3' }
      else
        cons_elems['water'] = { value: 0.0, units: 'm^3' }
      end

      # end consumption
      annual_elems['consumption'] = cons_elems

      # demand "demand"
      demand_elems = {}

      # get the weather file run period (as opposed to design day run period)
      ann_env_pd = nil
      sql.availableEnvPeriods.each do |env_pd|
        env_type = sql.environmentType(env_pd)
        if env_type.is_initialized && (env_type.get == OpenStudio::EnvironmentType.new('WeatherRunPeriod'))
          ann_env_pd = env_pd
        end
      end

      # only try to get the annual peak demand if an annual simulation was run
      if ann_env_pd

        # make some units to use
        joule_unit = OpenStudio.createUnit('J').get
        gigajoule_unit = OpenStudio.createUnit('GJ').get
        hrs_unit = OpenStudio.createUnit('h').get
        kilowatt_unit = OpenStudio.createUnit('kW').get

        # get the annual hours simulated
        hrs_sim = '(0 - no partial annual simulation)'
        if sql.hoursSimulated.is_initialized
          hrs_sim = sql.hoursSimulated.get
          if hrs_sim != 8760
            OpenStudio.logFree(OpenStudio::Error, 'openstudio.standards.qaqc.create_results', "Simulation was only #{hrs_sim} hrs; EDA requires an annual simulation (8760 hrs)")
            raise 'Unable to extract simulation results; see preceding QAQC log message.'
          end
        end

        # Get the electricity timeseries to determine the year used
        elec = sql.timeSeries(ann_env_pd, 'Zone Timestep', 'Electricity:Facility', '')
        timeseries_yr = nil
        if elec.is_initialized
          timeseries_yr = elec.get.dateTimes[0].date.year
        else
          OpenStudio.logFree(OpenStudio::Error, 'openstudio.standards.qaqc.create_results', 'Peak Demand timeseries (Electricity:Facility at zone timestep) could not be found, cannot determine the informatino needed to calculate savings or incentives.')
        end
        # Setup the peak demand time window based on input arguments.
        # Note that holidays and weekends are not excluded because
        # of a bug in EnergyPlus dates.
        # This will only impact corner-case buildings that have
        # peak demand on weekends or holidays, which is unusual.
        OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.qaqc.create_results', "Peak Demand window is #{start_mo} #{start_day} to #{end_mo} #{end_day} from #{start_hr}:00 to #{end_hr}:00.")
        start_date = OpenStudio::DateTime.new(OpenStudio::Date.new(OpenStudio::MonthOfYear.new(start_mo), start_day, timeseries_yr), OpenStudio::Time.new(0, 0, 0, 0))
        end_date = OpenStudio::DateTime.new(OpenStudio::Date.new(OpenStudio::MonthOfYear.new(end_mo), end_day, timeseries_yr), OpenStudio::Time.new(0, 24, 0, 0))
        start_time = OpenStudio::Time.new(0, start_hr, 0, 0)
        end_time = OpenStudio::Time.new(0, end_hr, 0, 0)

        # Get the day type timeseries.
        day_types = nil
        day_type_indices = sql.timeSeries(ann_env_pd, 'Zone Timestep', 'Site Day Type Index', 'Environment')
        if day_type_indices.is_initialized
          # Put values into array
          day_types = []
          day_type_vals = day_type_indices.get.values
          for i in 0..(day_type_vals.size - 1)
            day_types << day_type_vals[i]
          end
        else
          OpenStudio.logFree(OpenStudio::Error, 'openstudio.standards.qaqc.create_results', 'Day Type timeseries (Site Day Type Index at zone timestep) could not be found, cannot accurately determine the peak demand.')
        end

        # electricity_peak_demand
        electricity_peak_demand = -1.0
        electricity_peak_demand_time = nil
        # deduce the timestep based on the hours simulated and the number of datapoints in the timeseries
        if elec.is_initialized && day_types
          elec = elec.get
          num_int = elec.values.size
          int_len_hrs = OpenStudio::Quantity.new(hrs_sim / num_int, hrs_unit)

          # Put timeseries into array
          elec_vals = []
          ann_elec_vals = elec.values
          for i in 0..(ann_elec_vals.size - 1)
            elec_vals << ann_elec_vals[i]
          end

          # Put values into array
          elec_times = []
          ann_elec_times = elec.dateTimes
          for i in 0..(ann_elec_times.size - 1)
            elec_times << ann_elec_times[i]
          end

          # Loop through the time/value pairs and find the peak
          # excluding the times outside of the Xcel peak demand window
          elec_times.zip(elec_vals).each_with_index do |vs, ind|
            date_time = vs[0]
            val = vs[1]
            day_type = day_types[ind]
            time = date_time.time
            date = date_time.date
            day_of_week = date.dayOfWeek
            # Convert the peak demand to kW
            val_j_per_hr = val / int_len_hrs.value
            val_kw = OpenStudio.convert(val_j_per_hr, 'J/h', 'kW').get

            # puts("#{val_kw}kW; #{date}; #{time}; #{day_of_week.valueName}")

            # Skip times outside of the correct months
            next if date_time < start_date || date_time > end_date
            # Skip times before 2pm and after 6pm
            next if time < start_time || time > end_time

            # Skip weekends if asked, Sunday = 1, Saturday = 7
            if skip_weekends && ((day_type == 1) || (day_type == 7))
              next
            end

            # Skip holidays if asked, Holiday = 8
            if skip_holidays && (day_type == 8)
              next
            end

            # puts("VALID #{val_kw}kW; #{date}; #{time}; #{day_of_week.valueName}")

            # Check peak demand against this timestep
            # and update if this timestep is higher.
            if val > electricity_peak_demand
              electricity_peak_demand = val
              electricity_peak_demand_time = date_time
            end
          end
          elec_peak_demand_timestep_j = OpenStudio::Quantity.new(electricity_peak_demand, joule_unit)
          num_int = elec.values.size
          int_len_hrs = OpenStudio::Quantity.new(hrs_sim / num_int, hrs_unit)
          elec_peak_demand_hourly_j_per_hr = elec_peak_demand_timestep_j / int_len_hrs
          electricity_peak_demand = OpenStudio.convert(elec_peak_demand_hourly_j_per_hr, kilowatt_unit).get.value
          demand_elems['electricity_peak_demand'] = { value: electricity_peak_demand, units: 'kW' }
          OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.qaqc.create_results', "Peak Demand = #{electricity_peak_demand.round(2)}kW on #{electricity_peak_demand_time}")
        else
          OpenStudio.logFree(OpenStudio::Error, 'openstudio.standards.qaqc.create_results', 'Peak Demand timeseries (Electricity:Facility at zone timestep) could not be found, cannot determine the informatino needed to calculate savings or incentives.')
          demand_elems['electricity_peak_demand'] = { value: 0.0, units: 'kW' }
        end

        # Describe the TOU periods
        electricity_consumption_tou_periods.each do |tou_pd|
          OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.qaqc.create_results', "TOU period #{tou_pd['tou_id']} represents #{tou_pd['tou_name']} and covers #{tou_pd['start_mo']}-#{tou_pd['start_day']} to #{tou_pd['end_mo']}-#{tou_pd['end_day']} from #{tou_pd['start_hr']} to #{tou_pd['end_hr']}, skip weekends = #{tou_pd['skip_weekends']}, skip holidays = #{tou_pd['skip_holidays']}")
        end

        # electricity time-of-use periods
        elec = sql.timeSeries(ann_env_pd, 'Zone Timestep', 'Electricity:Facility', '')
        if elec.is_initialized && day_types
          elec = elec.get
          # Put timeseries into array
          elec_vals = []
          ann_elec_vals = elec.values
          for i in 0..(ann_elec_vals.size - 1)
            elec_vals << ann_elec_vals[i]
          end

          # Put values into array
          elec_times = []
          ann_elec_times = elec.dateTimes
          for i in 0..(ann_elec_times.size - 1)
            elec_times << ann_elec_times[i]
          end

          # Loop through the time/value pairs and find the peak
          # excluding the times outside of the Xcel peak demand window
          electricity_tou_vals = Hash.new(0)
          elec_times.zip(elec_vals).each_with_index do |vs, ind|
            date_time = vs[0]
            joules = vs[1]
            day_type = day_types[ind]
            time = date_time.time
            date = date_time.date

            # puts("#{val_kw}kW; #{date}; #{time}; #{day_of_week.valueName}")

            # Determine which TOU period this hour falls into
            tou_period_assigned = false
            electricity_consumption_tou_periods.each do |tou_pd|
              pd_start_date = OpenStudio::DateTime.new(OpenStudio::Date.new(OpenStudio::MonthOfYear.new(tou_pd['start_mo']), tou_pd['start_day'], timeseries_yr), OpenStudio::Time.new(0, 0, 0, 0))
              pd_end_date = OpenStudio::DateTime.new(OpenStudio::Date.new(OpenStudio::MonthOfYear.new(tou_pd['end_mo']), tou_pd['end_day'], timeseries_yr), OpenStudio::Time.new(0, 24, 0, 0))
              pd_start_time = OpenStudio::Time.new(0, tou_pd['start_hr'], 0, 0)
              pd_end_time = OpenStudio::Time.new(0, tou_pd['end_hr'], 0, 0)
              # Skip times outside of the correct months
              next if date_time < pd_start_date || date_time > pd_end_date
              # Skip times before some time and after another time
              next if time < pd_start_time || time > pd_end_time

              # Skip weekends if asked, Sunday = 1, Saturday = 7
              if tou_pd['skip_weekends'] && ((day_type == 1) || (day_type == 7))
                next
              end

              # Skip holidays if asked, Holiday = 8
              if tou_pd['skip_holidays'] && (day_type == 8)
                next
              end

              # If here, this hour falls into the specified period
              tou_period_assigned = true
              electricity_tou_vals[tou_pd['tou_id']] += joules
              break
            end
            # Ensure that the value fell into a period
            unless tou_period_assigned || electricity_consumption_tou_periods.empty?
              OpenStudio.logFree(OpenStudio::Error, 'openstudio.standards.qaqc.create_results', "Did not find a TOU period covering #{time} on #{date}, kWh will not be included in any TOU period.")
            end
          end
          # Register values for any time-of-use period with kWh
          electricity_tou_vals.each do |tou_pd_id, joules_in_pd|
            gj_in_pd = OpenStudio.convert(joules_in_pd, 'J', 'GJ').get
            kwh_in_pd = OpenStudio.convert(joules_in_pd, 'J', 'kWh').get
            OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.qaqc.create_results', "TOU period #{tou_pd_id} annual electricity consumption = #{kwh_in_pd} kWh.")
          end
          demand_elems['electricity_time_of_use'] = electricity_tou_vals.transform_values do |joules|
            { value: OpenStudio.convert(joules, 'J', 'GJ').get, units: 'GJ' }
          end
        else
          OpenStudio.logFree(OpenStudio::Error, 'openstudio.standards.qaqc.create_results', 'Electricity timeseries (Electricity:Facility at zone timestep) could not be found, cannot determine the information needed to calculate savings or incentives.')
        end

        # electricity_annual_avg_peak_demand
        val = sql.electricityTotalEndUses
        if val.is_initialized
          ann_elec_gj = OpenStudio::Quantity.new(val.get, gigajoule_unit)
          ann_hrs = OpenStudio::Quantity.new(hrs_sim, hrs_unit)
          elec_ann_avg_peak_demand_hourly_gj_per_hr = ann_elec_gj / ann_hrs
          electricity_annual_avg_peak_demand = OpenStudio.convert(elec_ann_avg_peak_demand_hourly_gj_per_hr, kilowatt_unit).get.value
          demand_elems['electricity_annual_avg_peak_demand'] = { value: electricity_annual_avg_peak_demand, units: 'kW' }
        else
          demand_elems['electricity_annual_avg_peak_demand'] = { value: 0.0, units: 'kW' }
        end

        # district_cooling_peak_demand
        district_cooling_peak_demand = -1.0
        ann_dist_clg_peak_demand_time = nil
        dist_clg = sql.timeSeries(ann_env_pd, 'Zone Timestep', 'DistrictCooling:Facility', '')
        # deduce the timestep based on the hours simulated and the number of datapoints in the timeseries
        if dist_clg.is_initialized && day_types
          dist_clg = dist_clg.get
          num_int = dist_clg.values.size
          int_len_hrs = OpenStudio::Quantity.new(hrs_sim / num_int, hrs_unit)

          # Put timeseries into array
          dist_clg_vals = []
          ann_dist_clg_vals = dist_clg.values
          for i in 0..(ann_dist_clg_vals.size - 1)
            dist_clg_vals << ann_dist_clg_vals[i]
          end

          # Put values into array
          dist_clg_times = []
          ann_dist_clg_times = dist_clg.dateTimes
          for i in 0..(ann_dist_clg_times.size - 1)
            dist_clg_times << ann_dist_clg_times[i]
          end

          # Loop through the time/value pairs and find the peak
          # excluding the times outside of the Xcel peak demand window
          dist_clg_times.zip(dist_clg_vals).each_with_index do |vs, ind|
            date_time = vs[0]
            val = vs[1]
            day_type = day_types[ind]
            time = date_time.time
            date = date_time.date
            day_of_week = date.dayOfWeek
            # Convert the peak demand to kW
            val_j_per_hr = val / int_len_hrs.value
            val_kw = OpenStudio.convert(val_j_per_hr, 'J/h', 'kW').get

            # puts("#{val_kw}kW; #{date}; #{time}; #{day_of_week.valueName}")

            # Skip times outside of the correct months
            next if date_time < start_date || date_time > end_date
            # Skip times before 2pm and after 6pm
            next if time < start_time || time > end_time

            # Skip weekends if asked, Sunday = 1, Saturday = 7
            if skip_weekends && ((day_type == 1) || (day_type == 7))
              next
            end

            # Skip holidays if asked, Holiday = 8
            if skip_holidays && (day_type == 8)
              next
            end

            # puts("VALID #{val_kw}kW; #{date}; #{time}; #{day_of_week.valueName}")

            # Check peak demand against this timestep
            # and update if this timestep is higher.
            if val > district_cooling_peak_demand
              district_cooling_peak_demand = val
              ann_dist_clg_peak_demand_time = date_time
            end
          end
          dist_clg_peak_demand_timestep_j = OpenStudio::Quantity.new(district_cooling_peak_demand, joule_unit)
          num_int = dist_clg.values.size
          int_len_hrs = OpenStudio::Quantity.new(hrs_sim / num_int, hrs_unit)
          dist_clg_peak_demand_hourly_j_per_hr = dist_clg_peak_demand_timestep_j / int_len_hrs
          district_cooling_peak_demand = OpenStudio.convert(dist_clg_peak_demand_hourly_j_per_hr, kilowatt_unit).get.value
          demand_elems['district_cooling_peak_demand'] = { value: district_cooling_peak_demand, units: 'kW' }
          OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.qaqc.create_results', "District Cooling Peak Demand = #{district_cooling_peak_demand.round(2)}kW on #{ann_dist_clg_peak_demand_time}")
        else
          demand_elems['district_cooling_peak_demand'] = { value: 0.0, units: 'kW' }
        end

        # district cooling time-of-use periods
        dist_clg = sql.timeSeries(ann_env_pd, 'Zone Timestep', 'DistrictCooling:Facility', '')
        if dist_clg.is_initialized && day_types
          dist_clg = dist_clg.get
          # Put timeseries into array
          dist_clg_vals = []
          ann_dist_clg_vals = dist_clg.values
          for i in 0..(ann_dist_clg_vals.size - 1)
            dist_clg_vals << ann_dist_clg_vals[i]
          end

          # Put values into array
          dist_clg_times = []
          ann_dist_clg_times = dist_clg.dateTimes
          for i in 0..(ann_dist_clg_times.size - 1)
            dist_clg_times << ann_dist_clg_times[i]
          end

          # Loop through the time/value pairs and find the peak
          # excluding the times outside of the Xcel peak demand window
          dist_clg_tou_vals = Hash.new(0)
          dist_clg_times.zip(dist_clg_vals).each_with_index do |vs, ind|
            date_time = vs[0]
            joules = vs[1]
            day_type = day_types[ind]
            time = date_time.time
            date = date_time.date

            # puts("#{val_kw}kW; #{date}; #{time}; #{day_of_week.valueName}")

            # Determine which TOU period this hour falls into
            tou_period_assigned = false
            electricity_consumption_tou_periods.each do |tou_pd|
              pd_start_date = OpenStudio::DateTime.new(OpenStudio::Date.new(OpenStudio::MonthOfYear.new(tou_pd['start_mo']), tou_pd['start_day'], timeseries_yr), OpenStudio::Time.new(0, 0, 0, 0))
              pd_end_date = OpenStudio::DateTime.new(OpenStudio::Date.new(OpenStudio::MonthOfYear.new(tou_pd['end_mo']), tou_pd['end_day'], timeseries_yr), OpenStudio::Time.new(0, 24, 0, 0))
              pd_start_time = OpenStudio::Time.new(0, tou_pd['start_hr'], 0, 0)
              pd_end_time = OpenStudio::Time.new(0, tou_pd['end_hr'], 0, 0)
              # Skip times outside of the correct months
              next if date_time < pd_start_date || date_time > pd_end_date
              # Skip times before some time and after another time
              next if time < pd_start_time || time > pd_end_time

              # Skip weekends if asked, Sunday = 1, Saturday = 7
              if tou_pd['skip_weekends'] && ((day_type == 1) || (day_type == 7))
                next
              end

              # Skip holidays if asked, Holiday = 8
              if tou_pd['skip_holidays'] && (day_type == 8)
                next
              end

              # If here, this hour falls into the specified period
              tou_period_assigned = true
              dist_clg_tou_vals[tou_pd['tou_id']] += joules
              break
            end
            # Ensure that the value fell into a period
            unless tou_period_assigned || electricity_consumption_tou_periods.empty?
              OpenStudio.logFree(OpenStudio::Error, 'openstudio.standards.qaqc.create_results', "Did not find a TOU period covering #{time} on #{date}, kWh will not be included in any TOU period.")
            end
          end
          # Register values for any time-of-use period with kWh
          dist_clg_tou_vals.each do |tou_pd_id, joules_in_pd|
            gj_in_pd = OpenStudio.convert(joules_in_pd, 'J', 'GJ').get
            kwh_in_pd = OpenStudio.convert(joules_in_pd, 'J', 'kWh').get
            OpenStudio.logFree(OpenStudio::Info, 'openstudio.standards.qaqc.create_results', "TOU period #{tou_pd_id} annual district cooling consumption = #{kwh_in_pd} kWh.")
          end
          demand_elems['district_cooling_time_of_use'] = dist_clg_tou_vals.transform_values do |joules|
            { value: OpenStudio.convert(joules, 'J', 'GJ').get, units: 'GJ' }
          end
        else
          # If TOU periods were specified but this model has no district cooling, report zeroes
          if !electricity_consumption_tou_periods.empty?
            # Get the TOU ids
            tou_ids = electricity_consumption_tou_periods.map { |tou_pd| tou_pd['tou_id'] }
          end
        end

      else
        OpenStudio.logFree(OpenStudio::Error, 'openstudio.standards.qaqc.create_results', 'Could not find an annual run period')
        raise 'Unable to extract simulation results; see preceding QAQC log message.'
      end

      # end demand
      annual_elems['demand'] = demand_elems

      # utility_cost
      utility_cost_elems = {}
      annual_utility_cost_map = Hash.new(0.0)

      # electricity
      electricity = sql.annualTotalCost(OpenStudio::FuelType.new('Electricity'))
      if electricity.is_initialized
        utility_cost_elems['electricity'] = { value: electricity.get, units: 'dollars' }
        annual_utility_cost_map[OpenStudio::EndUseFuelType.new('Electricity').valueName] = electricity.get
      else
        utility_cost_elems['electricity'] = { value: 0.0, units: 'dollars' }
        annual_utility_cost_map[OpenStudio::EndUseFuelType.new('Electricity').valueName] = 0.0
      end

      # electricity_consumption_charge and electricity_demand_charge
      electric_consumption_charge = 0.0
      electric_demand_charge = 0.0

      electric_rate_query = "SELECT value FROM tabulardatawithstrings WHERE ReportName='LEEDsummary' AND ReportForString='Entire Facility' AND TableName='EAp2-3. Energy Type Summary' AND RowName='Electricity' AND ColumnName='Utility Rate'"
      electric_rate_name = sql.execAndReturnFirstString(electric_rate_query)
      if electric_rate_name.is_initialized
        electric_rate_name = electric_rate_name.get.strip

        # electricity_consumption_charge
        electric_consumption_charge_query = "SELECT value FROM tabulardatawithstrings WHERE ReportName='Tariff Report' AND ReportForString='#{electric_rate_name}' AND TableName='Categories' AND RowName='EnergyCharges (~~$~~)' AND ColumnName='Sum'"
        val = sql.execAndReturnFirstDouble(electric_consumption_charge_query)
        if val.is_initialized
          electric_consumption_charge = val.get
        end

        # electricity_demand_charge
        electric_demand_charge_query = "SELECT value FROM tabulardatawithstrings WHERE ReportName='Tariff Report' AND ReportForString='#{electric_rate_name}' AND TableName='Categories' AND RowName='DemandCharges (~~$~~)' AND ColumnName='Sum'"
        val = sql.execAndReturnFirstDouble(electric_demand_charge_query)
        if val.is_initialized
          electric_demand_charge = val.get
        end

      end
      utility_cost_elems['electricity_consumption_charge'] = { value: electric_consumption_charge, units: 'dollars' }
      utility_cost_elems['electricity_demand_charge'] = { value: electric_demand_charge, units: 'dollars' }

      # gas
      gas = sql.annualTotalCost(OpenStudio::FuelType.new('Gas'))
      if gas.is_initialized
        annual_utility_cost_map[OpenStudio::EndUseFuelType.new('Gas').valueName] = gas.get
      else
        annual_utility_cost_map[OpenStudio::EndUseFuelType.new('Gas').valueName] = 0.0
      end

      # district_cooling
      district_cooling_charge = 0.0

      district_cooling_rate_query = "SELECT value FROM tabulardatawithstrings WHERE ReportName='LEEDsummary' AND ReportForString='Entire Facility' AND TableName='EAp2-3. Energy Type Summary' AND RowName='District Cooling' AND ColumnName='Utility Rate'"
      district_cooling_rate_name = sql.execAndReturnFirstString(district_cooling_rate_query)
      if district_cooling_rate_name.is_initialized
        district_cooling_rate_name = district_cooling_rate_name.get.strip

        # district_cooling_charge
        district_cooling_charge_query = "SELECT value FROM tabulardatawithstrings WHERE ReportName='Tariff Report' AND ReportForString='#{district_cooling_rate_name}' AND TableName='Categories' AND RowName='Basis (~~$~~)' AND ColumnName='Sum'"
        val = sql.execAndReturnFirstDouble(district_cooling_charge_query)
        if val.is_initialized
          district_cooling_charge = val.get
        end

      end
      annual_utility_cost_map[OpenStudio::EndUseFuelType.new('DistrictCooling').valueName] = district_cooling_charge

      # district_heating
      district_heating_charge = 0.0

      district_heating_rate_query = "SELECT value FROM tabulardatawithstrings WHERE ReportName='LEEDsummary' AND ReportForString='Entire Facility' AND TableName='EAp2-3. Energy Type Summary' AND RowName='District Heating' AND ColumnName='Utility Rate'"
      district_heating_rate_name = sql.execAndReturnFirstString(district_heating_rate_query)
      if district_heating_rate_name.is_initialized
        district_heating_rate_name = district_heating_rate_name.get.strip

        # district_heating_charge
        district_heating_charge_query = "SELECT value FROM tabulardatawithstrings WHERE ReportName='Tariff Report' AND ReportForString='#{district_heating_rate_name}' AND TableName='Categories' AND RowName='Basis (~~$~~)' AND ColumnName='Sum'"
        val = sql.execAndReturnFirstDouble(district_heating_charge_query)
        if val.is_initialized
          district_heating_charge = val.get
        end

      end
      annual_utility_cost_map[OpenStudio::EndUseFuelType.new('DistrictHeating').valueName] = district_heating_charge

      # water
      water = sql.annualTotalCost(OpenStudio::FuelType.new('Water'))
      if water.is_initialized
        annual_utility_cost_map[OpenStudio::EndUseFuelType.new('Water').valueName] = water.get
      else
        annual_utility_cost_map[OpenStudio::EndUseFuelType.new('Water').valueName] = 0.0
      end

      # total
      total_query = "SELECT Value from tabulardatawithstrings where (reportname = 'Economics Results Summary Report') and (ReportForString = 'Entire Facility') and (TableName = 'Annual Cost') and (ColumnName ='Total') and (((RowName = 'Cost') and (Units = '~~$~~')) or (RowName = 'Cost (~~$~~)'))"
      total = sql.execAndReturnFirstDouble(total_query)

      # other_energy
      # Subtract off the already accounted for fuel types from the total
      # to account for fuels on custom meters where the fuel type is not known.
      prev_tot = 0.0
      annual_utility_cost_map.each do |fuel, value|
        prev_tot += value
      end
      if total.is_initialized
        other_val = total.get - prev_tot
        annual_utility_cost_map['OtherEnergy'] = other_val
      else
        annual_utility_cost_map['OtherEnergy'] = 0.0
      end

      # export remaining costs in the correct order
      # gas
      utility_cost_elems['gas'] = { value: annual_utility_cost_map[OpenStudio::EndUseFuelType.new('Gas').valueName], units: 'dollars' }
      # other_energy
      utility_cost_elems['other_energy'] = { value: annual_utility_cost_map['OtherEnergy'], units: 'dollars' }
      # district_cooling
      utility_cost_elems['district_cooling'] = { value: annual_utility_cost_map[OpenStudio::EndUseFuelType.new('DistrictCooling').valueName], units: 'dollars' }
      # district_heating
      utility_cost_elems['district_heating'] = { value: annual_utility_cost_map[OpenStudio::EndUseFuelType.new('DistrictHeating').valueName], units: 'dollars' }
      # water
      utility_cost_elems['water'] = { value: annual_utility_cost_map[OpenStudio::EndUseFuelType.new('Water').valueName], units: 'dollars' }
      # total
      if total.is_initialized
        utility_cost_elems['total'] = { value: total.get, units: 'dollars' }
      else
        utility_cost_elems['total'] = { value: 0.0, units: 'dollars' }
      end

      # end_uses - utility costs by end use using average blended cost
      end_uses_elems = {}
      # map to store the costs by end use
      cost_by_end_use = {}

      # fill the map with 0.0's to start
      end_use_cat_types.each do |end_use_cat_type|
        cost_by_end_use[end_use_cat_type] = 0.0
      end

      # only attempt to get monthly data if enduses table is available
      if sql.endUses.is_initialized
        end_uses_table = sql.endUses.get
        # loop through all the fuel types
        end_use_fuel_types.each do |end_use_fuel_type|
          # get the annual total cost for this fuel type
          ann_cost = annual_utility_cost_map[end_use_fuel_type.valueName]
          # get the total annual usage for this fuel type in all end use categories
          # loop through all end uses, adding the annual usage value to the aggregator
          ann_usg = 0.0
          end_use_cat_types.each do |end_use_cat_type|
            ann_usg += end_uses_table.getEndUse(end_use_fuel_type, end_use_cat_type)
          end
          if other_fuels.include?(end_use_fuel_type) && other_energy_total > 0
            ann_cost = annual_utility_cost_map['OtherEnergy'] * ann_usg / other_energy_total
          end
          # figure out the annual blended rate for this fuel type
          avg_ann_rate = 0.0
          if ann_cost > 0 && ann_usg > 0
            avg_ann_rate = ann_cost / ann_usg
          end
          # for each end use category, figure out the cost if using
          # the avg ann rate; add this cost to the map
          end_use_cat_types.each do |end_use_cat_type|
            cost_by_end_use[end_use_cat_type] += end_uses_table.getEndUse(end_use_fuel_type, end_use_cat_type) * avg_ann_rate
          end
        end
        # loop through the end uses and record the annual total cost based on the avg annual rate
        end_use_cat_types.each do |end_use_cat_type|
          # record the value
          end_uses_elems[end_use_map[end_use_cat_type.value]] = { value: cost_by_end_use[end_use_cat_type], units: 'dollars' }
        end
      else
        OpenStudio.logFree(OpenStudio::Error, 'openstudio.standards.qaqc.create_results', 'End-Use table not available in results; could not retrieve monthly costs by end use')
        raise 'Unable to extract simulation results; see preceding QAQC log message.'
      end

      # end end_uses
      utility_cost_elems['end_uses'] = end_uses_elems

      # end utility_costs
      annual_elems['utility_cost'] = utility_cost_elems

      # end annual
      result_elems['annual'] = annual_elems

      # monthly
      monthly_elems = {}

      # consumption
      cons_elems = {}
      # loop through all end uses
      end_use_cat_types.each do |end_use_cat|
        end_use_elems = {}
        end_use_name = end_use_map[end_use_cat.value]
        # in each end use, loop through all fuel types
        end_use_fuel_types.each do |end_use_fuel_type|
          fuel_type_elems = {}
          fuel_type_name = fuel_type_alias_map[end_use_fuel_type.value]
          ann_energy_cons = 0.0
          # in each end use, loop through months and get monthly enedy consumption
          months.each_with_index do |month, i|
            mon_energy_cons = 0.0
            val = sql.energyConsumptionByMonth(end_use_fuel_type, end_use_cat, month)
            if val.is_initialized
              mon_energy_cons = if end_use_fuel_type.valueName == 'Water'
                                  val.get
                                else
                                  monthly_consumption_j = OpenStudio::Quantity.new(val.get, joule_unit)
                                  OpenStudio.convert(monthly_consumption_j, gigajoule_unit).get.value
                                end
              ann_energy_cons += mon_energy_cons
            end
            # record the monthly value
            if end_use_fuel_type == OpenStudio::EndUseFuelType.new('Water')
              (fuel_type_elems['months'] ||= []) << { value: mon_energy_cons, units: 'm^3', month: month.value }
            else
              (fuel_type_elems['months'] ||= []) << { value: mon_energy_cons, units: 'GJ', month: month.value }
            end
          end
          # record the annual total
          fuel_type_elems['year'] = { value: ann_energy_cons, units: end_use_fuel_type.valueName == 'Water' ? 'm^3' : 'GJ' }
          # add this fuel type
          end_use_elems[fuel_type_alias_map[end_use_fuel_type.value]] = fuel_type_elems
        end
        # add this end use
        cons_elems[end_use_map[end_use_cat.value]] = end_use_elems
      end
      # end consumption
      monthly_elems['consumption'] = cons_elems

      # create a unit to use
      watt_unit = OpenStudio.createUnit('W').get
      kilowatt_unit = OpenStudio.createUnit('kW').get

      # demand
      demand_elems = {}
      # loop through all end uses
      end_use_cat_types.each do |end_use_cat|
        end_use_elems = {}
        end_use_name = end_use_map[end_use_cat.value]
        # in each end use, loop through all fuel types
        end_use_fuel_types.each do |end_use_fuel_type|
          fuel_type_elems = {}
          fuel_type_name = fuel_type_alias_map[end_use_fuel_type.value]
          ann_peak_demand = 0.0
          # in each end use, loop through months and get monthly enedy consumption
          months.each_with_index do |month, month_index|
            mon_peak_demand = 0.0
            val = sql.peakEnergyDemandByMonth(end_use_fuel_type, end_use_cat, month)
            if val.is_initialized
              mon_peak_demand_w = OpenStudio::Quantity.new(val.get, watt_unit)
              mon_peak_demand = OpenStudio.convert(mon_peak_demand_w, kilowatt_unit).get.value
            end
            # record the monthly value
            (fuel_type_elems['months'] ||= []) << { value: mon_peak_demand, units: 'kW', month: month.value }
            # if month peak demand > ann peak demand make this new ann peak demand
            if mon_peak_demand > ann_peak_demand
              ann_peak_demand = mon_peak_demand
            end
          end
          # record the annual peak demand
          fuel_type_elems['year'] = { value: ann_peak_demand, units: 'kW' }
          # add this fuel type
          end_use_elems[fuel_type_alias_map[end_use_fuel_type.value]] = fuel_type_elems
        end
        # add this end use
        demand_elems[end_use_map[end_use_cat.value]] = end_use_elems
      end
      # end demand
      monthly_elems['demand'] = demand_elems

      # end monthly
      result_elems['monthly'] = monthly_elems

      return result_elems
    end
  end
end
