# BTAP Database
#
# Singleton class to centralize all database operations.

module BTAP
  class Database
    include Singleton

    def initialize
      @db = {} # Stores all database information

      # Load the construction data.
      @db['constructions'] = File.open(Paths::CONSTRUCTIONS_PATH) { |file| JSON.load(file) }

      # Load the mechanical sizing table.
      @db['mech_sizing'] = File.open(Paths::MECH_SIZING_PATH) { |file| JSON.load(file) }

      # Load the raw data
      costing_file_names = Paths::COSTING_DATA_PATHS.map { |path| path.basename('.*').to_s }
      costing_file_names.zip(Paths::COSTING_DATA_PATHS).each do |header, path|
        raise("Error: Could not find #{path}") unless File.exist?(path)

        @db[header] = CSV.read(path, headers: true)

        # Empty multipliers default to 1.0 (i.e. no adjustment).
        case header
        when 'locations'
          %w[latitude longitude].each do |column|
            @db[header][column] = @db[header][column].map(&:to_f)
          end

        when 'materials_opaque'
          @db[header]['quantity'] = @db[header]['quantity'].map(&:to_f)
          %w[material_mult labour_mult].each do |column|
            @db[header][column] = @db[header][column].map { |value| value.nil? ? 1.0 : value.to_f }
          end

        when 'materials_glazing'
          %w[quantity solar_heat_gain_coefficient].each do |column|
            @db[header][column] = @db[header][column].map(&:to_f)
          end
          %w[material_mult labour_mult].each do |column|
            @db[header][column] = @db[header][column].map { |value| value.nil? ? 1.0 : value.to_f }
          end

        when 'lighting'
          @db[header]['Fix_1000ft'] = @db[header]['Fix_1000ft'].map(&:to_i)

        when 'hvac_vent_ahu'
          @db[header]['Sys_type']   = @db[header]['Sys_type'].map(&:to_i)
          @db[header]['Supply_air'] = @db[header]['Supply_air'].map(&:to_f)

        when 'materials_hvac'
          @db[header]['Size'] = @db[header]['Size'].map(&:to_f)
          %w[material_mult labour_mult].each do |column|
            @db[header][column] = @db[header][column].map { |value| value.nil? ? 1.0 : value.to_f }
          end
        end
      end
    end

    # Loads the costs and localization factors Custom costing (see
    # BTAP::Costing.new) changes these paths after the database is first loaded.
    def load_costs
      costs = CSV.read(Paths.costs_path, headers: true)
      %w[materialOpCost laborOpCost equipmentOpCost].each do |header|
        costs[header] = costs[header].map(&:to_f)
      end
      @db['costs'] = costs.each_with_object({}) { |row, hash| hash[row['id']] = row.to_h }
      @costs_path  = Paths.costs_path.to_s

      @db['localization_factors'] = CSV.read(Paths.costs_local_factors_path, headers: true)
      %w[material installation total].each do |header|
        @db['localization_factors'][header] = @db['localization_factors'][header].map(&:to_f)
      end
      @factors_path = Paths.costs_local_factors_path.to_s
    end

    # Overload the element of operator for database accesses.
    def [](element)
      @db[element]
    end

    # Overload the element assignment operator for inputting additional data.
    def []=(element, value)
      @indexes = nil
      @db[element] = value
    end

    # Returns the rows of the 'materials_hvac' table whose 'Material' matches
    # the given material (case insensitive), in table order. The returned
    # array is shared and frozen; use select/dup before modifying it.
    # @param material [String]
    # @return [Array<CSV::Row>]
    def materials_hvac_by_material(material)
      index = (@indexes ||= {})[:materials_hvac_by_material] ||=
        @db['materials_hvac'].group_by { |row| row['Material'].to_s.upcase }.each_value(&:freeze)
      index.fetch(material.to_s.upcase, [].freeze)
    end
  end
end
