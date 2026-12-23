require_relative '../../helpers/minitest_helper'

class TestQAQCGeometry < Minitest::Test
  def setup
    @model = OpenStudio::Model::Model.new
    @runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: @model)
  end

  def box(name, origin_x, origin_y, origin_z, width, depth, height)
    points = OpenStudio::Point3dVector.new
    [[0, 0, 0], [0, depth, 0], [width, depth, 0], [width, 0, 0]].each do |point|
      points << OpenStudio::Point3d.new(*point)
    end
    space = OpenStudio::Model::Space.fromFloorPrint(points, height, @model).get
    space.setName(name)
    space.setXOrigin(origin_x)
    space.setYOrigin(origin_y)
    space.setZOrigin(origin_z)
    space
  end

  def check(method, **options)
    @runner.run_check(method, 'Geometry', **options)
    flags = @runner.check_results.last.flags
    refute(flags.any? { |flag| flag.message.include?('Error prevented QAQC check') }, flags.map(&:message).join("\n"))
    flags
  end

  def test_enclosure_finds_open_space
    space = box('Room', 0, 0, 0, 5, 5, 3)
    assert_empty(check(:check_space_enclosure))
    space.surfaces.first.remove
    assert_match(/Room/, check(:check_space_enclosure).first.message)
  end

  def test_unmatched_outdoor_shared_wall_and_separated_spaces
    box('First', 0, 0, 0, 5, 5, 3)
    second = box('Second', 10, 0, 0, 5, 5, 3)
    assert_empty(check(:check_geometry_boundary_conditions))
    second.remove
    box('Second', 5, 0, 0, 5, 5, 3)
    flags = check(:check_geometry_boundary_conditions)
    assert_equal(2, flags.size)
    assert(flags.all? { |flag| flag.severity == :warning })
    assert_equal(1, check(:check_surface_matching).size)
  end

  def test_outdoor_surface_inside_another_space_is_flagged
    box('Outer', 0, 0, 0, 10, 10, 10)
    box('Inner', 2, 2, 2, 2, 2, 2)
    flags = check(:check_geometry_boundary_conditions)
    assert(flags.any? { |flag| flag.message.include?('lies inside space Outer') })
  end

  def test_surface_matching_reports_each_partially_overlapping_pair
    box('Large', 0, 0, 0, 5, 5, 3)
    box('Small A', 5, 0, 0, 5, 2.5, 3)
    box('Small B', 5, 2.5, 0, 5, 2.5, 3)
    flags = check(:check_surface_matching)
    assert_equal(3, flags.size)
  end

  def test_matched_surfaces_are_not_interior_outdoor_warnings
    first = box('First', 0, 0, 0, 5, 5, 3)
    second = box('Second', 5, 0, 0, 5, 5, 3)
    first.matchSurfaces(second)
    assert_empty(check(:check_surface_matching))
    assert_empty(check(:check_geometry_boundary_conditions))
  end

  def test_coplanar_roofs_sharing_an_edge_do_not_fail_overlap_checks
    polygons = [
      [[0.0, 24.384, 7.3152], [4.572, 19.812, 7.3152], [28.3464, 19.812, 7.3152], [28.3464, 24.384, 7.3152]],
      [[0.0, 24.384, 7.3152], [0.0, 0.0, 7.3152], [4.572, 4.572, 7.3152], [4.572, 19.812, 7.3152]]
    ]
    surfaces = polygons.map.with_index do |vertices, index|
      space = OpenStudio::Model::Space.new(@model)
      space.setName("Roof space #{index}")
      points = OpenStudio::Point3dVector.new
      vertices.each { |point| points << OpenStudio::Point3d.new(*point) }
      surface = OpenStudio::Model::Surface.new(points, @model)
      surface.setSpace(space)
      surface.setSurfaceType('RoofCeiling')
      surface.setOutsideBoundaryCondition('Outdoors')
      surface
    end
    qaqc = OpenstudioStandards::QAQC
    assert_in_delta(0.0, qaqc.send(:geometry_overlap_area, surfaces[0], surfaces[1], 0.01), 1.0e-8)
    assert_in_delta(0.0, qaqc.send(:geometry_overlap_area, surfaces[1], surfaces[0], 0.01), 1.0e-8)

    projection = qaqc.send(:geometry_project_polygon, qaqc.send(:geometry_world_vertices, surfaces[0]), 0.01)
    touching = qaqc.send(:geometry_project_on_plane, qaqc.send(:geometry_world_vertices, surfaces[1]), projection, 0.01)
    assert_in_delta(0.0, qaqc.send(:geometry_uncovered_area, projection[:polygon], [touching, projection[:polygon]], 0.01), 1.0e-8)

    assert_empty(check(:check_surface_matching))
    refute(check(:check_geometry_boundary_conditions).any? { |flag| flag.message.include?('overlaps') })
  end

  def test_inconsistent_matched_surface_geometry_is_flagged
    first = box('First', 0, 0, 0, 5, 5, 3)
    second = box('Second', 5, 0, 0, 5, 5, 3)
    first.matchSurfaces(second)
    adjacent = first.surfaces.find { |surface| surface.adjacentSurface.is_initialized }.adjacentSurface.get
    points = OpenStudio::Point3dVector.new
    adjacent.vertices.each_with_index do |point, index|
      points << OpenStudio::Point3d.new(point.x, point.y + (index.zero? ? 0.2 : 0), point.z)
    end
    adjacent.setVertices(points)
    assert(check(:check_surface_matching).any? { |flag| flag.message.include?('consistent geometric pair') })
  end

  def test_inconsistent_matched_surface_normals_are_flagged
    first = box('First', 0, 0, 0, 5, 5, 3)
    second = box('Second', 5, 0, 0, 5, 5, 3)
    first.matchSurfaces(second)
    adjacent = first.surfaces.find { |surface| surface.adjacentSurface.is_initialized }.adjacentSurface.get
    adjacent.setVertices(adjacent.vertices.reverse)
    assert(check(:check_surface_matching).any? { |flag| flag.message.include?('consistent geometric pair') })
  end

  def test_upper_overhang_boundary_conditions
    box('Lower', 0, 0, 0, 5, 5, 3)
    upper = box('Upper', 3, 0, 3, 5, 5, 3)
    floor = upper.surfaces.find { |surface| surface.surfaceType == 'Floor' }
    floor.setOutsideBoundaryCondition('Adiabatic')
    assert_equal(1, check(:check_upper_floor_boundaries).size)
    floor.setOutsideBoundaryCondition('Outdoors')
    assert_empty(check(:check_upper_floor_boundaries))
    floor.setOutsideBoundaryCondition('Ground')
    assert_empty(check(:check_upper_floor_boundaries))
  end

  def test_upper_floor_inside_lower_footprint_is_not_flagged
    box('Lower', 0, 0, 0, 10, 10, 3)
    upper = box('Upper', 1, 1, 3, 5, 5, 3)
    upper.surfaces.find { |surface| surface.surfaceType == 'Floor' }.setOutsideBoundaryCondition('Adiabatic')
    assert_empty(check(:check_upper_floor_boundaries))
  end

  def test_upper_floor_can_be_supported_by_multiple_lower_floors
    box('Lower A', 0, 0, 0, 5, 5, 3)
    box('Lower B', 5, 0, 0, 5, 5, 3)
    upper = box('Upper', 0, 0, 3, 10, 5, 3)
    upper.surfaces.find { |surface| surface.surfaceType == 'Floor' }.setOutsideBoundaryCondition('Adiabatic')
    assert_empty(check(:check_upper_floor_boundaries))
  end

  def test_small_and_narrow_surfaces_are_warnings
    box('Narrow', 0, 0, 0, 0.05, 5, 3)
    flags = check(:check_surface_geometry)
    refute_empty(flags)
    assert(flags.all? { |flag| flag.severity == :warning })
    assert(flags.any? { |flag| flag.message.include?('small or narrow') })
  end

  def test_sliver_thresholds_distinguish_small_area_and_narrow_width
    small = box('Small Face', 0, 0, 0, 0.2, 0.2, 3)
    narrow = box('Narrow Face', 10, 0, 0, 0.05, 5, 3)
    flags = check(:check_surface_geometry)
    small_floor = small.surfaces.find { |surface| surface.surfaceType == 'Floor' }
    narrow_floor = narrow.surfaces.find { |surface| surface.surfaceType == 'Floor' }
    assert(flags.any? { |flag| flag.object_name == small_floor.name.to_s && flag.message.include?('area 0.04') })
    assert(flags.any? { |flag| flag.object_name == narrow_floor.name.to_s && flag.message.include?('width 0.05') })
  end

  def test_nonplanar_surface_is_flagged
    space = box('Room', 0, 0, 0, 5, 5, 3)
    roof = space.surfaces.find { |surface| surface.surfaceType == 'RoofCeiling' }
    points = OpenStudio::Point3dVector.new
    roof.vertices.each_with_index do |point, index|
      points << OpenStudio::Point3d.new(point.x, point.y, point.z + (index.zero? ? 0.2 : 0))
    end
    roof.setVertices(points)
    assert(check(:check_surface_geometry).any? { |flag| flag.object_name == roof.name.to_s && flag.message.include?('nonplanar') })
  end

  def test_regular_surfaces_have_no_geometry_warnings
    box('Normal', 0, 0, 0, 5, 5, 3)
    assert_empty(check(:check_surface_geometry))
  end

  def test_subsurface_outside_parent_is_flagged
    space = box('Room', 0, 0, 0, 5, 5, 3)
    wall = space.surfaces.find { |surface| surface.surfaceType == 'Wall' && surface.vertices.all? { |v| v.y == 0 } }
    points = OpenStudio::Point3dVector.new
    [[1, 0, 1], [1, 0, 2], [6, 0, 2], [6, 0, 1]].each { |p| points << OpenStudio::Point3d.new(*p) }
    window = OpenStudio::Model::SubSurface.new(points, @model)
    window.setName('Bad Window')
    window.setSurface(wall)
    flags = check(:check_subsurface_geometry)
    assert(flags.any? { |flag| flag.message.include?('Bad Window') && flag.message.include?('not contained') })
  end

  def test_overlapping_subsurfaces_are_flagged
    space = box('Room', 0, 0, 0, 5, 5, 3)
    wall = space.surfaces.find { |surface| surface.surfaceType == 'Wall' && surface.vertices.all? { |v| v.y == 0 } }
    [0, 0.5].each_with_index do |offset, index|
      points = OpenStudio::Point3dVector.new
      [[1 + offset, 0, 1], [1 + offset, 0, 2], [3 + offset, 0, 2], [3 + offset, 0, 1]].each do |point|
        points << OpenStudio::Point3d.new(*point)
      end
      window = OpenStudio::Model::SubSurface.new(points, @model)
      window.setName("Window #{index}")
      window.setSurface(wall)
    end
    assert(check(:check_subsurface_geometry).any? { |flag| flag.message.include?('overlaps') })
  end

  def test_subsurface_in_translated_space_is_checked_in_world_coordinates
    space = box('Room', 20, 10, 0, 5, 5, 3)
    wall = space.surfaces.find { |surface| surface.surfaceType == 'Wall' && surface.vertices.all? { |v| v.y == 0 } }
    points = OpenStudio::Point3dVector.new
    [[1, 0, 1], [1, 0, 2], [3, 0, 2], [3, 0, 1]].each { |point| points << OpenStudio::Point3d.new(*point) }
    window = OpenStudio::Model::SubSurface.new(points, @model)
    window.setSurface(wall)
    assert_empty(check(:check_subsurface_geometry))
  end

  def test_interior_subsurface_pairs_are_checked
    first = box('First', 0, 0, 0, 5, 5, 3)
    second = box('Second', 5, 0, 0, 5, 5, 3)
    first.matchSurfaces(second)
    wall = first.surfaces.find { |surface| surface.adjacentSurface.is_initialized }
    other_wall = wall.adjacentSurface.get
    points = OpenStudio::Point3dVector.new
    [[5, 1, 1], [5, 4, 1], [5, 4, 2], [5, 1, 2]].each { |point| points << OpenStudio::Point3d.new(*point) }
    window = OpenStudio::Model::SubSurface.new(points, @model)
    window.setSurface(wall)
    assert(check(:check_subsurface_geometry).any? { |flag| flag.message.include?('no adjacent subsurface') })

    other_points = OpenStudio::Point3dVector.new
    [[0, 1, 1], [0, 1, 2], [0, 4, 2], [0, 4, 1]].each { |point| other_points << OpenStudio::Point3d.new(*point) }
    other_window = OpenStudio::Model::SubSurface.new(other_points, @model)
    other_window.setSurface(other_wall)
    assert(window.setAdjacentSubSurface(other_window))
    assert_empty(check(:check_subsurface_geometry))
  end

  def test_assignments_use_requested_severities
    space = box('Room', 0, 0, 0, 5, 5, 3)
    flags = check(:check_space_assignments)
    assert_equal([:info, :info, :warning], flags.map(&:severity).sort)
    assert_includes(flags.find { |flag| flag.message.include?('thermal zone') }.fix, 'Assign a ThermalZone')
    assert_includes(flags.find { |flag| flag.message.include?('building story') }.fix, 'Assign a BuildingStory')
    assert_includes(flags.find { |flag| flag.message.include?('space type') }.fix, 'Assign a SpaceType')
    space.setThermalZone(OpenStudio::Model::ThermalZone.new(@model))
    flags = check(:check_space_assignments)
    refute(flags.any? { |flag| flag.severity == :warning })
  end

  def test_space_dimensions_thresholds
    space = box('Small', 0, 0, 0, 2, 2, 3)
    tall = box('Tall', 10, 0, 0, 5, 5, 21)
    flags = check(:check_space_dimensions, min_floor_area: 10.0)
    assert(flags.any? { |flag| flag.object_name == space.name.to_s && flag.message.include?('floor area') })
    assert(flags.any? { |flag| flag.object_name == tall.name.to_s && flag.message.include?('height') })
  end

  def test_space_dimensions_accept_values_at_thresholds
    box('At Limits', 0, 0, 0, 2, 5, 20)
    assert_empty(check(:check_space_dimensions))
  end

  def test_invalid_threshold_is_reported_as_error
    @runner.run_check(:check_surface_geometry, 'Geometry', min_width: -1)
    flags = @runner.check_results.last.flags
    assert_equal(:error, flags.first.severity)
    assert_match(/min_width must be a positive finite number/, flags.first.message)
  end

  def test_geometry_checks_are_registered
    specs = OpenstudioStandards::QAQC::QAQCRunner.default_check_specs('90.1-2013')
    geometry = specs.select { |spec| spec[:category] == 'Geometry' }
    assert_equal(8, geometry.size)
    geometry.each do |spec|
      assert_equal(3, OpenstudioStandards::QAQC.public_send(spec[:method], 'Geometry', name_only: true).size)
    end
  end
end
