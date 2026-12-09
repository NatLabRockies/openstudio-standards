# Module to apply QAQC checks to a model
module OpenstudioStandards
  module QAQC
    # @!group Weather File

    # Check the weather file design days and climate zone
    #
    # @note This is a general modeling best-practice check comparing the model's weather file,
    #   design days, and climate zone against an allowed list (@utility_name); flags default to
    #   :warning severity since a mismatch may be intentional for some project workflows.
    # @standards_reference Climate zone definitions and criteria (heating/cooling degree-day
    #   thresholds) are defined in ANSI/ASHRAE Standard 169 and reproduced in ASHRAE 90.1-2013,
    #   Normative Appendix B (e.g. Table B1-4 "International Climate Zone Definitions"); this check
    #   validates the model's assigned climate zone string against the allowed list, it does not
    #   re-derive the climate zone from weather data itself.
    # @param category [String] category to bin this check into
    # @param options [Hash] Hash with epw file as a string,
    # with child objects, 'summer' and 'winter' for each design day (strings),
    # and 'climate_zone' for the climate zone number
    # @param name_only [Boolean] If true, only return the name of this check
    # @return [OpenStudio::Attribute] OpenStudio Attribute object containing check results
    def self.check_weather_files(category, options, name_only: false)
      # summary of the check
      check_elems = OpenStudio::AttributeVector.new
      check_elems << OpenStudio::Attribute.new('name', 'Weather Files')
      check_elems << OpenStudio::Attribute.new('category', category)
      check_elems << OpenStudio::Attribute.new('description', "Check weather file, design days, and climate zone against #{@utility_name} list of allowable options.")

      # stop here if only name is requested this is used to populate display name for arguments
      if name_only == true
        results = []
        check_elems.each do |elem|
          results << elem.valueAsString
        end
        return results
      end

      check_method = 'check_weather_files'

      begin
        # get weather file
        model_epw = nil
        if @model.getWeatherFile.url.is_initialized
          raw_epw = @model.getWeatherFile.url.get
          end_path_index = raw_epw.rindex('/')
          model_epw = raw_epw.slice!(end_path_index + 1, raw_epw.length) # everything right of last forward slash
        end

        # check design days (model must have one or more of the required summer and winter design days)
        # get design days names from model
        model_summer_dd_names = []
        model_winter_dd_names = []
        @model.getDesignDays.each do |design_day|
          if design_day.dayType == 'SummerDesignDay'
            model_summer_dd_names << design_day.name.to_s
          elsif design_day.dayType == 'WinterDesignDay'
            model_winter_dd_names << design_day.name.to_s
          else
            puts "unexpected day type of #{design_day.dayType} wont' be included in check"
          end
        end

        # find matching weather file from options, as well as design days and climate zone
        if options.key?(model_epw)
          required_summer_dd = options[model_epw]['summer']
          required_winter_dd = options[model_epw]['winter']
          valid_climate_zones = [options[model_epw]['climate_zone']]

          # check for intersection betwen model valid design days
          summer_intersection = (required_summer_dd & model_summer_dd_names)
          winter_intersection = (required_winter_dd & model_winter_dd_names)
          if summer_intersection.empty? && !required_summer_dd.empty?
            check_elems << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Didn't find any of the expected summer design days for #{model_epw}",
              object_type: 'WeatherFile',
              object_name: model_epw,
              check_method: check_method
            ).to_attribute
          end
          if winter_intersection.empty? && !required_winter_dd.empty?
            check_elems << OpenstudioStandards::QAQC::QAQCFlag.new(
              severity: :warning,
              message: "Didn't find any of the expected winter design days for #{model_epw}",
              object_type: 'WeatherFile',
              object_name: model_epw,
              check_method: check_method
            ).to_attribute
          end

        else
          check_elems << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :warning,
            message: "#{model_epw} is not a an expected weather file.",
            object_type: 'WeatherFile',
            object_name: model_epw,
            check_method: check_method
          ).to_attribute
          check_elems << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :warning,
            message: "Model doesn't have expected epw file, as a result can't validate design days.",
            object_type: 'WeatherFile',
            object_name: model_epw,
            check_method: check_method
          ).to_attribute
          valid_climate_zones = []
          options.each do |lookup_epw, value|
            valid_climate_zones << value['climate_zone']
          end
        end

        # get ashrae climate zone from model
        model_climate_zone = nil
        @model.getClimateZones.climateZones.each do |climate_zone|
          if climate_zone.institution == 'ASHRAE'
            model_climate_zone = climate_zone.value
            next
          end
        end
        if model_climate_zone == ''
          check_elems << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :warning,
            message: "The model's ASHRAE climate zone has not been defined. Expected climate zone was #{valid_climate_zones.uniq.join(',')}.",
            object_type: 'ClimateZone',
            object_name: @model.getBuilding.name.to_s,
            check_method: check_method,
            expected_value: valid_climate_zones.uniq.join(',')
          ).to_attribute
        elsif !valid_climate_zones.include?(model_climate_zone)
          check_elems << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :warning,
            message: "The model's ASHRAE climate zone was #{model_climate_zone}. Expected climate zone was #{valid_climate_zones.uniq.join(',')}.",
            object_type: 'ClimateZone',
            object_name: @model.getBuilding.name.to_s,
            check_method: check_method,
            actual_value: model_climate_zone,
            expected_value: valid_climate_zones.uniq.join(',')
          ).to_attribute
        end
      rescue StandardError => e
        # brief description of ruby error
        check_elems << OpenstudioStandards::QAQC::QAQCFlag.from_exception(e, check_method: check_method).to_attribute

        # backtrace of ruby error for diagnostic use
        if @error_backtrace
          check_elems << OpenstudioStandards::QAQC::QAQCFlag.new(
            severity: :info,
            message: e.backtrace.join("\n").to_s,
            check_method: check_method
          ).to_attribute
        end
      end

      # add check_elms to new attribute
      check_elem = OpenStudio::Attribute.new('check', check_elems)

      return check_elem
    end
  end
end
