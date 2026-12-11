module BTAP
  class Costing

    # Class to initialize BTAP Costing.
    # @param costs_csv   [String] Path to custom costing.
    # @param factors_csv [String] Path to custom localization factors.
    # @param attributes  [BTAP::Atributes] Methods and helpers for model
    #                                      attributes, mostly envelopes and
    #                                      constructions.
    def initialize(costs_csv: nil, factors_csv: nil, attributes:)
      @costing_database = Database.instance
      @attributes       = attributes

      # If the path for custom costing is defined, use custom costing.
      if (not costs_csv.nil?) and File.exist?(costs_csv)
        Paths.costs_path = costs_csv
      end

      # If the path for custom factors is defined, use custom factors.
      if (not factors_csv.nil?) and File.exist?(factors_csv)
        Paths.costs_local_factors_path = factors_csv
      end

      @costing_database.load_costs
    end

    def cost_audit_all(model:,
                       prototype_creator:,
                       envelope_costing: true,
                       lighting_costing: true,
                       boilers_costing: true,
                       chillers_costing: true,
                       cooling_towers_costing: true,
                       shw_costing: true,
                       ventilation_costing: true,
                       zone_system_costing: true,
                       renewables_costing: true,
                       thermal_bridging_costing: @attributes.tbd_enabled,
                       template_type: nil)

      @costing_report = {}

      # Use the closest city.
      closest_loc = get_closest_cost_location(model.getWeatherFile.latitude, model.getWeatherFile.longitude)
      @costing_report['city'] = closest_loc['city']
      @costing_report['province_state'] = closest_loc['province_state']

      # Create an array to collect costed item information. First element is the
      # costing location.
      @cost_items = {
        'City'     => closest_loc['city'],
        'Province' => closest_loc['province_state'],
        'Items'    => []
      }

      # Create nested hashes for each category of costing.
      @costing_report['envelope'] = {}
      @costing_report['lighting'] = {}
      @costing_report['lighting']['daylighting_sensor_control'] = []
      @costing_report['lighting']['led_lighting'] = []
      @costing_report['heating_and_cooling'] = {}
      @costing_report['heating_and_cooling']['plant_equipment'] = []
      @costing_report['heating_and_cooling']['zonal_systems'] = []
      @costing_report['shw'] = {}
      @costing_report['ventilation'] = {}
      @costing_report['renewables'] = {}
      @costing_report['renewables']['pv'] = []
      @costing_report['totals'] = {}

      # Check to see if standards building type and the number of stories has
      # been defined. The former may be omitted in the future.
      if model.getBuilding.standardsBuildingType.empty? or model.getBuilding.standardsNumberOfAboveGroundStories.empty?
        raise("Building information is not complete, please ensure that the standardsBuildingType and standardsNumberOfAboveGroundStories are entered in the model. ")
      end

      # Each audit is run within the costing category it is totalled under so
      # that every item it records in btap_items.json is tagged with it.
      envCost             = envelope_costing         ? with_cost_tags('envelope')         { self.cost_audit_envelope }                            : 0.0
      thermalBridgingCost = thermal_bridging_costing ? with_cost_tags('thermal_bridging') { self.cost_audit_thermal_bridging }                    : 0.0
      lgtCost             = lighting_costing         ? with_cost_tags('lighting')         { self.cost_audit_lighting(model, prototype_creator) }  : 0.0
      boilerCost          = boilers_costing          ? with_cost_tags('heating_cooling')  { self.boiler_costing(model, prototype_creator) }       : 0.0
      chillerCost         = chillers_costing         ? with_cost_tags('heating_cooling')  { self.chiller_costing(model, prototype_creator) }      : 0.0
      coolingTowerCost    = cooling_towers_costing   ? with_cost_tags('heating_cooling')  { self.coolingtower_costing(model, prototype_creator) } : 0.0
      shwCost             = shw_costing              ? with_cost_tags('shw')              { self.shw_costing(model, prototype_creator) }          : 0.0
      ventCost            = ventilation_costing      ? with_cost_tags('ventilation')      { self.ventilation_costing(model, prototype_creator) }  : 0.0
      zonalSystemCost     = zone_system_costing      ? with_cost_tags('heating_cooling')  { self.zonalsys_costing(model, prototype_creator) }     : 0.0
      pvGroundCost        = renewables_costing       ? with_cost_tags('renewables')       { self.cost_audit_pv_ground(model) }                    : 0.0

      @costing_report["totals"] = {
        'envelope'            => envCost.round(0),
        'thermal_bridging'    => thermalBridgingCost.round(0),
        'lighting'            => lgtCost.round(0),
        'heating_and_cooling' => (boilerCost + chillerCost + coolingTowerCost + zonalSystemCost).round(0),
        'shw'                 => shwCost.round(0),
        'ventilation'         => ventCost.round(0),
        'renewables'          => pvGroundCost.round(0),
        'grand_total'         => (
          envCost + thermalBridgingCost + lgtCost + boilerCost + chillerCost + coolingTowerCost + shwCost + ventCost +
          zonalSystemCost + pvGroundCost).round(0)
      }

      return @costing_report, @cost_items
    end

    # Applies regional cost factors to a material and labour cost.
    # @param mat_cost [Float] Material cost.
    # @param lab_cost [Float] Labour cost.
    # @param reg_mat [Float] Regional material cost factor (percent).
    # @param reg_lab [Float] Regional labour cost factor (percent).
    # @return [Float] The localized total cost.
    def localize_cost(mat_cost, lab_cost, reg_mat, reg_lab)
      return mat_cost * reg_mat / 100.0 + lab_cost * reg_lab / 100.0
    end

    # Returns the autosized value of a field of a model object if the field
    # is autosized, otherwise the hard sized value.
    # @param object [OpenStudio::Model::ModelObject]
    # @param field [String] Field name as used in the OpenStudio getters,
    #   e.g. 'NominalCapacity' for isNominalCapacityAutosized,
    #   autosizedNominalCapacity and nominalCapacity.
    # @return [Float]
    def get_sized_value(object, field)
      if object.send("is#{field}Autosized")
        return object.send("autosized#{field}").to_f
      end

      return object.send(field[0].downcase + field[1..]).to_f
    end

    # Get the material and labour cost of a material given a hash from the
    # costing database.
    # @param materialType [String]
    # @param materialHash [Hash]
    # @param multiplier   [Float]
    # @return [Array([Float], [Float])] Material cost, labour cost.
    def get_material_cost_by_id(material_type, material_hash, multiplier)
      costing_data = @costing_database['costs'][material_hash['id']]
      unless costing_data.nil?

        # Get cost information from lookup and adjust for material and labour
        # costs.
        mat_mult      = material_hash['material_mult'] || 1.0
        lab_mult      = material_hash['labour_mult']   || 1.0
        material_cost = costing_data['materialOpCost'] * multiplier * mat_mult
        labour_cost   = costing_data['laborOpCost']    * multiplier * lab_mult
        return material_cost, labour_cost
      end
      raise("Material #{material_type} with id #{material_hash['id']} could not be found in the costing database.")
    end

    # Get the regional material, installation and total cost factors for a
    # material. Factors depend only on the location and the first two
    # characters of the material id, so results are cached on those.
    # @param province_state [String]
    # @param city [String]
    # @param material [Hash] Costing database row with an 'id'.
    # @return [Array] material, installation and total factors (percent).
    def get_regional_cost_factors(province_state, city, material)
      prefix_id = material['id'][0..1]
      @regional_cost_factors ||= {}
      cache_key = [province_state, city, prefix_id]
      cached = @regional_cost_factors[cache_key]
      return cached.dup unless cached.nil?

      @costing_database['localization_factors'].each do |code|
        if code['province_state'] == province_state && code['city'] == city && code['code_prefix'] == prefix_id
          factors = [code['material'], code['installation'], code['total']]
          @regional_cost_factors[cache_key] = factors
          return factors.dup
        end
      end
      error = [material, "Could not find regional adjustment factor for material used in #{city}, #{province_state}."]
      @costing_database['db_errors'] << error unless @costing_database['db_errors'].include?(error)
      return 100.0, 100.0, 100.0
    end

    # Get the regional factors used for HVAC equipment: mechanical factors
    # (from a GasBoilers row) and electrical factors (from a BOX row).
    # @return [Array] regional_material, regional_installation, reg_mat_elec, reg_lab_elec
    def get_hvac_regional_factors
      materials_hvac = @costing_database['materials_hvac']
      mech_material = materials_hvac.find { |data| data['Material'] == 'GasBoilers' }
      elec_material = materials_hvac.find { |data| data['Material'].to_s.upcase == 'BOX' && data['Size'] == 1 }
      regional_material, regional_installation = get_regional_cost_factors(@costing_report['province_state'], @costing_report['city'], mech_material)
      reg_mat_elec, reg_lab_elec = get_regional_cost_factors(@costing_report['province_state'], @costing_report['city'], elec_material)
      return regional_material, regional_installation, reg_mat_elec, reg_lab_elec
    end

    # Enter in [latitude, longitude] for each loc and this method will return the distance.
    def distance(loc1, loc2)
      rad_per_deg = Math::PI / 180 # PI / 180
      rkm = 6371 # Earth radius in kilometers
      rm = rkm * 1000 # Radius in meters

      dlat_rad = (loc2[0] - loc1[0]) * rad_per_deg # Delta, converted to rad
      dlon_rad = (loc2[1] - loc1[1]) * rad_per_deg

      lat1_rad, lon1_rad = loc1.map { |i| i * rad_per_deg }
      lat2_rad, lon2_rad = loc2.map { |i| i * rad_per_deg }

      a = Math.sin(dlat_rad / 2) ** 2 + Math.cos(lat1_rad) * Math.cos(lat2_rad) * Math.sin(dlon_rad / 2) ** 2
      c = 2 * Math::atan2(Math::sqrt(a), Math::sqrt(1 - a))
      rm * c # Delta in meters
    end

    def get_closest_cost_location(lat, long)
      dist = Float::INFINITY
      closest_loc = nil
      # province_state	city	latitude	longitude	source
      @costing_database['locations'].each do |location|
        if distance([lat, long], [location['latitude'], location['longitude']]) < dist
          closest_loc = location
          dist = distance([lat, long], [location['latitude'], location['longitude']])
        end
      end
      return closest_loc
    end

    # This adds costed items to the array of costed items which end up in
    # btap_items.json. Note that the array this method uses is created in the
    # cost_audit_all method. The array is created with an initial element that
    # contains the city and province whose localiazation factors are used for
    # costing.
    # @param id [String]  The costing database id for the item being costed.
    # @param quantity [Float] The total amount of the item being costed in
    #   whatever units the item is costed in. This should include all multiplier
    #   used to determine this cost (e.g. such as thermal_zone multipliers).
    #   As an example, if 32 ft. of wire were required for a piece of equipment
    #   used in a thermal zone with a multiplier of 10, the quantity would be
    #   3.2 (32 ft. * 10 / 100 since wire is costed per 100 ft.). The quantity
    #   is multiplied by the multipliers of enclosing scaled_cost blocks.
    #
    # @param material_mult [Float] The multiplier used to estimate the cost
    #   of an item from the base cost. For example, high efficiency SHW tanks
    #   are estimated to cost 30% higher than regular SHW tanks so the cost of
    #   these tanks are calculated by the cost * 1.3. Thus, the material_mult
    #   for high efficiency tanks would be 1.3. This is defauted to 1.0 if it is
    #   not provided.
    #
    # @param labour_mult [Float] Similar to material_mult only applied to labour
    #   costs. The labour_mult can be different than the material_mult. This is
    #   defaulted to 1.0 if it is not provided.
    #
    # @param equip_mult [Float] Similar to material_mult and labour_mult only
    #   for equipment. Set to 0.0 if the equipment cost of the item is not
    #   included in costing.
    #
    # @param tags [Array[String]] This is an array which links the costed
    #   item to a component of the model that is being costed.  For example,
    #   a material_id related to a boiler pump might have tags like ["boiler",
    #   "pump"]. Tags of the current costing context (see with_cost_tags) are
    #   added to these, the first of which is the item's costing category.
    #
    # @param interpolation_mult [Float] Weight of the item in an interpolated
    #   cost (see BTAP::LinearRegression.interpolate), e.g. an envelope
    #   construction costed between the database constructions with the
    #   nearest RSIs. 1.0 if the cost is not interpolated.
    #
    # @param localize [Boolean] Whether the regional cost factors are applied
    #   to the item's cost. False for costs that are national estimates.
    def add_costed_item(material_id:,
                        quantity:,
                        material_mult: 1.0,
                        labour_mult: 1.0,
                        equip_mult: 1.0,
                        interpolation_mult: 1.0,
                        localize: true,
                        tags: [])

      # Do some error handling for the tags argument.
      tags_out = [tags] if tags.kind_of?(String)
      tags_out = tags if tags.kind_of?(Array)

      # Validate the type of the arguments.
      if (tags_out.kind_of?(Array) == false)
        raise("The tags for the item #{material_id} were not properly defined.  Please search for where the item is being added to the @cost_items hash via the add_costed_item method and correct the entry.")
      end

      if (material_id.kind_of?(String) == false)
        raise("The material_id for the item #{material_id} is not a string.  Please search for where the item is being added to the @cost_items hash via the add_costed_item method and correct the entry.")
      end

      if (quantity.kind_of?(Float) == false)
        raise("The quantity for the item #{material_id} is not a float.  Please search for where the item is being added to the @cost_items hash via the add_costed_item method and correct the entry.")
      end

      if (material_mult.kind_of?(Float) == false)
        raise("The material_mult for the item #{material_id} is not a float.  Please search for where the item is being added to the @cost_items hash via the add_costed_item method and correct the entry.")
      end

      if (labour_mult.kind_of?(Float) == false)
        raise("The labour_mult for the item #{material_id} is not a float.  Please search for where the item is being added to the @cost_items hash via the add_costed_item method and correct the entry.")
      end

      if (equip_mult.kind_of?(Float) == false)
        raise("The equip_mult for the item #{material_id} is not a float.  Please search for where the item is being added to the @cost_items hash via the add_costed_item method and correct the entry.")
      end

      if (interpolation_mult.kind_of?(Float) == false)
        raise("The interpolation_mult for the item #{material_id} is not a float.  Please search for where the item is being added to the @cost_items hash via the add_costed_item method and correct the entry.")
      end

      unless [true, false].include?(localize)
        raise("The localize flag for the item #{material_id} is not a boolean.  Please search for where the item is being added to the @cost_items hash via the add_costed_item method and correct the entry.")
      end

      return if @cost_items.nil?

      # Add the costed item to the output output hash.
      @cost_items['Items'] << {
        'id'             => material_id,
        'quantity'       => quantity * cost_scale,
        'material_mult'  => material_mult,
        'labour_mult'    => labour_mult,
        'equipment_mult' => equip_mult,
        'interpolation_mult' => interpolation_mult,
        'localize'       => localize,
        'tags'           => (cost_context_tags + tags_out).uniq
      }
    end

    # Records a costing database row (e.g. a row of the materials_hvac sheet)
    # as a costed item, using the row's material and labour multipliers.
    # @param material_hash [Hash] Costing database row with an 'id'.
    # @param quantity [Numeric] Number of units costed (including all
    #   multipliers applied to the unit cost, other than those applied with
    #   scaled_cost).
    # @param tags [Array<String>]
    # @param material_scale [Float] Additional multiplier applied to the
    #   material cost on top of the row's material_mult.
    # @param include_equipment [Boolean] Whether the equipment cost of the item
    #   was included in the calculated cost.
    # @param interpolation_mult [Float] See add_costed_item.
    # @param localize [Boolean] See add_costed_item.
    def add_costed_material(material_hash, quantity, tags: [], material_scale: 1.0, include_equipment: false,
                            interpolation_mult: 1.0, localize: true)
      return if quantity.to_f.zero? || interpolation_mult.to_f.zero?

      add_costed_item(material_id:   material_hash['id'].to_s,
                      quantity:      quantity.to_f,
                      material_mult: (material_hash['material_mult'] || 1.0).to_f * material_scale.to_f,
                      labour_mult:   (material_hash['labour_mult'] || 1.0).to_f,
                      equip_mult:    include_equipment ? 1.0 : 0.0,
                      interpolation_mult: interpolation_mult.to_f,
                      localize:      localize,
                      tags:          tags)
    end

    # Returns the localized cost of a quantity of a costing database row and
    # records it as a costed item. Equipment costs are not included.
    # @param material_hash [Hash] Costing database row with an 'id'.
    # @param reg_mat [Float] Regional material cost factor (percent).
    # @param reg_lab [Float] Regional labour cost factor (percent).
    # @param quantity [Numeric] Number of units costed.
    # @param tags [Array<String>]
    # @param material_scale [Float] Additional multiplier applied to the
    #   material cost.
    # @return [Float] The localized total cost.
    def cost_material(material_hash, reg_mat, reg_lab, quantity: 1.0, tags: [], material_scale: 1.0)
      mat_cost, lab_cost = get_material_cost_by_id(material_hash['description'], material_hash, quantity.to_f)
      add_costed_material(material_hash, quantity, tags: tags, material_scale: material_scale)
      return localize_cost(mat_cost * material_scale, lab_cost, reg_mat, reg_lab)
    end

    # Tags every costed item recorded within the block (in addition to its own
    # tags). Used to attribute items to a costing category.
    # @param tags [Array<String>]
    # @return The block's return value.
    def with_cost_tags(*tags)
      (@cost_context_tags ||= []).push(tags)
      return yield
    ensure
      @cost_context_tags.pop
    end

    # Returns the cost returned by the block multiplied by mult, and multiplies
    # the quantity of every costed item recorded within the block by mult. Use
    # it wherever a cost is multiplied (e.g. by a zone multiplier or a number
    # of units) so that the cost and its costed items are scaled by the same
    # multiplier, in a single place. Scales nest.
    # @param mult [Numeric]
    # @return [Numeric, Array] The block's cost multiplied by mult. If the block
    #   returns an array, its first element is the cost and the other elements
    #   are returned unchanged.
    def scaled_cost(mult)
      (@cost_scales ||= []).push(mult.to_f)
      result = yield
      return [result[0] * mult, *result[1..]] if result.is_a?(Array)

      return result * mult
    ensure
      @cost_scales.pop
    end

    # @return [Float] Product of the multipliers of the enclosing scaled_cost
    #   blocks, applied to the quantity of every costed item.
    def cost_scale
      return (@cost_scales || []).inject(1.0, :*)
    end

    # @return [Array<String>] Tags applied to all items recorded in the
    #   current context.
    def cost_context_tags
      return (@cost_context_tags || []).flatten
    end

    # This method takes the list of costed items in the building generated with
    # the help of the above add_costed_item method and finds the costs for the
    # list of items.
    # @param btap_items [Array[Hash]] This array contains all the items that
    #   must be costed. The first element of the array is:
    #     {
    #       City:     [String] City used for cost lacalization factor
    #       Province: [String] Province used for cost localization factor
    #     }
    #   The remaining arrays look like:
    #     {
    #       id:       [String] ID of the coested item in question.
    #       quantity: [Float]  Amount of costed item (should include all
    #         multipliers except localization factors, material_mult,
    #         labour_mult, equipment_mult).
    #
    #       material_mult: [Float] Material multiplier from cost spreadsheet used
    #         mainly for higher performance equipment (for example, regular and
    #         high performance boilers share the same id but high performance
    #         boilers have a material_mult of around 1.3-that is they are
    #         estimated to be 1.3 times as expensive as regular boilers).
    #
    #       labour_mult: [Float] Same idea as material_mult only for labour
    #         (often this will be 1.0 even if material_mult is something else).
    #
    #       equipment_mult: [Float] Same idea as labour_mult only for equipment.
    #         0.0 if the equipment cost of the item is not included in costing.
    #
    #       interpolation_mult: [Float] Weight of the item in an interpolated
    #         cost (1.0 if not interpolated).
    #
    #       localize: [Boolean] Whether localization factors are applied to the
    #         item (false for national estimates). Defaults to true.
    #
    #       tags: [Array[String]] An array of strings used to define what
    #         part of the building is being costed (e.g. an component for
    #         a ccashp might have these tags: "Ventilation", "CCASHP",
    #         "ccashp_condensor")
    #     }
    #
    # @param custom_costing [Hash{String=>Hash}] A custom costing database if
    #   you do not want to use the default one. This must have the same format
    #   as @costing_database['costs'], i.e. cost rows by id.
    #
    # @param custCity [String] A custom cost localization city if you do not
    #   want to use the one in the first item in the btap_itmes hash.
    #
    # @param custProvince [String] A custom cost localization province if you do
    #   not want to use the one in the first item in the btap_items hash.
    #
    # @return [Hash] A hash containing these summary costs:
    #   {
    #     envelope: [Float] Building envelope costs (to 2 decimal places).
    #     thermal_bridging: [Float] Thermal bridging costs (to 2 decimal places).
    #     lighting: [Float] Ligting costs (to 2 decimal places).
    #     heating_and_cooling: [Float] Heating and cooling costs (not related to
    #       ventilation) (to 2 decimal places).
    #
    #     shw:         [Float] Service hot water costs (to 2 decimal places).
    #     ventilation: [Float] Ventilation (including ventilation air heating
    #       and cooling) costs (to 2 decimal places).
    #     renewables:  [Float] Renewable energy costs (to 2 decimal places).
    #
    #     grand_total: [Float] Total costs (to 2 decimal places).
    #   }
    def cost_list_items(btap_items:, custom_costing: nil, custCity: nil, custProvince: nil)

      # Check if costing is for a custom city and province. If not use the city
      # and province found in the first entry of the array of costed items.
      if custCity.nil? || custProvince.nil?
        costCity     = btap_items['City'].to_s
        costProvince = btap_items['Province'].to_s
      else
        costCity     = custCity
        costProvince = custProvince
      end

      totCost      = 0.0
      envCost      = 0.0
      tbCost       = 0.0
      lightCost    = 0.0
      heatCoolCost = 0.0
      shwCost      = 0.0
      ventCost     = 0.0
      renewCost    = 0.0

      custom_costing.nil? ? costingDB = @costing_database['costs'] : costingDB = custom_costing

      btap_items['Items'].each do |costing_item|

        # Look for the costing information for the piece of equipment in the costing database.
        costing_data = costingDB[costing_item['id'].to_s]

        # If no costing information is found then return an error.
        if costing_data.nil?
          raise "Error: no costing information available for material id #{costing_item['id']}!"
        elsif costing_data['materialOpCost'].nil? && costing_data['laborOpCost'].nil?

          # This is a stub for some work that needs to be done to account for
          # equipment costing. For now this is zeroed out. A similar test is
          # done on reading the data from the database and collected in the
          # error file when the costing database is generated.
          raise "Error: costing information for material id #{costing_item['id']} is nil.  Please check costing data."
        end

        costing_data['equipmentOpCost'].nil? ? equip_base_cost = 0.0 : equip_base_cost =
          costing_data['equipmentOpCost'].to_f
        costing_data['materialOpCost'].nil? ? mat_base_cost    = 0.0 : mat_base_cost   =
          costing_data['materialOpCost'].to_f
        costing_data['laborOpCost'].nil? ? lab_base_cost       = 0.0 : lab_base_cost   =
          costing_data['laborOpCost'].to_f

        # The costs from the costing database are US national average costs
        # (for placeholder costs) or whatever is in the 'province_state' and
        # 'city' fields (for custom costs). These costs need to be adjusted
        # to reflect the costs expected in the location of interest. The
        # 'get_regional_cost_factors' method finds the appropriate cost
        # adjustment factors.
        # Items that are not localized (e.g. national estimates) are costed at
        # 100% of their base cost.
        if costing_item['localize'] == false
          mat_mult, inst_mult, eq_mult = 100.0, 100.0, 100.0
        else
          mat_mult, inst_mult, eq_mult = get_regional_cost_factors(costProvince, costCity, costing_item)
        end

        if mat_mult.nil? || inst_mult.nil?
          raise("Error: no localization information available for material id #{costing_item['material_id']}!")
        end

        # Get any associated material or labour multiplier for the equipment
        # present in the 'materials_hvac' sheet in the costing spreadsheet.
        costing_item['material_mult'].to_f  == 0 ? mat_quant = 1.0 : mat_quant = costing_item['material_mult'].to_f
        costing_item['labour_mult'].to_f    == 0 ? lab_quant = 1.0 : lab_quant = costing_item['labour_mult'].to_f
        # An equipment_mult of 0 means equipment costs were not included.
        eq_quant = costing_item['equipment_mult'].nil? ? 1.0 : costing_item['equipment_mult'].to_f

        # Calculate the adjusted material and labour costs.
        mat_cost = mat_base_cost   * (mat_mult / 100.0)  * mat_quant
        lab_cost = lab_base_cost   * (inst_mult / 100.0) * lab_quant
        eq_cost  = equip_base_cost * (eq_mult / 100.0)   * eq_quant

        # Weight of the item in an interpolated cost (1.0 if not interpolated).
        interp_quant = costing_item['interpolation_mult'].nil? ? 1.0 : costing_item['interpolation_mult'].to_f

        # Calculate the total item cost.
        item_cost = (mat_cost + lab_cost + eq_cost)*(costing_item["quantity"].to_f)*interp_quant

        # Add cost to sub-type counters.
        envCost      += item_cost unless (costing_item['tags'].select { |data| data.to_s.upcase == "ENVELOPE" }).empty?
        tbCost       += item_cost unless (costing_item['tags'].select { |data| data.to_s.upcase == "THERMAL_BRIDGING" }).empty?
        lightCost    += item_cost unless (costing_item['tags'].select { |data| data.to_s.upcase == "LIGHTING" }).empty?
        heatCoolCost += item_cost unless (costing_item['tags'].select { |data|
          data.to_s.upcase == "HEATING_COOLING" }).empty?
        shwCost      += item_cost unless (costing_item['tags'].select { |data| data.to_s.upcase == "SHW" }).empty?
        ventCost     += item_cost unless (costing_item['tags'].select { |data|
          data.to_s.upcase == "VENTILATION" }).empty?
        renewCost    += item_cost unless (costing_item['tags'].select { |data| data.to_s.upcase == "RENEWABLES" }).empty?
        totCost      += item_cost
      end

      # Create and return hash containing costing results.
      costRetHash = {
        'envelope'            => envCost.round(2),
        'thermal_bridging'    => tbCost.round(2),
        'lighting'            => lightCost.round(2),
        'heating_and_cooling' => heatCoolCost.round(2),
        'shw'                 => shwCost.round(2),
        'ventilation'         => ventCost.round(2),
        'renewables'          => renewCost.round(2),
        'grand_total'         => totCost.round(2)
      }
      return costRetHash
    end
  end
end
