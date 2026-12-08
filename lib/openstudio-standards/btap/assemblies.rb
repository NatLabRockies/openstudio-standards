# Assemblies
#
# Houses constants and methods related to tallies for HVAC and lighting
# assemblies.

module BTAP
  class Costing

    # How a costing database sheet is searched by `assembly_cost()`. Each entry
    # gives the sheet and the two columns that row_id_1 and row_id_2 are matched
    # against (a nil column matches any row).
    ASSEMBLY_LOOKUPS = {
      lighting:       { sheet_name: 'materials_lighting', column_1: 'unit',        column_2: 'lighting_type_id' },
      hvac_size:      { sheet_name: 'materials_hvac',     column_1: 'Material',    column_2: 'Size' },
      hvac_material:  { sheet_name: 'materials_hvac',     column_1: 'Material',    column_2: nil },
      hvac_desc_size: { sheet_name: 'materials_hvac',     column_1: 'description', column_2: 'Size' },
      hvac_material_desc: { sheet_name: 'materials_hvac', column_1: 'Material',    column_2: 'description' }
    }.freeze

    # Electrical/controls items (from "materials_lighting") shared by the
    # DCV, NV and daylighting sensor costing. Values are [lookup, unit,
    # lighting_type_id].
    ELECTRICAL_ITEMS = {
      wire_clf:         [:lighting, 'CLF', 10],  # Wire 600V #14 stranded THWN-THHN (hundred linear feet)
      conduit_lf:       [:lighting, 'LF',  13],  # 0.5 in metal conduit
      junction_box:     [:lighting, 'Ea',  14],  # Steel outlet box
      pvc_conduit_lf:   [:lighting, 'LF',  17],  # 1 in PVC conduit
      controller:       [:lighting, 'Ea', 400],  # Lighting control module
      occupancy_sensor: [:lighting, 'Ea', 404],  # Dual technology ceiling mount occupancy sensor
      daylight_sensor:  [:lighting, 'Ea', 407]   # Ceiling mount daylight sensor with dimming
    }.freeze

    # Costs an item found with one of the standard {ASSEMBLY_LOOKUPS}.
    #
    # @param lookup [Symbol] key of `ASSEMBLY_LOOKUPS` describing which sheet and columns to search
    # @param row_id_1 [String, nil] value matched (case-insensitively) against the lookup's column_1
    # @param row_id_2 [Numeric, String, nil] value matched against the lookup's column_2
    #   (numerically, or as case-insensitive text if non-numeric, e.g. description '4/0')
    # @param quantity [Float] number of units of the item
    # @param tags [Array<String>]
    # @return [Float] total cost of the item
    def item_cost(lookup, row_id_1, row_id_2 = nil, quantity:, tags:)
      assembly_cost(cost_info: { row_id_1: row_id_1, row_id_2: row_id_2 },
                    quantity: quantity,
                    tags: tags,
                    **ASSEMBLY_LOOKUPS.fetch(lookup))
    end

    # Finds an item in a costing database sheet, applies regional cost factors
    # and multipliers, and records it as a costed item.
    #
    # @param cost_info [Hash] { row_id_1:, row_id_2: } values to match against column_1 and column_2
    # @param sheet_name [String] costing database sheet to search
    # @param column_1 [String, nil] column matched against row_id_1
    # @param column_2 [String, nil] column matched against row_id_2
    # @param quantity [Float]
    # @param tags [Array<String>]
    # @return [Float] total cost of the item
    def assembly_cost(cost_info:, sheet_name:, column_1:, column_2:, quantity:, tags:)
      row_id_2 = cost_info[:row_id_2]
      # Non-numeric values (e.g. a description like '4/0') are matched as text rather than via to_f.
      text_match = row_id_2.is_a?(String) && Float(row_id_2, exception: false).nil?
      mat_data = @costing_database[sheet_name].find do |data|
        next false unless data[column_1].to_s.downcase == cost_info[:row_id_1].to_s.downcase
        if text_match
          data[column_2].to_s.strip.downcase == row_id_2.strip.downcase
        else
          data[column_2].to_f.round(1) == row_id_2.to_f.round(1)
        end
      end

      mat_id          = mat_data['id']
      material_adjust = mat_data['material_mult']
      labour_adjust   = mat_data['labour_mult']
      material_adjust = 1.0 if material_adjust.nil?
      labour_adjust   = 1.0 if labour_adjust.nil?

      mat_cost_info = @costing_database['costs'].select { |data| data['id'] == mat_id }.first
      regional_material, regional_installation, regional_equipment =
        get_regional_cost_factors(@costing_report["province_state"], @costing_report["city"], mat_cost_info)

      cost_material = mat_cost_info['materialOpCost'].nil? ? 0.0 :
        mat_cost_info['materialOpCost'] * (regional_material / 100.0) * material_adjust

      cost_labour = mat_cost_info['laborOpCost'].nil? ? 0.0 :
        mat_cost_info['laborOpCost'] * (regional_installation / 100.0) * labour_adjust

      cost_equipment = mat_cost_info['equipmentOpCost'].nil? ? 0.0 :
        mat_cost_info['equipmentOpCost'] * (regional_equipment / 100.0)

      cost_unit = cost_material + cost_labour + cost_equipment

      cost_total = cost_unit * quantity

      # Gather info for costed items output file.
      tags << mat_data['Material']    unless mat_data['Material'].nil?
      tags << mat_data['description'] unless mat_data['description'].nil?
      add_costed_item(material_id: mat_id,
                      quantity: quantity,
                      material_mult: material_adjust,
                      labour_mult: labour_adjust,
                      equip_mult: 1.0,
                      tags: tags) unless tags.empty?

      return cost_total
    end
  end
end
