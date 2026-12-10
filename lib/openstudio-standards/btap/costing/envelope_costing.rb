module BTAP
  class Costing
    def cost_audit_envelope

      # Populate the `costing_report` hash to report costing details per surface
      # type.
      @attributes.surface_types.each do |surface_type|
        @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_cost"]        = 0.0
        @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_area_m2"]     = 0.0
        @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_cost_per_m2"] = 0.0
      end

      # Cost all the constructions found by BTAP Attributes.
      @attributes.constructions.each_value do |construction|
        cost_envelope_construction(construction, @costing_report['province_state'], @costing_report['city'])
      end

      @costing_report["envelope"]["surface_type_costs"] = []
      @costing_report["envelope"]["construction_costs"] = {}

      total_envelope_cost = 0
      exterior_wall_items = []
      @attributes.surface_types.each do |surface_type|
        unless @attributes.surface_types_to_construction_tallies[surface_type].empty?
          @attributes.surface_types_to_construction_tallies[surface_type].each_pair do |construction_name, tallies|

            # Tallies collect surface areas for all surfaces in a type that
            # contain the same construction. More than one construction can be
            # present in the case of custom building types.
            total_area         = tallies["area"]
            construction       = @attributes.constructions[construction_name]
            rsi                = construction["rsi"]
            surface_is_glazing = construction["type"] == "glazing"

            # Use the cost_range_array to interpolate the estimated cost for the
            # RSI of the current surface.
            cost_range_array = construction["subsets"].map { |subset| [subset["rsi"], subset["cost"]] }
            cost, notes = BTAP::LinearRegression.interpolate(x_y_array: cost_range_array, x2: rsi)

            # Calculate SHGC/film cost.
            film_cost = 0.0
            if construction["type"] == "glazing"

              # Get the closest value in materials_glazing sheet of SolarFilms.
              material_row = @costing_database["materials_glazing"].select { |row|
                row['material_type'] == 'Solarfilms' }.min_by {|row|
                  (construction["shgc"].to_f - row['solar_heat_gain_coefficient']).abs}

              standard_film_cost = get_material_cost_by_id(material_row['description'], material_row, 1.0)
              regional_factors   = get_regional_cost_factors(
                @costing_report['province_state'],
                @costing_report['city'],
                material_row)

              # Multiply regional cost and sum costs. Zip adds the arrays
              # together, map multiplies each row and divides by 100.0 since the
              # regional factor is a percentage.
              film_cost = standard_film_cost.zip(regional_factors).map { |cost,region_factor|
                cost * region_factor / 100.0 }.inject(0, :+)
            end

            total_area_feet      = (OpenStudio.convert(total_area, "m^2", "ft^2").get).to_f
            total_cost           = (cost + film_cost) * total_area_feet

            # Record the materials of the subsets the cost was interpolated
            # from, weighted by their contribution to the interpolated cost.
            items = envelope_construction_items(construction, cost_range_array, rsi, total_area_feet)
            tags = [surface_type, construction_name]
            items.each do |material, quantity|
              add_costed_material(material, quantity, tags: tags, include_equipment: true)
            end
            add_costed_material(material_row, total_area_feet, tags: tags + ["solar_film"]) if surface_is_glazing
            exterior_wall_items.concat(items) if surface_type == "ExteriorWall"
            total_envelope_cost += total_cost

            # Bin the cost to tally it up per-construction later.
            tallies["cost"] = total_cost

            # Bin the costing by construction type and rsi.
            @costing_report["envelope"]["surface_type_costs"] << {
              "construction_name" => construction_name,
              "surface_type"      => surface_type,
              "conductance"       => rsi.round(3),
              "area"              => total_area.round(2),
              "cost"              => total_cost.round(2),
              "cost_per_area"     => (total_cost / total_area).round(2),
              "notes"             => notes
            }

            @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_cost"]    += total_cost
            @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_area_m2"] += total_area
          end
          @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_cost_per_m2"] = (
            @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_cost"] /
            @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_area_m2"])

          if @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_cost_per_m2"].nan?
            @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_cost_per_m2"] = 0.0
          end
        end
      end

      # Bin costs by entire constructions.
      @attributes.surface_types_to_construction_tallies.values.filter {|tallies| not tallies.empty?}.each do |entry|
        entry.each_pair do |construction_name, tallies|
          if @costing_report["envelope"]["construction_costs"].has_key?(construction_name)
            bin                  = @costing_report["envelope"]["construction_costs"][construction_name]
            bin["area"]          = (bin["area"] + tallies["area"]).round(2)
            bin["cost"]          = (bin["cost"] + tallies["cost"]).round(2)
            bin["cost_per_area"] = (bin["cost"] / bin["area"]).round(2)
          else
            @costing_report["envelope"]["construction_costs"][construction_name] = {
              "conductance"   => @attributes.constructions[construction_name]["rsi"].round(3),
              "area"          => tallies["area"].round(2),
              "cost"          => tallies["cost"].round(2),
              "cost_per_area" => (tallies["cost"] / tallies["area"]).round(2)
            }
          end
        end
      end

      # Parapets aren't explicitly modeled in an OpenStudio model. If TBD was
      # run, account for parapets by taking the calculated parapet length and
      # multiply it by 1m to factor it into the total cost. So, take the cost of
      # the exterior walls per m^2 and multiply it buy the total parapet length.
      if @attributes.tbd_enabled
        wall_cost_per_m2 = @costing_report["envelope"]["exterior_wall_cost_per_m2"]
        parapet_length = @attributes.tbd_edge_tallies["parapet"].values.first
        parapet_cost = parapet_length * wall_cost_per_m2
        wall_area_m2 = @costing_report["envelope"]["exterior_wall_area_m2"]
        if wall_area_m2 > 0.0
          exterior_wall_items.each do |material, quantity|
            add_costed_material(material, quantity * parapet_length / wall_area_m2,
                                tags: ["parapet"], include_equipment: true)
          end
        end
        @costing_report["envelope"]["parapet_cost"] = parapet_cost.round(2)
        total_envelope_cost += parapet_cost
      end

      # When using thermal bridging it may create too demanding of a model, or
      # when data is insufficient, some R-factors will be outside of the data
      # and BTAP::LinearRegression will refuse to extrapolate beyond its default
      # range. If that occured, don't raise an error but add a really high
      # number to the envelope cost to make the user aware of what happened.
      if BTAP::LinearRegression.extrapolation_boundaries_exceeded?
        revolutionary_engineering_technology_fudge_factor = 1000000000000
        total_envelope_cost += revolutionary_engineering_technology_fudge_factor
        @costing_report["envelope"]["unrealistic_construction_cost"] = revolutionary_engineering_technology_fudge_factor
        @costing_report["envelope"]["unrealistic_construction_note"] = \
          "Could not extrapolate beyond the given range. The given model might be unrealistic to build because no " \
          "constructions exist in the database with the given heat transfer requirements. This could be that the " \
          "thermal bridging module created too demanding of a model given the performance constraints. Try changing " \
          "the `tbd_option` parameter in your run options."
      end

      # The following attribute establishes for sure whether the TBD module
      # was able to produce all compliant constructions when uprating.
      unless @attributes.tbd_compliance.nil?
        @costing_report["envelope"]["tbd_compliance"] = @attributes.tbd_compliance
      end

      # Round everything at the end.
      @attributes.surface_types.each do |surface_type|
        @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_cost"] = \
          @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_cost"].round(2)
        @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_area_m2"] = \
          @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_area_m2"].round(2)
        @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_cost_per_m2"] = \
          @costing_report["envelope"]["#{@attributes.surface_types_to_snake[surface_type]}_cost_per_m2"].round(2)
      end

      @costing_report["envelope"]["total_envelope_cost"] = total_envelope_cost.to_f.round(2)
      puts "\nEnvelope costing data successfully generated. Total envelope cost is $#{total_envelope_cost.to_f.round(2)}"

      return total_envelope_cost
    end

    # Material layers costed for a construction, i.e. the layers of the
    # subsets its cost is interpolated from, with their quantities weighted by
    # each subset's contribution to the interpolated cost.
    #
    # @param construction     [Hash]
    # @param cost_range_array [Array<Array>] (rsi, cost) of each subset.
    # @param rsi              [Float]
    # @param area_ft2         [Float] Construction area.
    # @return [Array<Array>] [material row, quantity] pairs.
    def envelope_construction_items(construction, cost_range_array, rsi, area_ft2)
      material_id        = "materials_#{construction["type"]}_id"
      materials_database = @costing_database["materials_#{construction["type"]}"]
      weights = BTAP::LinearRegression.interpolation_weights(x_y_array: cost_range_array, x2: rsi)

      items = []
      construction["subsets"].each_with_index do |subset, index|
        next if weights[index].zero?

        subset["id_layers"].each do |material_index|
          material = materials_database.find { |data| data[material_id] == material_index }
          items << [material, weights[index] * area_ft2 * material['quantity'].to_f]
        end
      end
      return items
    end

    # Append the "cost" key-value pair to a construction hash by calculating
    # the cost from each layer from either the opaque (materials_opaque.csv)
    # or glazing (materials_glazing.csv) while also accounting for regional and
    # installation factors.
    #
    # @param construction   [Hash]
    # @param province_state [String]
    # @param city           [String]
    def cost_envelope_construction(construction, province_state, city)
      material_id        = "materials_#{construction["type"]}_id"
      materials_database = @costing_database["materials_#{construction["type"]}"]
      total_with_op      = 0.0

      construction["subsets"].each do |subset|
        total_with_op = 0
        subset["id_layers"].each do |material_index|
          material = materials_database.find { |data| data[material_id] == material_index }
          if material.nil?
            raise("Material ID #{material_index} was not found in the materials_#{construction["type"]} database.")
          else
            costing_data = @costing_database.cost_by_id(material['id'])
            if costing_data.nil?
              raise("Material ID #{material_index} was not found in the costing database")
            else
              regional_material, regional_installation = get_regional_cost_factors(province_state, city, material)

              # Get cost information from lookup.
              material_cost  = costing_data['materialOpCost'] * material['material_mult']
              labour_cost    = costing_data['laborOpCost']    * material['labour_mult']
              equipment_cost = costing_data['equipmentOpCost']
              layer_cost     = (((material_cost * regional_material / 100.0) + \
                               (labour_cost * regional_installation / 100.0) + equipment_cost) * \
                               material['quantity']).round(2)
              total_with_op += layer_cost
            end
          end
        end
        subset["cost"] = total_with_op
      end
    end
  end
end