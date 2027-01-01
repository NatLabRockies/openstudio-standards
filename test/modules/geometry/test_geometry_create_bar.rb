require_relative '../../helpers/minitest_helper'

class TestGeometryCreateBar < Minitest::Test
  def setup
    @geo = OpenstudioStandards::Geometry
    FileUtils.mkdir "#{__dir__}/output" unless Dir.exist? "#{__dir__}/output"
  end

  def test_create_bar_from_space_type_ratios
    model = OpenStudio::Model::Model.new

    args = {
      :space_type_hash_string => 'MediumOffice | Conference => 0.2, PrimarySchool | Corridor => 0.125, PrimarySchool | Classroom => 0.175, Warehouse | Office => 0.5'
    }
    result = @geo.create_bar_from_space_type_ratios(model, args)
    assert(result)
    assert(model.getSpaceTypes.size == 4)
  end

  def test_create_bar_from_space_type_ratios_structured
    model = OpenStudio::Model::Model.new
    args = {
      space_type_ratios: [
        { building_type: 'MediumOffice', space_type: 'Conference', ratio: 0.2 },
        { building_type: 'PrimarySchool', space_type: 'Corridor', ratio: 0.125 },
        { building_type: 'PrimarySchool', space_type: 'Classroom', ratio: 0.175 },
        { building_type: 'Warehouse', space_type: 'Office', ratio: 0.5 }
      ]
    }
    assert(@geo.create_bar_from_space_type_ratios(model, args))
    assert_equal(4, model.getSpaceTypes.size)

    string_model = OpenStudio::Model::Model.new
    string_args = {
      space_type_hash_string: 'MediumOffice | Conference => 0.2, PrimarySchool | Corridor => 0.125, PrimarySchool | Classroom => 0.175, Warehouse | Office => 0.5'
    }
    assert(@geo.create_bar_from_space_type_ratios(string_model, string_args))
    assert_equal(string_model.getSpaceTypes.map { |st| st.name.to_s }.sort, model.getSpaceTypes.map { |st| st.name.to_s }.sort)

    total_area = model.getBuilding.floorArea
    conference = model.getSpaceTypes.find { |st| st.name.to_s.include?('Conference') }
    assert_in_delta(0.2, conference.floorArea / total_area, 0.01)
  end

  def test_create_bar_from_space_type_ratios_json_string
    model = OpenStudio::Model::Model.new
    json = '[{"building_type": "MediumOffice", "space_type": "Conference", "ratio": 0.5},' \
           ' {"building_type": "Warehouse", "space_type": "Office", "ratio": 0.5}]'
    assert(@geo.create_bar_from_space_type_ratios(model, { space_type_ratios: json }))
    assert_equal(2, model.getSpaceTypes.size)
  end

  def test_create_bar_from_space_type_ratios_entry_metadata
    custom_height_ft = 20.0
    model = OpenStudio::Model::Model.new
    args = {
      space_type_ratios: [
        { building_type: 'PrimarySchool', space_type: 'Classroom', ratio: 0.5, story_height: custom_height_ft },
        { building_type: 'PrimarySchool', space_type: 'Office', ratio: 0.5 }
      ]
    }
    assert(@geo.create_bar_from_space_type_ratios(model, args))

    classroom = model.getSpaceTypes.find { |st| st.standardsSpaceType.get == 'Classroom' }
    office = model.getSpaceTypes.find { |st| st.standardsSpaceType.get == 'Office' }
    refute_nil(classroom)
    refute_nil(office)

    space_height = lambda do |space_type|
      space = space_type.spaces.first
      z_values = OpenstudioStandards::Geometry.surfaces_get_z_values(space.surfaces.to_a)
      z_values.max - z_values.min
    end
    assert_in_delta(OpenStudio.convert(custom_height_ft, 'ft', 'm').get, space_height.call(classroom), 0.01)
    assert_in_delta(OpenStudio.convert(13.0, 'ft', 'm').get, space_height.call(office), 0.01)
  end

  def test_create_bar_from_space_type_ratios_default_circ_flags
    corridor_ext_wall_area = lambda do |flagged|
      model = OpenStudio::Model::Model.new
      entries = [
        { building_type: 'MediumOffice', space_type: 'ClosedOffice', ratio: 0.7 },
        { building_type: 'MediumOffice', space_type: 'Corridor', ratio: 0.3 }
      ]
      if flagged
        entries[0][:default] = true
        entries[1][:circ] = true
      end
      assert(@geo.create_bar_from_space_type_ratios(model, { space_type_ratios: entries }))
      corridor = model.getSpaceTypes.find { |st| st.standardsSpaceType.get == 'Corridor' }
      corridor.spaces.map { |space| space.exteriorWallArea }.sum
    end
    assert_operator(corridor_ext_wall_area.call(true), :<, corridor_ext_wall_area.call(false))
  end

  def test_create_bar_from_space_type_ratios_invalid_input
    assert_equal(false, @geo.create_bar_from_space_type_ratios(OpenStudio::Model::Model.new, {}))
    assert_equal(false, @geo.create_bar_from_space_type_ratios(OpenStudio::Model::Model.new, { space_type_ratios: '[{"building_type": ' }))
    assert_equal(false, @geo.create_bar_from_space_type_ratios(OpenStudio::Model::Model.new,
                                                               { space_type_ratios: [{ building_type: 'MediumOffice', space_type: 'Conference' }] }))
    assert_equal(false, @geo.create_bar_from_space_type_ratios(OpenStudio::Model::Model.new,
                                                               { space_type_ratios: [{ building_type: 'MediumOffice', ratio: 1.0 }] }))
  end

  def test_create_bar_from_space_type_ratios_primary_building_type
    entries = [
      { building_type: 'MediumOffice', space_type: 'Conference', ratio: 0.5 },
      { building_type: 'Warehouse', space_type: 'Office', ratio: 0.5 }
    ]

    model = OpenStudio::Model::Model.new
    assert(@geo.create_bar_from_space_type_ratios(model, { space_type_ratios: entries.map(&:dup) }))
    assert_operator(model.getSubSurfaces.size, :>, 0)

    warehouse_model = OpenStudio::Model::Model.new
    assert(@geo.create_bar_from_space_type_ratios(warehouse_model, { space_type_ratios: entries.map(&:dup), primary_building_type: 'Warehouse' }))
    assert_equal(0, warehouse_model.getSubSurfaces.size)
  end

  def test_create_bar_from_space_type_ratios_custom_primary_type
    entries = [{ building_type: 'MediumOffice', space_type: 'Conference', ratio: 1.0 }]

    model = OpenStudio::Model::Model.new
    result = @geo.create_bar_from_space_type_ratios(model, { space_type_ratios: entries.map(&:dup), primary_building_type: 'MyCustomType' })
    assert_equal(false, result)

    model = OpenStudio::Model::Model.new
    args = {
      space_type_ratios: entries.map(&:dup),
      primary_building_type: 'MyCustomType',
      building_form_defaults: { aspect_ratio: 2.0, wwr: 0.3, typical_story: 12.0, perim_mult: 1.0 }
    }
    assert(@geo.create_bar_from_space_type_ratios(model, args))
    assert_operator(model.getSpaces.size, :>, 0)
    assert_operator(model.getSubSurfaces.size, :>, 0)
  end

  def test_create_bar_from_building_type_ratios
    model = OpenStudio::Model::Model.new

    args = {
      :bldg_type_a => 'LargeOffice',
      :bldg_type_b => 'Warehouse',
      :bldg_type_c => 'EUn',
      :bldg_type_d => 'RtL',
      :bldg_subtype_a => 'largeoffice_datacenter',
      :bldg_subtype_b => 'warehouse_bulk80',
      :bldg_type_a_fract_bldg_area => 0.3,
      :bldg_type_b_fract_bldg_area => 0.3,
      :bldg_type_c_fract_bldg_area => 0.3,
      :bldg_type_d_fract_bldg_area => 0.1
    }
    result = @geo.create_bar_from_building_type_ratios(model, args)
    assert(result)
  end

  def test_create_bar_from_building_type_ratios_ofs
    model = OpenStudio::Model::Model.new

    args = {}
    args['total_bldg_floor_area'] = 2500.0
    args['bldg_type_a'] = 'OfS'
    args['ns_to_ew_ratio'] = 1.0
    args['num_stories_above_grade'] = 3.0
    args['template'] = "DEER Pre-1975"
    args['climate_zone'] = "CEC T24-CEC9"
    args['floor_height'] = 9.0
    args['story_multiplier'] = "None"
    args['wwr'] = 0.3
    result = @geo.create_bar_from_building_type_ratios(model, args)
    assert(result)
  end

  def test_create_bar_from_building_type_ratios_secondary_school
    model = OpenStudio::Model::Model.new

    args = {}
    args['total_bldg_floor_area'] = 37500.0
    args['bldg_type_a'] = 'SecondarySchool'
    args['template'] = "ComStock DOE Ref Pre-1980"
    result = @geo.create_bar_from_building_type_ratios(model, args)
    assert(result)
    model.save("#{__dir__}/output/test_create_bar_from_building_type_ratios_secondary_school.osm", true)
  end

  def test_create_bar_from_building_type_ratios_warehouse
    model = OpenStudio::Model::Model.new

    args = {}
    args['total_bldg_floor_area'] = 37500.0
    args['bldg_type_a'] = 'Warehouse'
    args['ns_to_ew_ratio'] = 2.0
    args['num_stories_above_grade'] = 2.0
    args['template'] = "ComStock DOE Ref Pre-1980"
    result = @geo.create_bar_from_building_type_ratios(model, args)
    assert(result)
    model.save("#{__dir__}/output/test_create_bar_from_building_type_ratios_warehouse.osm", true)
  end

  def test_create_bar_from_building_type_ratios_supermarket
    model = OpenStudio::Model::Model.new

    args = {}
    args['total_bldg_floor_area'] = 37500.0
    args['bldg_type_a'] = 'SuperMarket'
    args['ns_to_ew_ratio'] = 2.0
    args['num_stories_above_grade'] = 1.0
    args['template'] = 'ComStock DOE Ref Pre-1980'
    result = @geo.create_bar_from_building_type_ratios(model, args)
    assert(result)
    model.save("#{__dir__}/output/test_create_bar_from_building_type_ratios_supermarket.osm", true)
  end

  def test_create_bar_from_building_type_ratios_doe_deer_mix
    model = OpenStudio::Model::Model.new

    args = {}
    args['total_bldg_floor_area'] = 2500.0
    args['bldg_type_a'] = 'PrimarySchool'
    args['ns_to_ew_ratio'] = 1.0
    args['num_stories_above_grade'] = 3.0
    args['template'] = "DEER Pre-1975"
    args['climate_zone'] = "CEC T24-CEC9"
    args['floor_height'] = 9.0
    args['story_multiplier'] = "None"
    args['wwr'] = 0.3
    result = @geo.create_bar_from_building_type_ratios(model, args)
    assert(result)
    assert('EPr', model.getSpaceTypes[0].standardsBuildingType.get)
  end

  def test_create_bar_from_building_type_ratios_division_methods
    model = OpenStudio::Model::Model.new

    args = {
      :bldg_type_a => 'LargeOffice',
      :bldg_type_b => 'Warehouse',
      :bldg_type_a_fract_bldg_area => 0.7,
      :bldg_type_b_fract_bldg_area => 0.3,
    }
    args[:bar_division_method] = 'Multiple Space Types - Simple Sliced'
    result = @geo.create_bar_from_building_type_ratios(model, args)
    assert(result)

    args[:bar_division_method] = 'Multiple Space Types - Individual Stories Sliced'
    result = @geo.create_bar_from_building_type_ratios(model, args)
    assert(result)

    args[:bar_division_method] = 'Single Space Type - Core and Perimeter'
    result = @geo.create_bar_from_building_type_ratios(model, args)
    assert(result)
  end

  def test_create_bar_from_building_type_ratios_low_aspect_ratio
    model = OpenStudio::Model::Model.new

    args = {}
    args['total_bldg_floor_area'] = 100000.0
    args['bldg_type_a'] = 'SecondarySchool'
    args['num_stories_above_grade'] = 6.0
    args['bar_division_method'] = 'Multiple Space Types - Individual Stories Sliced'
    args['ns_to_ew_ratio'] = 0.2
    args['perim_mult'] = 1.0
    result = @geo.create_bar_from_building_type_ratios(model, args)
    assert(result)
  end

  # Regression test: create_sliced_bar_simple_polygons raised an unhandled exception
  # when a high aspect ratio (ns_to_ew_ratio=4) produced a degenerate bar slice for
  # a MediumOffice + LargeOffice datacenter-only mix on ComStock DEER 1985.
  # Refs: openstudio_output11.log
  def test_create_bar_sliced_deer_medium_office_high_aspect_ratio
    model = OpenStudio::Model::Model.new

    args = {}
    args['template'] = 'ComStock DEER 1985'
    args['climate_zone'] = 'CEC T24-CEC12'
    args['total_bldg_floor_area'] = 46000.0
    args['bldg_type_a'] = 'MediumOffice'
    args['bldg_subtype_a'] = 'NA'
    args['bldg_type_b'] = 'LargeOffice'
    args['bldg_subtype_b'] = 'largeoffice_datacenteronly'
    args['bldg_type_b_fract_bldg_area'] = 0.02
    args['num_stories_above_grade'] = 2.0
    args['ns_to_ew_ratio'] = 4.0
    args['bar_division_method'] = 'Multiple Space Types - Individual Stories Sliced'
    args['story_multiplier'] = 'None'
    args['wwr'] = 0.38
    result = @geo.create_bar_from_building_type_ratios(model, args)
    assert(result)
    model.save("#{__dir__}/output/test_create_bar_sliced_deer_medium_office_high_aspect_ratio.osm", true)
  end

  # Regression test: create_sliced_bar_simple_polygons raised an unhandled exception
  # for a 5-story MediumOffice + LargeOffice datacenter-only mix on ComStock DEER 1985
  # with a rotated bar (building_rotation=225) and ns_to_ew_ratio=2.
  # Refs: openstudio_output13.log
  def test_create_bar_sliced_deer_medium_office_multi_story_rotated
    model = OpenStudio::Model::Model.new

    args = {}
    args['template'] = 'ComStock DEER 1985'
    args['climate_zone'] = 'CEC T24-CEC9'
    args['total_bldg_floor_area'] = 21000.0
    args['bldg_type_a'] = 'MediumOffice'
    args['bldg_subtype_a'] = 'NA'
    args['bldg_type_b'] = 'LargeOffice'
    args['bldg_subtype_b'] = 'largeoffice_datacenteronly'
    args['bldg_type_b_fract_bldg_area'] = 0.02
    args['num_stories_above_grade'] = 5.0
    args['ns_to_ew_ratio'] = 2.0
    args['building_rotation'] = 225.0
    args['bar_division_method'] = 'Multiple Space Types - Individual Stories Sliced'
    args['story_multiplier'] = 'None'
    args['wwr'] = 0.06
    result = @geo.create_bar_from_building_type_ratios(model, args)
    assert(result)
    model.save("#{__dir__}/output/test_create_bar_sliced_deer_medium_office_multi_story_rotated.osm", true)
  end

  # Regression test: OfL (DEER mapping of MediumOffice) space type LobbyWaiting had
  # a target floor area of only ~29 ft^2 (2% datacenter-only component) but the bar
  # partitioning assigned 1,442 ft^2, causing all space type area checks to fail.
  # Template: ComStock DEER Pre-1975, 1 story, 35000 ft^2, ns_to_ew_ratio=1.
  # Refs: openstudio_output17.log, openstudio_output18.log
  def test_create_bar_deer_ofl_lobbywaitng_small_target_area
    model = OpenStudio::Model::Model.new

    args = {}
    args['template'] = 'ComStock DEER Pre-1975'
    args['climate_zone'] = 'CEC T24-CEC10'
    args['total_bldg_floor_area'] = 35000.0
    args['bldg_type_a'] = 'MediumOffice'
    args['bldg_subtype_a'] = 'NA'
    args['bldg_type_b'] = 'LargeOffice'
    args['bldg_subtype_b'] = 'largeoffice_datacenteronly'
    args['bldg_type_b_fract_bldg_area'] = 0.02
    args['num_stories_above_grade'] = 1.0
    args['ns_to_ew_ratio'] = 1.0
    args['building_rotation'] = 90.0
    args['bar_division_method'] = 'Multiple Space Types - Individual Stories Sliced'
    args['story_multiplier'] = 'None'
    args['wwr'] = 0.01
    result = @geo.create_bar_from_building_type_ratios(model, args)
    assert(result)
    model.save("#{__dir__}/output/test_create_bar_deer_ofl_lobbywaitng_small_target_area.osm", true)
  end

  def test_create_bar_multiple_basement_stories
    [false, true].each do |adiabatic|
      model = OpenStudio::Model::Model.new
      args = {
        bldg_type_a: 'SmallOffice',
        total_bldg_floor_area: 60000.0,
        num_stories_above_grade: 4,
        num_stories_below_grade: 2,
        story_multiplier_method: 'Basements Ground Mid Top',
        make_mid_story_surfaces_adiabatic: adiabatic
      }
      assert(@geo.create_bar_from_building_type_ratios(model, args))
      assert_in_delta(60000.0, OpenStudio.convert(model.getBuilding.floorArea, 'm^2', 'ft^2').get, 1.0)

      stories = model.getBuildingStorys.sort_by { |story| story.nominalZCoordinate.get }
      assert_equal(['Story B2', 'Story B1', 'Story ground', 'Story mid', 'Story top'], stories.map { |story| story.name.to_s })

      # only the floor of the lowest basement is in contact with the ground
      stories.each_with_index do |story, i|
        floors = story.spaces.flat_map { |space| space.surfaces.select { |surface| surface.surfaceType == 'Floor' } }
        ground_floors = floors.select { |surface| surface.outsideBoundaryCondition == 'Ground' }
        expected_count = i.zero? ? floors.size : 0
        assert_equal(expected_count, ground_floors.size, "Unexpected ground contact floors in #{story.name} with make_mid_story_surfaces_adiabatic #{adiabatic}.")
      end
    end
  end
end
