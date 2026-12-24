# Module to apply QAQC checks to a model
module OpenstudioStandards
  module QAQC
    # @!group Geometry

    # Check that every space has an enclosed volume.
    # @note This is a geometry consistency check, not a standards-compliance check.
    # @param category [String] category for this check
    # @param name_only [Boolean] return only check metadata
    # @return [CheckResult, Array<String>] check results or metadata
    def self.check_space_enclosure(category, name_only: false)
      geometry_check('check_space_enclosure', 'Space Enclosure', category, 'Check that spaces form enclosed volumes.', name_only) do |flags|
        @model.getSpaces.sort.each do |space|
          next if !space.surfaces.empty? && space.isEnclosedVolume

          geometry_flag(flags, :warning, "Space #{space.name} does not form an enclosed volume.", space, 'Space', 'check_space_enclosure', fix: 'Re-create space geometry, ensuring the space is enclosed on all sides.')
        end
      end
    end

    # Check matched surface relationships and geometry, including likely unmatched shared surfaces.
    # @note This is a geometry consistency check, not a standards-compliance check.
    # @param category [String] category for this check
    # @param tolerance [Double] geometric tolerance in meters
    # @param name_only [Boolean] return only check metadata
    # @return [CheckResult, Array<String>] check results or metadata
    def self.check_surface_matching(category, tolerance: 0.01, name_only: false)
      geometry_check('check_surface_matching', 'Surface Matching', category, 'Check adjacent surfaces for missing or inconsistent matches.', name_only) do |flags|
        geometry_validate_positive!('tolerance', tolerance)
        surfaces = @model.getSurfaces.sort
        surfaces.each do |surface|
          if surface.outsideBoundaryCondition == 'Outdoors' && surface.space.is_initialized
            surfaces.each do |candidate|
              next unless candidate.outsideBoundaryCondition == 'Outdoors' && candidate.space.is_initialized
              next unless surface.handle.to_s < candidate.handle.to_s
              next if candidate.space.get.handle == surface.space.get.handle

              overlap = geometry_overlap_area(surface, candidate, tolerance)
              next if overlap.nil? || overlap <= tolerance**2

              geometry_flag(flags, :warning, "Outdoor surfaces #{surface.name} and #{candidate.name} overlap but are not matched.", surface, 'Surface', 'check_surface_matching', fix: 'Match adjacent surfaces by rerunning surface matching, or set their boundary conditions to adiabatic.')
            end
          end
          next unless surface.outsideBoundaryCondition == 'Surface'

          adjacent = surface.adjacentSurface
          if adjacent.empty?
            geometry_flag(flags, :warning, "Surface #{surface.name} has a Surface boundary condition but no adjacent surface.", surface, 'Surface', 'check_surface_matching', fix: 'Visualize the model in a geometry viewer that allows you to view surface boundary conditions for the problematic surfaces. Make geometry adjustments as necessary to align the surface geometry, and then rerun surface matching. Otherwise, remove the adjacent-surface boundary condition.')
            next
          end
          other = adjacent.get
          next if surface.handle.to_s > other.handle.to_s

          reciprocal = other.adjacentSurface
          overlap = geometry_overlap_area(surface, other, tolerance)
          normal = geometry_world_normal(surface)
          other_normal = geometry_world_normal(other)
          if reciprocal.empty? || reciprocal.get.handle != surface.handle || overlap.nil? ||
             normal.dot(other_normal) > -0.999 ||
             (surface.grossArea - overlap).abs > tolerance**2 || (other.grossArea - overlap).abs > tolerance**2
            geometry_flag(flags, :warning, "Surface #{surface.name} and adjacent surface #{other.name} do not form a consistent geometric pair.", surface, 'Surface', 'check_surface_matching', fix: 'Align the paired surface outlines and opposing normals, then rerun surface matching and verify reciprocal adjacency.')
          end
        end
      end
    end

    # Check for outdoor surfaces that overlap or lie inside other spaces.
    # @note This is a geometry consistency check, not a standards-compliance check.
    # @param category [String] category for this check
    # @param tolerance [Double] geometric tolerance in meters
    # @param name_only [Boolean] return only check metadata
    # @return [CheckResult, Array<String>] check results or metadata
    def self.check_geometry_boundary_conditions(category, tolerance: 0.01, name_only: false)
      geometry_check('check_geometry_boundary_conditions', 'Geometry Boundary Conditions', category, 'Identify outdoor surfaces that appear to be inside the building.', name_only) do |flags|
        geometry_validate_positive!('tolerance', tolerance)
        surfaces = @model.getSurfaces.sort
        enclosed_spaces = @model.getSpaces.sort.select do |space|
          if space.surfaces.empty? || !space.isEnclosedVolume
            geometry_flag(flags, :info, "Cannot test whether outdoor surfaces lie inside space #{space.name} because it is not enclosed.", space, 'Space', 'check_geometry_boundary_conditions', fix: 'Repair the unenclosed space geometry, then rerun the interior/exterior boundary-condition check.')
            false
          else
            true
          end
        end
        surfaces.each do |surface|
          next unless surface.outsideBoundaryCondition == 'Outdoors' && surface.space.is_initialized

          other = surfaces.find do |candidate|
            next false if candidate.handle == surface.handle || candidate.space.empty?
            next false if candidate.space.get.handle == surface.space.get.handle

            overlap = geometry_overlap_area(surface, candidate, tolerance)
            !overlap.nil? && overlap > tolerance**2
          end
          if other
            geometry_flag(flags, :warning, "Outdoor surface #{surface.name} overlaps surface #{other.name} in another space and may be an unmatched interior surface.", surface, 'Surface', 'check_geometry_boundary_conditions', fix: 'Review the overlapping surfaces in a geometry viewer and match them as an interior pair when appropriate; preserve intentional exterior boundaries.')
            next
          end
          centroid = surface.space.get.transformation * surface.centroid
          containing = enclosed_spaces.find do |space|
            space.handle != surface.space.get.handle && geometry_point_in_space?(centroid, space, tolerance)
          end
          unless containing.nil?
            geometry_flag(flags, :warning, "Outdoor surface #{surface.name} lies inside space #{containing.name}.", surface, 'Surface', 'check_geometry_boundary_conditions', fix: 'Review the surface location and boundary condition in a geometry viewer; correct its geometry or match it to the appropriate interior surface.')
          end
        end
      end
    end

    # Check unsupported upper-floor projections and their boundary conditions.
    # @note This is a geometry consistency check, not a standards-compliance check.
    # @param category [String] category for this check
    # @param tolerance [Double] geometric tolerance in meters
    # @param name_only [Boolean] return only check metadata
    # @return [CheckResult, Array<String>] check results or metadata
    def self.check_upper_floor_boundaries(category, tolerance: 0.01, name_only: false)
      geometry_check('check_upper_floor_boundaries', 'Upper Floor Boundaries', category, 'Check boundary conditions on upper floors extending beyond lower floors.', name_only) do |flags|
        geometry_validate_positive!('tolerance', tolerance)
        floors = @model.getSurfaces.select { |surface| surface.surfaceType == 'Floor' && surface.space.is_initialized }
        horizontal = floors.map do |floor|
          points = geometry_world_vertices(floor)
          if points.empty? || points.map(&:z).max - points.map(&:z).min > tolerance
            unless floor.outsideBoundaryCondition == 'Outdoors' || floor.outsideBoundaryCondition.start_with?('Ground')
              geometry_flag(flags, :info, "Floor #{floor.name} is not horizontal; its upper-floor boundary could not be assessed.", floor, 'Surface', 'check_upper_floor_boundaries', fix: 'Review the inclined floor and its exposed area manually; assign boundary conditions appropriate to the actual ground or outdoor exposure.')
            end
            next
          end

          [floor, points.map(&:z).sum / points.size.to_f, geometry_xy_polygon(points)]
        end.compact
        horizontal.each do |floor, elevation, polygon|
          lower = horizontal.select { |_other, z, _poly| z < elevation - tolerance }
          next if lower.empty?
          next if floor.outsideBoundaryCondition == 'Outdoors' || floor.outsideBoundaryCondition.start_with?('Ground')

          nearest_z = lower.map { |entry| entry[1] }.max
          below = lower.select { |entry| (entry[1] - nearest_z).abs <= tolerance }.map { |entry| entry[2] }
          exposed_area = geometry_uncovered_area(polygon, below, tolerance)
          next unless exposed_area > tolerance**2

          geometry_flag(flags, :warning, "Upper floor #{floor.name} extends beyond the floor below but has boundary condition #{floor.outsideBoundaryCondition}; review its exposed area (#{exposed_area.round(2)} m2).", floor, 'Surface', 'check_upper_floor_boundaries', fix: 'Split the projecting floor where needed and assign Ground or Outdoors to its exposed portion according to site grading.')
        end
      end
    end

    # Check surface validity, small area and narrow width.
    # @note Thresholds are review heuristics, not standards-compliance limits.
    # @param category [String] category for this check
    # @param min_area [Double] minimum surface area in square meters
    # @param min_width [Double] minimum projected bounding width in meters
    # @param tolerance [Double] geometric tolerance in meters
    # @param name_only [Boolean] return only check metadata
    # @return [CheckResult, Array<String>] check results or metadata
    def self.check_surface_geometry(category, min_area: 0.1, min_width: 0.1, tolerance: 0.001, name_only: false)
      geometry_check('check_surface_geometry', 'Surface Geometry', category, 'Check surface validity and identify small or narrow surfaces.', name_only) do |flags|
        geometry_validate_positive!('min_area', min_area)
        geometry_validate_positive!('min_width', min_width)
        geometry_validate_positive!('tolerance', tolerance)
        @model.getSurfaces.sort.each do |surface|
          points = geometry_world_vertices(surface)
          projection = geometry_project_polygon(points, tolerance)
          if projection.nil?
            geometry_flag(flags, :warning, "Surface #{surface.name} is degenerate or nonplanar.", surface, 'Surface', 'check_surface_geometry', fix: 'Re-create the surface as a planar polygon with nonzero area, preserving the intended space enclosure.')
            next
          end
          polygon = projection[:polygon]
          duplicate = points.each_with_index.any? do |point, i|
            points[(i + 1)..].any? { |other| geometry_distance(point, other) < tolerance }
          end
          if duplicate || OpenStudio.selfIntersects(polygon, tolerance)
            geometry_flag(flags, :warning, "Surface #{surface.name} has duplicate vertices or a self-intersecting outline.", surface, 'Surface', 'check_surface_geometry', fix: 'Remove duplicate vertices and repair the polygon outline so its edges do not cross, then verify adjacent surface matches.')
            next
          end
          area = geometry_polygon_area(polygon)
          width = geometry_minimum_width(polygon)
          if area < min_area || width < min_width
            geometry_flag(flags, :warning, "Surface #{surface.name} is small or narrow (area #{area.round(3)} m2, width #{width.round(3)} m).", surface, 'Surface', 'check_surface_geometry', fix: 'Review the small or narrow surface in a geometry viewer and simplify or merge it where this preserves the intended envelope.')
          end
        end
      end
    end

    # Check subsurface containment, overlaps and boundary conditions.
    # @note This is a geometry consistency check, not a standards-compliance check.
    # @param category [String] category for this check
    # @param tolerance [Double] geometric tolerance in meters
    # @param name_only [Boolean] return only check metadata
    # @return [CheckResult, Array<String>] check results or metadata
    def self.check_subsurface_geometry(category, tolerance: 0.01, name_only: false)
      geometry_check('check_subsurface_geometry', 'Window and Door Geometry', category, 'Check subsurface placement, overlap, and boundary conditions.', name_only) do |flags|
        geometry_validate_positive!('tolerance', tolerance)
        @model.getSubSurfaces.sort.each do |sub|
          if sub.surface.empty?
            geometry_flag(flags, :warning, "Subsurface #{sub.name} has no parent surface.", sub, 'SubSurface', 'check_subsurface_geometry', fix: 'Assign the window or door to its intended parent surface and verify its placement.')
            next
          end
          parent = sub.surface.get
          parent_projection = geometry_project_polygon(geometry_world_vertices(parent), tolerance)
          child_projection = parent_projection && geometry_project_on_plane(geometry_world_vertices(sub), parent_projection, tolerance)
          if child_projection.nil? || geometry_uncovered_area(child_projection, [parent_projection[:polygon]], tolerance) > tolerance**2
            geometry_flag(flags, :warning, "Subsurface #{sub.name} is not contained in its parent surface #{parent.name}.", sub, 'SubSurface', 'check_subsurface_geometry', fix: 'Resize or move the subsurface so its outline is contained within the intended parent surface.')
            next
          end
          if parent.outsideBoundaryCondition.start_with?('Ground')
            geometry_flag(flags, :warning, "Subsurface #{sub.name} is on ground-boundary surface #{parent.name}.", sub, 'SubSurface', 'check_subsurface_geometry', fix: 'Verify the window or door location and parent boundary condition; remove unintended subsurfaces from ground-contact surfaces.')
          elsif parent.outsideBoundaryCondition == 'Surface' && sub.adjacentSubSurface.empty?
            geometry_flag(flags, :warning, "Subsurface #{sub.name} on an interior surface has no adjacent subsurface.", sub, 'SubSurface', 'check_subsurface_geometry', fix: 'Match the interior window or door to a corresponding subsurface in the adjacent space, or correct its parent boundary condition.')
          elsif parent.outsideBoundaryCondition == 'Surface'
            adjacent = sub.adjacentSubSurface.get
            other_parent = parent.adjacentSurface
            reciprocal = adjacent.adjacentSubSurface
            overlap = geometry_overlap_area(sub, adjacent, tolerance)
            if other_parent.empty? || adjacent.surface.empty? || adjacent.surface.get.handle != other_parent.get.handle ||
               reciprocal.empty? || reciprocal.get.handle != sub.handle || overlap.nil? ||
               (sub.grossArea - overlap).abs > tolerance**2 || (adjacent.grossArea - overlap).abs > tolerance**2
              geometry_flag(flags, :warning, "Subsurface #{sub.name} and adjacent subsurface #{adjacent.name} do not form a consistent geometric pair.", sub, 'SubSurface', 'check_subsurface_geometry', fix: 'Align the adjacent subsurface outlines and verify reciprocal matching through the paired parent surfaces.')
            end
          end
          parent.subSurfaces.each do |other|
            next unless sub.handle.to_s < other.handle.to_s

            other_polygon = geometry_project_on_plane(geometry_world_vertices(other), parent_projection, tolerance)
            next if other_polygon.nil?

            overlap = geometry_polygon_area(child_projection) - geometry_uncovered_area(child_projection, [other_polygon], tolerance)
            next unless overlap > tolerance**2

            geometry_flag(flags, :warning, "Subsurface #{sub.name} overlaps subsurface #{other.name}.", sub, 'SubSurface', 'check_subsurface_geometry', fix: 'Move, resize, or remove overlapping windows or doors so each occupies its intended area without overlap.')
          end
        end
      end
    end

    # Check space assignments.
    # @note Assignments are modeling guidance, not standards-compliance requirements.
    # @param category [String] category for this check
    # @param name_only [Boolean] return only check metadata
    # @return [CheckResult, Array<String>] check results or metadata
    def self.check_space_assignments(category, name_only: false)
      geometry_check('check_space_assignments', 'Space Assignments', category, 'Check space thermal zone, story, and space type assignments.', name_only) do |flags|
        @model.getSpaces.sort.each do |space|
          geometry_flag(flags, :warning, "Space #{space.name} has no thermal zone.", space, 'Space', 'check_space_assignments', fix: 'Assign a ThermalZone to the space. If necessary, use a dummy thermal zone without conditioning.') if space.thermalZone.empty?
          geometry_flag(flags, :info, "Space #{space.name} has no building story.", space, 'Space', 'check_space_assignments', fix: 'Assign a BuildingStory to the space. If necessary, use a dummy BuildingStory.') if space.buildingStory.empty?
          geometry_flag(flags, :info, "Space #{space.name} has no space type.", space, 'Space', 'check_space_assignments', fix: 'Assign a SpaceType to the space. If necessary, use a dummy SpaceType.') if space.spaceType.empty?
        end
      end
    end

    # Check space area, volume and height for reasonableness.
    # @note Thresholds are review heuristics, not standards-compliance limits.
    # @param category [String] category for this check
    # @param min_floor_area [Double] minimum floor area in square meters
    # @param max_height [Double] maximum average height in meters
    # @param name_only [Boolean] return only check metadata
    # @return [CheckResult, Array<String>] check results or metadata
    def self.check_space_dimensions(category, min_floor_area: 2.0, max_height: 20.0, name_only: false)
      geometry_check('check_space_dimensions', 'Space Dimensions', category, 'Check space floor area, volume, and average height.', name_only) do |flags|
        geometry_validate_positive!('min_floor_area', min_floor_area)
        geometry_validate_positive!('max_height', max_height)
        @model.getSpaces.sort.each do |space|
          area = space.floorArea
          volume = space.volume
          if area < min_floor_area
            geometry_flag(flags, :warning, "Space #{space.name} has a floor area of #{area.round(2)} m2, below #{min_floor_area} m2.", space, 'Space', 'check_space_dimensions', fix: 'The energy simulation engine may have errors with small spaces. Combine small spaces with larger spaces.')
          end
          if volume <= 0.0
            geometry_flag(flags, :warning, "Space #{space.name} has a nonpositive volume of #{volume.round(2)} m3.", space, 'Space', 'check_space_dimensions', fix: 'Re-create space geometry.')
          elsif area > 0.0 && volume / area > max_height
            geometry_flag(flags, :warning, "Space #{space.name} has an average height of #{(volume / area).round(2)} m, above #{max_height} m.", space, 'Space', 'check_space_dimensions', fix: 'Split tall spaces into two or more spaces using air-wall objects and air mixing.')
          end
        end
      end
    end

    # @!endgroup Geometry

    def self.geometry_check(method, name, category, description, name_only)
      return [name, category, description] if name_only

      result = CheckResult.new(check_method: method, name: name, category: category, description: description)
      begin
        yield result.flags
      rescue StandardError => e
        result.fail!(e)
        result.flags << QAQCFlag.new(severity: :info, message: e.backtrace.join("\n"), check_method: method) if @error_backtrace
      end
      result
    end
    private_class_method :geometry_check

    def self.geometry_flag(flags, severity, message, object, object_type, method, fix: nil)
      flags << QAQCFlag.new(severity: severity, message: message, object_type: object_type,
                            object_name: object.name.to_s, check_method: method, fix: fix)
    end
    private_class_method :geometry_flag

    def self.geometry_validate_positive!(name, value)
      raise ArgumentError, "#{name} must be a positive finite number." unless value.is_a?(Numeric) && value.finite? && value.positive?
    end
    private_class_method :geometry_validate_positive!

    def self.geometry_world_vertices(surface)
      vertices = surface.vertices
      space = if surface.respond_to?(:space)
                surface.space
              elsif surface.surface.is_initialized
                surface.surface.get.space
              end
      space&.is_initialized ? (space.get.transformation * vertices).to_a : vertices.to_a
    end
    private_class_method :geometry_world_vertices

    def self.geometry_world_normal(surface)
      normal = surface.outwardNormal
      return normal if surface.space.empty?

      transform = surface.space.get.transformation
      origin = transform * OpenStudio::Point3d.new(0, 0, 0)
      endpoint = transform * OpenStudio::Point3d.new(normal.x, normal.y, normal.z)
      endpoint - origin
    end
    private_class_method :geometry_world_normal

    def self.geometry_distance(first, second)
      Math.sqrt(((first.x - second.x)**2) + ((first.y - second.y)**2) + ((first.z - second.z)**2))
    end
    private_class_method :geometry_distance

    def self.geometry_project_polygon(points, tolerance)
      return nil if points.size < 3

      origin = points.first
      edge = points.drop(1).map { |p| p - origin }.find { |v| v.length > tolerance }
      return nil if edge.nil?

      normal = points.drop(1).map { |p| edge.cross(p - origin) }.find { |v| v.length > tolerance**2 }
      return nil if normal.nil?

      edge.normalize
      normal.normalize
      axis_y = normal.cross(edge)
      plane = { origin: origin, axis_x: edge, axis_y: axis_y, normal: normal }
      polygon = geometry_project_on_plane(points, plane, tolerance)
      polygon.nil? ? nil : plane.merge(polygon: polygon)
    end
    private_class_method :geometry_project_polygon

    def self.geometry_project_on_plane(points, plane, tolerance)
      coordinates = points.map do |point|
        delta = point - plane[:origin]
        return nil if delta.dot(plane[:normal]).abs > tolerance

        [delta.dot(plane[:axis_x]), delta.dot(plane[:axis_y])]
      end
      geometry_polygon_from_xy(coordinates)
    end
    private_class_method :geometry_project_on_plane

    def self.geometry_xy_polygon(points)
      geometry_polygon_from_xy(points.map { |point| [point.x, point.y] })
    end
    private_class_method :geometry_xy_polygon

    def self.geometry_polygon_from_xy(coordinates)
      signed_area = coordinates.each_with_index.sum do |point, i|
        other = coordinates[(i + 1) % coordinates.size]
        (point[0] * other[1]) - (other[0] * point[1])
      end
      coordinates = coordinates.reverse if signed_area > 0
      polygon = OpenStudio::Point3dVector.new
      coordinates.each { |x, y| polygon << OpenStudio::Point3d.new(x, y, 0) }
      polygon
    end
    private_class_method :geometry_polygon_from_xy

    def self.geometry_polygon_area(polygon)
      area = OpenStudio.getArea(polygon)
      raise 'Cannot calculate polygon area.' if area.empty?

      area.get
    end
    private_class_method :geometry_polygon_area

    def self.geometry_uncovered_area(polygon, others, tolerance)
      remaining = [polygon]
      others.each do |other|
        # OpenStudio may return empty pieces when polygons share an edge.
        remaining = remaining.flat_map { |part| OpenStudio.subtract(part, [other], tolerance) }.reject(&:empty?)
      end
      remaining.sum { |part| geometry_polygon_area(part) }
    end
    private_class_method :geometry_uncovered_area

    def self.geometry_overlap_area(first, second, tolerance)
      first_points = geometry_world_vertices(first)
      second_points = geometry_world_vertices(second)
      return nil if first_points.empty? || second_points.empty?
      return nil if [:x, :y, :z].any? do |axis|
        first_values = first_points.map { |point| point.public_send(axis) }
        second_values = second_points.map { |point| point.public_send(axis) }
        first_values.max < second_values.min - tolerance || second_values.max < first_values.min - tolerance
      end

      projection = geometry_project_polygon(first_points, tolerance)
      return nil if projection.nil?

      other = geometry_project_on_plane(second_points, projection, tolerance)
      return nil if other.nil?

      area = geometry_polygon_area(projection[:polygon])
      area - geometry_uncovered_area(projection[:polygon], [other], tolerance)
    end
    private_class_method :geometry_overlap_area

    def self.geometry_minimum_width(polygon)
      points = polygon.to_a
      widths = points.each_with_index.map do |point, i|
        other = points[(i + 1) % points.size]
        dx = other.x - point.x
        dy = other.y - point.y
        length = Math.sqrt((dx * dx) + (dy * dy))
        next if length.zero?

        projections = points.map { |vertex| ((-dy * vertex.x) + (dx * vertex.y)) / length }
        projections.max - projections.min
      end.compact
      widths.min || 0.0
    end
    private_class_method :geometry_minimum_width

    def self.geometry_point_in_space?(point, space, tolerance)
      direction = OpenStudio::Vector3d.new(0.739, 0.493, 0.459)
      distances = []
      space.surfaces.each do |surface|
        plane = geometry_project_polygon(geometry_world_vertices(surface), tolerance)
        next if plane.nil?

        denominator = direction.dot(plane[:normal])
        next if denominator.abs < 1.0e-9

        distance = (plane[:origin] - point).dot(plane[:normal]) / denominator
        next if distance <= tolerance

        intersection = OpenStudio::Point3d.new(point.x + (direction.x * distance),
                                               point.y + (direction.y * distance),
                                               point.z + (direction.z * distance))
        delta = intersection - plane[:origin]
        projected = OpenStudio::Point3d.new(delta.dot(plane[:axis_x]), delta.dot(plane[:axis_y]), 0)
        distances << distance if OpenStudio.pointInPolygon(projected, plane[:polygon], tolerance)
      end
      unique_distances = []
      distances.sort.each { |distance| unique_distances << distance if unique_distances.empty? || (distance - unique_distances.last).abs > tolerance }
      unique_distances.size.odd?
    end
    private_class_method :geometry_point_in_space?
  end
end
