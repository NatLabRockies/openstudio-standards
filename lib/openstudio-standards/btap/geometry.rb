# *********************************************************************
# *  Copyright (c) 2008-2025, Natural Resources Canada
# *  All rights reserved.
# *
# *  This library is free software; you can redistribute it and/or
# *  modify it under the terms of the GNU Lesser General Public
# *  License as published by the Free Software Foundation; either
# *  version 2.1 of the License, or (at your option) any later version.
# *
# *  This library is distributed in the hope that it will be useful,
# *  but WITHOUT ANY WARRANTY; without even the implied warranty of
# *  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
# *  Lesser General Public License for more details.
# *
# *  You should have received a copy of the GNU Lesser General Public
# *  License along with this library; if not, write to the Free Software
# *  Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301  USA
# **********************************************************************/

module BTAP
  module Geometry
    def self.match_surfaces(model)
      model.getSpaces.sort.each do |space1|
        model.getSpaces.sort.each do |space2|
          space1.matchSurfaces(space2)
        end
      end
      return model
    end

    def self.intersect_surfaces(model)
      model.getSpaces.sort.each do |space1|
        model.getSpaces.sort.each do |space2|
          space1.intersectSurfaces(space2)
        end
      end
      return model
    end

    # This method will scale the model
    # @param model [OpenStudio::Model::Model] OpenStudio model object
    # @param x [Float] x scalar multiplier.
    # @param y [Float] y scalar multiplier.
    # @param z [Float] z scalar multiplier.
    # @return [OpenStudio::Model::Model] the model object.
    def self.scale_model(model, x, y, z)
      # Identity matrix for setting space origins
      m = OpenStudio::Matrix.new(4, 4, 0)

      m[0, 0] = 1.0 / x
      m[1, 1] = 1.0 / y
      m[2, 2] = 1.0 / z
      m[3, 3] = 1.0
      t = OpenStudio::Transformation.new(m)
      model.getPlanarSurfaceGroups().each do |planar_surface|
        planar_surface.changeTransformation(t)
      end
      return model
    end

    def self.model_horizontal_dimensions(model)
      bounding_box = OpenStudio::BoundingBox.new
      model.getSpaces.each do |space|
        space.surfaces.each do |surface|
          bounding_box.addPoints(space.transformation * surface.vertices)
        end
      end

      raise ArgumentError, 'Cannot calculate footprint dimensions for a model without space geometry.' if bounding_box.isEmpty

      x_dimension = bounding_box.maxX.get - bounding_box.minX.get
      y_dimension = bounding_box.maxY.get - bounding_box.minY.get
      if x_dimension <= 0.0 || y_dimension <= 0.0
        raise ArgumentError, 'Building footprint dimensions must be greater than zero.'
      end

      return x_dimension, y_dimension
    end

    def self.set_footprint_aspect_ratio(model, target_aspect_ratio)
      target_aspect_ratio = target_aspect_ratio.to_f
      unless target_aspect_ratio.finite? && target_aspect_ratio >= 1.0
        raise ArgumentError, 'Footprint aspect ratio must be a finite number greater than or equal to 1.0.'
      end

      x_dimension, y_dimension = model_horizontal_dimensions(model)
      current_aspect_ratio = [x_dimension, y_dimension].max / [x_dimension, y_dimension].min
      major_axis_scale = Math.sqrt(target_aspect_ratio / current_aspect_ratio)
      minor_axis_scale = 1.0 / major_axis_scale

      if x_dimension >= y_dimension
        scale_model(model, major_axis_scale, minor_axis_scale, 1.0)
      else
        scale_model(model, minor_axis_scale, major_axis_scale, 1.0)
      end

      return model
    end

    def self.get_fwdr(model)
      outdoor_surfaces = BTAP::Geometry::Surfaces::filter_by_boundary_condition(model.getSurfaces(), "Outdoors")
      outdoor_walls = BTAP::Geometry::Surfaces::filter_by_surface_types(outdoor_surfaces, "Wall")
      self.get_surface_to_subsurface_ratio(outdoor_walls)
    end

    def self.get_srr(model)
      outdoor_surfaces = BTAP::Geometry::Surfaces::filter_by_boundary_condition(model.getSurfaces(), "Outdoors")
      outdoor_roofs = BTAP::Geometry::Surfaces::filter_by_surface_types(outdoor_surfaces, "RoofCeiling")
      self.get_surface_to_subsurface_ratio(outdoor_roofs)
    end

    def self.get_surface_to_subsurface_ratio(surfaces)
      total_gross_surface_area = 0.0
      total_net_surface_area = 0.0
      surfaces.each do |surface|
        total_gross_surface_area = total_gross_surface_area + surface.grossArea
        total_net_surface_area = total_net_surface_area + surface.netArea
      end
      return 1.0 - (total_net_surface_area / total_gross_surface_area)
    end

    # This method will rotate the model
    # @param model [OpenStudio::Model::Model] OpenStudio model object
    # @param degrees [Float] rotation value
    # @return [OpenStudio::Model::Model] the model object.
    def self.rotate_model(model, degrees)
      # Identity matrix for setting space origins
      t = OpenStudio::Transformation::rotation(OpenStudio::Vector3d.new(0, 0, 1), degrees * Math::PI / 180)
      model.getPlanarSurfaceGroups().each {|planar_surface| planar_surface.changeTransformation(t)}
      return model
    end

    def self.rotate_building(model:, degrees: nil)
      # report as not applicable if effective relative rotation is 0
      if degrees == 0 || degrees.nil?
        puts ('The requested rotation was 0 or nil degrees. The model was not rotated.')
        return
      end

      # check the relative_building_rotation for reasonableness
      degrees -= 360.0 * (degrees / 360.0).truncate if (degrees > 360) || (degrees < -360)

      # reporting initial condition of model
      building = model.getBuilding
      # rotate the building
      final_building_angle = building.setNorthAxis(building.northAxis + degrees)
    end

    # Computes building geometry data used for costing utility lines, flues and headers from the mechanical room.
    # @param model [OpenStudio::Model::Model]
    # @param mech_room [Hash] mechanical room info as returned by Standard#find_mech_room
    # @return [Hash] util_dist, ht_roof, nominal_flr2flr_height, horizontal_dist (all in ft),
    #   num_of_above_ground_stories and mech_rm_in_bsmt.
    def self.compute_geometry_data(model, mech_room)
      num_of_above_ground_stories = model.getBuilding.standardsNumberOfAboveGroundStories.to_i
      space_mod = OpenstudioStandards::Space
      if model.building.get.nominalFloortoFloorHeight().empty?
        volume = model.building.get.airVolume()
        flrArea = 0.0
        if model.building.get.conditionedFloorArea.empty?
          model.getThermalZonesSorted.each do |tz|
            tz.spaces.sort.each do |tz_space|
              flrArea += tz_space.floorArea.to_f if ((space_mod.space_cooled?(tz_space)) ||
                                                     (space_mod.space_heated?(tz_space)))
            end
          end
        else
          flrArea = model.building.get.conditionedFloorArea().get
        end
        nominal_flr2flr_height = 0.0
        nominal_flr2flr_height = volume / flrArea unless flrArea <= 0.01
      else
        nominal_flr2flr_height = model.building.get.nominalFloortoFloorHeight.get
      end

      # Location of mechanical room and utility distances for use below
      # (space_centroid is an array in mech_room hash containing the x,y and z
      # coordinates of space centroid). Utility distance uses the distance from
      # the mech room centroid to the perimeter of the building.
      mech_room_story = nil
      target_cent = [mech_room['space_centroid'][0], mech_room['space_centroid'][1]]
      found = false
      model.getBuildingStorys.sort.each do |story|
        story.spaces.sort.each do |space|
          if space.nameString == mech_room['space_name']
            mech_room_story = story
            found = true
            break
          end
        end
        break if found
      end
      distance_info_hash = get_story_cent_to_edge(
        building_story: mech_room_story,
        target_cent:    target_cent,
        full_length:    false)

      horizontal_dist = distance_info_hash[:start_point][:line][:dist]  # in metres

      ht_roof = 0.0
      util_dist = 0.0
      mech_rm_in_bsmt = false
      if mech_room['space_centroid'][2] < 0

        # Mechanical room is in the basement (z dimension is negative).
        mech_rm_in_bsmt = true
        ht_roof = (num_of_above_ground_stories + 1) * nominal_flr2flr_height
        util_dist = nominal_flr2flr_height + horizontal_dist
      elsif mech_room['space_centroid'][2] == 0

        # Mech room on ground floor
        ht_roof = num_of_above_ground_stories * nominal_flr2flr_height
        util_dist = horizontal_dist
      else

        # Mech room on some other floor
        ht_roof = (num_of_above_ground_stories -
          (mech_room['space_centroid'][2]/nominal_flr2flr_height).round(0)) * nominal_flr2flr_height

        util_dist = ht_roof + horizontal_dist
      end

      util_dist              = OpenStudio.convert(util_dist,"m","ft").get
      nominal_flr2flr_height = OpenStudio.convert(nominal_flr2flr_height,"m","ft").get
      ht_roof                = OpenStudio.convert(ht_roof,"m","ft").get
      horizontal_dist        = OpenStudio.convert(horizontal_dist,"m","ft").get

      return {
        "util_dist"                   => util_dist,
        "ht_roof"                     => ht_roof,
        "nominal_flr2flr_height"      => nominal_flr2flr_height,
        "horizontal_dist"             => horizontal_dist,
        "num_of_above_ground_stories" => num_of_above_ground_stories,
        "mech_rm_in_bsmt"             => mech_rm_in_bsmt
      }
    end

    # This method finds the centroid of the ceiling line on a given story furthest from the specified point.  It only
    # takes into account ceilings that above conditioned spaces that are not plenums.  A line can be defined between the
    # supplied point (we'll call it point O) and the ceiling line centroid furthest from that point(we'll call it point A).
    # We will call this line AO.  If the full_length input argument is set to true the method will also return the point
    # where line AO intercepts the ceiling line on the other side of the building.  Note that the method only looks at x
    # and y coordinates and ignores the z coordinate of the point you pass it.  The method assumes that the ceilings of
    # all of the spaces on the floor you pass it are flat so generally ignores their z components as well.  This was done
    # to avoid further complicating things with 3D geometry.  If the ceilings of all of the spaces in the building story
    # you pass the method are not flat it will still work but pretend as though the ceilings are flat by ignoring the z
    # coordinate.
    #
    # The method works by going through each space in the supplied building story and finding the ones which are
    # conditioned (either heated or cooled) and which are not considered plenums.  It then goes through the surfaces of
    # the conditioned spaces and finds the ones which have an OpenStudio SurfaceType of 'RoofCeiling'.  It then goes
    # through each point on that surface and makes lines going from the current point (CP) to the previous point (PP).  It
    # calculates the centroid (LC) of the line formed between PP and CP by averaging each coordinate of PP and CP.  It then
    # determines which LC is furthest from the supplied point (point O) and this becomes point A.  Note that point A is not
    # necessarily on the outside of a building since no checks are made on where line P lies in the building (only that it
    # is on a RoofCeiling above a conditioned space that is not a plenum).  For example in the LargeOffice building
    # archetype point P generally lies on one of the short edges of the trapezoids forming the perimeter spaces.  This is
    # if this reference point (O) is the center of the building.
    #
    # The inputs arguments are are:
    # building_story:  OpenStudio BuildingStory object.  A building story defined in OpenStudio.
    # target_cent:  Array.  The point you supply from which you want to find the furthest ceiling line centroid (point O
    #               in the description above).  This point should be a one dimensional array containing at least two
    #               elements target_cent[0] = x, target_cent[1] = y.  The array can have more points but they will be
    #               ignored.  This point should be inside the building.
    # tol:  Float.  The tolerence used by the method when rounding geometry (default is 8 digits after decimal).
    # full_length:  Boolean true/false
    #               The switch which tells the method whether or not it should find, and supply, the point where line AO (
    #               as defined above) intercepts the other side of the building.  It is defaulted to false, meaning it
    #               will only return points A and O.  If it set to 'true' it will return the point where line AO
    #               intercepts the other side of the building.  It does this by going through all of the ceiling lines
    #               in the specified building story and determining if any intercept line AO (let us call each intercepts
    #               point C).  It then runs through each intercept (point C) and determines which C makes line AOC the
    #               longest.
    #
    # The output is the following hash.
    #
    # {
    #   start_point:  Hash.  A hash which defines point A and provides a bunch of other information (see below),
    #   mid_point:  Hash.  This is a hash containing the array defining the point you passed the method in the first
    #               place.,
    #   end_point:  Hash.  If full_length was set to true then this defines point C and provides a bunch of other
    #               information (see below).  If full_length was not set to false or undefined then this is set to nil.
    #
    # The structure of the hashes start_point and end_point are identical.  I will only define the hash start_point below
    # noting differences for end_point.
    #
    # start_point: {
    #   space:  OpenStudio Space object.  The space that contains point A (or point C if in the end_point hash).,
    #   surface:  OpenStudio Surface object.  The surface in space that contains point A (should have a RoofCeiling
    #             SpaceType).  In the case of the end_point hash this is the surface that contains point C.,
    #   verts:  Two dimmensional array.  The points defining ':surface'.  These points are in the building coordinate
    #           system (rather than the space coordinate system).  These points are ordered clockwise when viewed with the
    #           surface normal pointed towards the viewer.  The array would be structured as follows:
    #           [1st point, 2nd point, ..., last point].  Each point is an array as follows:  [x coord, y coord, z coord].
    #           The points are in meters.,
    #   line:  Hash.  A hash defining the line containing point A (point C if this is in the 'end_point' hash).  See
    #          definition below.
    # }
    #
    # 'line' has the identical structure in the start_point and end_point hashes.  I will define it once but note any
    # differences for when it is containing in the start_point and end_point hashes.
    #
    # line: {
    #   verta:  Array.  The end point of the line containing point A (when in the start_point hash) or point C (when in
    #           the end_point hash).  It is formed as [x, y, z].  It is in the building coordinate system, in meters.
    #   ventb:  Array.  The start point of the line containing point A (when in the start_point hash) or point C (when in
    #           the end_point hash).  It is formed as [x, y, z].  It is in the building coordinate system, in meters.
    #   int:  Array.  If this is in the start_point hash then this is the centre of the line from vertb to verta.  If this
    #         is in the end_point hash then this is the intercept of the line AO with the line starting with vertb and
    #         ending with verta.  It is formed as [x, y, z].  It is in the building coordinate system, in meters.  If in
    #         the start_point hash then the z coordinate is the average of the z coordinates of verta and vertb.  If in
    #         the end_point hash then the z coordinate is calculated by first determining of the distance of the line
    #         between vertb and verta when only using their x and y coordinates (we will call it the xy_dist).  Then the
    #         distance from just the x and y coordinates of ventb to the x and y coordinates (the only ones provided) of
    #         point C is determined (we will call it the c_dist).  The fraction c_dist/xy_dist is then found and added to
    #         the z coordinate of ventb thus providing the z coordinate of point C.
    #   i:    Integer.  The index of verta in the verts array.
    #   ip:   Integer.  The index of vertb in the verts array.
    #   dist:  If in the start_point hash this is the distance between point A and point O using only the x and y
    #          coordinates of the respective points.  If in the end_point hash this is the distance between point A and
    #          point C using only the x and y coordinates of the respective points.  In meters.
    # }
    #
    def self.get_story_cent_to_edge(building_story:, target_cent:, tol: 8, full_length: false)
      ceiling_start = []
      space_mod = OpenstudioStandards::Space
      building_story.spaces.sort.each do |space|
        if (space_mod.space_heated?(space) || space_mod.space_cooled?(space)) && !space_mod.space_plenum?(space)
          origin = [space.xOrigin.to_f, space.yOrigin.to_f, space.zOrigin.to_f]
          space.surfaces.each do |surface|
            if surface.surfaceType.to_s.upcase == 'ROOFCEILING'
              verts = surface.vertices
              dists = []
              surf_verts = []
              for index in 1..verts.length
                index == verts.length ? i = 0 : i = index
                i == 0 ? ip = verts.length - 1 : ip = i - 1
                verta = [verts[i].x.to_f + origin[0], verts[i].y.to_f + origin[1], verts[i].z.to_f + origin[2]]
                vertb = [verts[ip].x.to_f + origin[0], verts[ip].y.to_f + origin[1], verts[ip].z.to_f + origin[2]]
                cent = [(verta[0] + vertb[0])/2.0 , (verta[1] + vertb[1])/2.0, (verta[2] + vertb[2])/2.0]
                dist = Math.sqrt((target_cent[0].to_f - cent[0])**2 + (target_cent[1].to_f - cent[1])**2)
                dists << {
                    verta: verta,
                    vertb: vertb,
                    int: cent,
                    i: i,
                    ip: ip,
                    dist: dist
                }
                surf_verts << vertb
              end
              max_dist = dists.max_by{|dist_el| dist_el[:dist].to_f}
              ceiling_start << {
                  space: space,
                  surface: surface,
                  verts: surf_verts,
                  line: max_dist
              }
            end
          end
        end
      end

      return nil if ceiling_start.empty?

      furthest_line = ceiling_start.max_by{|wall| wall[:line][:dist].to_f}

      return {start_point: furthest_line, mid_point: target_cent, end_point: nil} unless full_length

      x_dist_ref = (furthest_line[:line][:int][0].round(tol) - target_cent[0].round(tol))
      x_dist_ref = 1 if x_dist_ref == 0
      y_dist_ref = (furthest_line[:line][:int][1].round(tol) - target_cent[1].round(tol))
      y_dist_ref = 1 if y_dist_ref == 0
      x_side_ref = x_dist_ref/x_dist_ref.abs
      y_side_ref = y_dist_ref/y_dist_ref.abs
      linea_eq = get_line_eq(a: target_cent, b: furthest_line[:line][:int], tol: tol)
      ints = []
      ceiling_start.each do |side|
        verts = side[:verts]
        for index in 1..(verts.length)
          index == verts.length ? i = 0 : i = index
          i == 0 ? ip = verts.length-1 : ip = i - 1
          lineb = [verts[i], verts[ip]]
          int = line_int(line_seg: lineb, line: linea_eq, tol: tol)
          next if int.nil?
          x_dist = (int[0].round(tol) - target_cent[0].round(tol))
          x_dist = 1 if x_dist == 0
          y_dist = (int[1].round(tol) - target_cent[1].round(tol))
          y_dist = 1 if y_dist == 0
          x_side = x_dist/x_dist.abs
          y_side = y_dist/y_dist.abs
          next if x_side == x_side_ref && y_side == y_side_ref
          ceil_dist = Math.sqrt((furthest_line[:line][:int][0] - int[0])**2 + (furthest_line[:line][:int][1] - int[1])**2)
          int_dist = Math.sqrt((int[0] - verts[ip][0])**2 + (int[1] - verts[ip][1])**2)
          line_dist = Math.sqrt((verts[i][0] - verts[ip][0])**2 + (verts[i][1] - verts[ip][1])**2)
          z_coord = verts[ip][2] + ((verts[i][2] - verts[ip][2])*int_dist/line_dist)
          ints << {
              ceiling_info: side,
              line: lineb,
              int: [int[0], int[1], z_coord],
              i: i,
              ip: ip,
              dist: ceil_dist
          }
        end
      end

      return nil if ints.empty?
      end_wall = ints.max_by{|wall| wall[:dist].to_f}
      return {
          start_point: furthest_line,
          mid_point: target_cent,
          end_point: {
              space: end_wall[:ceiling_info][:space],
              surface: end_wall[:ceiling_info][:surface],
              verts: end_wall[:ceiling_info][:verts],
              line: {
                  verta: end_wall[:line][0],
                  vertb: end_wall[:line][1],
                  int: end_wall[:int],
                  i: end_wall[:i],
                  ip: end_wall[:ip],
                  dist: end_wall[:dist]
              },
          }
      }
    end

    def self.get_line_eq(a:, b:, tol: 8)
      if a[0].round(tol) == b[0].round(tol) and a[1].round(tol) == b[1].round(tol)
        return {
            slope: 0,
            int: 0,
            inf: true
        }
      elsif a[0].round(tol) == b[0].round(tol)
        return {
            slope: a[0].round(tol),
            int: 1,
            inf: true
        }
      else
        slope = (b[1].round(tol) - a[1].round(tol))/(b[0].round(tol) - a[0].round(tol))
        int = a[1].round(tol) - (slope*a[0].round(tol))
      end
      return {
          slope: slope,
          int: int,
          inf: false
      }
    end

    def self.line_int(line_seg:, line:, tol: 8)
      line[:inf] == true && line[:int] == 1 ? x_cross = line[:slope] : x_cross = nil
      if line_seg[0][0].round(tol) == line_seg[1][0].round(tol) && line_seg[0][1].round(tol) == line_seg[1][1].round(tol)
        if x_cross.nil?
          y_val = line[:slope]*line_seg[0][0] + line[:int]
          y_val.round(tol) == line_seg[0][1].round(tol) ? (return line_seg[0]) : (return nil)
        else
          x_cross.round(tol) == line_seg[0][0].round(tol) ? (return line_seg[0]) : (return nil)
        end
      elsif line_seg[0][0].round(tol) == line_seg[1][0]
        if x_cross.nil?
          y_val = line[:slope]*line_seg[0][0] + line[:int]
          if (line_seg[0][1].round(tol) >= y_val.round(tol) && y_val.round(tol) >= line_seg[1][1].round(tol)) ||
              (line_seg[0][1].round(tol) <= y_val.round(tol) && y_val.round(tol) <= line_seg[1][1].round(tol))
            return [line_seg[0][0] , y_val, line_seg[0][2]]
          else
            return nil
          end
        else
          if x_cross.round(tol) == line_seg[0][0]
            y_val = (line_seg[0][1] + line_seg[1][1])/2
            return [line_seg[0][0] , y_val, line_seg[0][2]]
          else
            return nil
          end
        end
      end
      lineb = get_line_eq(a: line_seg[0], b: line_seg[1], tol: tol)
      if lineb[:slope].round(tol) == 0 && line[:slope].round(tol) == 0
        if x_cross.nil?
          if lineb[:int].round(tol) == line[:int].round(tol)
            x_val = (line_seg[0][0] + line_seg[1][0])/2
            return [x_val, lineb[:slope], line_seg[0][2]]
          else
            return nil
          end
        else
          if (line_seg[0][0].round(tol) <= x_cross.round(tol) && x_cross.round(tol) <= line_seg[1][0].round(tol)) ||
              (line_seg[0][0].round(tol) >= x_cross.round(tol) && x_cross.round(tol) >= line_seg[1][0].round(tol))
            [x_cross, lineb[:slope]]
          else
            return nil
          end
        end
      end
      unless x_cross.nil?
        if (line_seg[0][0].round(tol) <= x_cross.round(tol) && x_cross.round(tol) <= line_seg[1][0].round(tol)) ||
            (line_seg[0][0].round(tol) >= x_cross.round(tol) && x_cross.round(tol) >= line_seg[1][0].round(tol))
          y_val = lineb[:slope]*x_cross + lineb[:int]
          return [x_cross , y_val, line_seg[0][2]]
        else
          return nil
        end
      end
      if lineb[:inf] == true && lineb[:int] == 1
        x_int = lineb[:slope]
        y_int = line[:slope].to_f*x_int + line[:int].to_f
      else
        x_int = (lineb[:int].to_f - line[:int].to_f)/(line[:slope].to_f - lineb[:slope].to_f)
        y_int = lineb[:slope].to_f*x_int + lineb[:int].to_f
      end
      if (line_seg[0][0].round(tol) <= x_int.round(tol) && x_int.round(tol) <= line_seg[1][0].round(tol)) ||
          (line_seg[0][0].round(tol) >= x_int.round(tol) && x_int.round(tol) >= line_seg[1][0].round(tol))
        if (line_seg[0][1].round(tol) >= y_int.round(tol) && y_int.round(tol) >= line_seg[1][1].round(tol)) ||
            (line_seg[0][1].round(tol) <= y_int.round(tol) && y_int.round(tol) <= line_seg[1][1].round(tol))
          return [x_int, y_int, line_seg[0][2]]
        end
      end
      return nil
    end
    module Spaces
      ##
      # Fetch a space's full height, maybe stored as an AdditionalProperty -
      # search for AdditionalProperty feature "space_height".
      #
      # @param space [OpenStudio::Model::Space] a space
      #
      # @return [Float] full height of space (0 if invalid input)
      def self.space_height(space = nil)
        hgt = 0.00
        tag = "space_height"
        return hgt unless space.is_a?(OpenStudio::Model::Space)

        if space.additionalProperties.hasFeature(tag)
          if space.additionalProperties.getFeatureAsDouble(tag).empty?
            space.additionalProperties.resetFeature(tag)
            hgt = TBD.spaceHeight(space)
            space.additionalProperties.setFeature(tag, hgt)
            return hgt
          else
            return space.additionalProperties.getFeatureAsDouble(tag).get
          end
        end

        hgt = TBD.spaceHeight(space)
        space.additionalProperties.setFeature(tag, hgt)

        hgt
      end

      ##
      # Fetch a space's width, maybe stored as an AdditionalProperty -
      # search for AdditionalProperty feature "space_width".
      #
      # @param space [OpenStudio::Model::Space] a space
      #
      # @return [Float] width of a space (0 if invalid input)
      def self.space_width(space = nil)
        wdt = 0.00
        tag = "space_width"
        return wdt unless space.is_a?(OpenStudio::Model::Space)

        if space.additionalProperties.hasFeature(tag)
          if space.additionalProperties.getFeatureAsDouble(tag).empty?
            space.additionalProperties.resetFeature(tag)
            wdt = TBD.spaceWidth(space)
            space.additionalProperties.setFeature(tag, wdt)
            return wdt
          else
            return space.additionalProperties.getFeatureAsDouble(tag).get
          end
        end

        wdt = TBD.spaceWidth(space)
        space.additionalProperties.setFeature(tag, wdt)

        wdt
      end

      ##
      # Return slab-on-grade perimeter (insulation) area for one or more spaces.
      # Solution returns 0 if full basement. Relies on OpenStudio's BOOST-based
      # 'joinAll' & 'buffer'. Boost methods have strict requirements when
      # processing polygons. The solution will yield incorrect estimates with
      # poorly-developed OpenStudio models.
      #
      # @param spaces [Set<OpenStudio::Model::Space>] target spaces
      # @param w [Numeric] perimeter width
      #
      # @return [Numeric] perimeter area (0 if failure)
      def self.perimeter_m2(spaces = [], w = 1.2)
        tag   = "btap_slab_perimeter_m2"
        slabs = []

        spaces = spaces.is_a?(OpenStudio::Model::Space) ? [spaces] : spaces
        spaces = spaces.respond_to?(:to_a) ? spaces.to_a : []
        return [] if spaces.empty?

        bldg = spaces.first.model.getBuilding

        # Check if pre-set as AdditionalProperty.
        if bldg.additionalProperties.hasFeature(tag)
          aire = bldg.additionalProperties.getFeatureAsDouble(tag)

          unless aire.empty?
            return aire.get if aire.get > 0
          end
        end

        # Fetch slabs-on-grade.
        spaces.each do |space|
          t = space.siteTransformation

          slbs = []
          slbs = TBD.facets(space, "all", "floor")
          slbs = slbs.select { |slb| slb.isGroundSurface }
          next if slbs.empty?

          wlls = []
          wlls = TBD.facets(space, "all", "wall")
          wlls = wlls.select { |wll| wll.isGroundSurface }
          next unless wlls.empty?

          slbs.each { |slb| slabs << t * slb.vertices }
        end

        return 0 if slabs.empty?
        return 0 unless w.is_a?(Numeric)
        return 0 if w < 0.1

        # Slab surfaces might not site perfectly at Z-axis '0'. Flatten.
        slabs = slabs.map { |slab| TBD.flatten(slab) }
        ctr   = 0
        total = 0

        # OpenStudio's 'joinAll' is sensitive to the order/sequence of polygons.
        # A model may hold 20 slabs: a first call to 'joinAll' may successfully
        # merge all 20 into 3 groups. A follow-up call may finally unite all.
        while slabs.size != 1
          break if ctr > 100

          slabs = OpenStudio.joinAll(slabs.shuffle, 0.001)
          ctr  += 1
        end

        # If multiple unions, possibly dealing with separate pavillions. Add up.
        slabs.each do |slab|
          polyg = TBD.poly(slab, false, true, true, true, :cw)
          next if polyg.empty?

          offset = OpenStudio.buffer(polyg, -w, 0.1)
          next if offset.empty?

          offset = offset.get
          area   = OpenStudio.getArea(polyg)
          m2     = OpenStudio.getArea(offset)
          next if m2.empty?
          next if area.empty?

          total += area.get - m2.get
        end

        # Add as AdditionalProperty (if missing) for future calls.
        if total > 0
          unless bldg.additionalProperties.hasFeature(tag)
            bldg.additionalProperties.setFeature(tag, total)
          end
        end

        total
      end
    end

    module Surfaces
      def self.filter_subsurfaces_by_types(subsurfaces, subSurfaceTypes)
        if subSurfaceTypes.kind_of?(String)
          temp = subSurfaceTypes
          subSurfaceTypes = Array.new()
          subSurfaceTypes.push(temp)
        end
        subSurfaceTypes.each do |subSurfaceType|
          unless OpenStudio::Model::SubSurface::validSubSurfaceTypeValues.include?(subSurfaceType)
            raise("ERROR: Invalid surface type = #{subSurfaceType} Correct Values are: #{OpenStudio::Model::SubSurface::validSubSurfaceTypeValues}")
          end
        end
        return_array = Array.new()
        if subSurfaceTypes.size == 0 or subSurfaceTypes[0].upcase == "All".upcase
          return_array = self
        else
          subsurfaces.each do |subsurface|
            subSurfaceTypes.each do |subSurfaceType|
              if subsurface.subSurfaceType == subSurfaceType
                return_array.push(subsurface)
              end
            end
          end
        end
        return return_array
      end

      # This method creates a new construction based on the current, changes
      # the rsi and assigns the construction to the current surface. Most of the
      # meat of this method is in the construction class. Testing is done there.
      def self.set_surfaces_construction_conductance(surfaces, conductance)
        surfaces.each do |surface|

          # A bit of acrobatics to get the construction object from the
          # ConstrustionBase object's name.
          construction = OpenStudio::Model::getConstructionByName(surface.model, surface.construction.get.name.to_s).get

          # Create a new construction with the requested conductance value based
          # on the current construction.
          new_construction = BTAP::Resources::Envelope::Constructions::customize_opaque_construction(surface.model, construction, conductance)
          surface.setConstruction(new_construction)
        end
        return surfaces
      end

      # This method sets the boundary condition for a surface and it's matching
      # surface. If set to adiabatic, it will remove all subsurfaces since E+
      # cannot have adiabatic sub surfaces.
      def self.set_surfaces_boundary_condition(model, surfaces, boundaryCondition)
        surfaces = BTAP::Common::validate_array(model, surfaces, "Surface")
        if OpenStudio::Model::Surface::validOutsideBoundaryConditionValues.include?(boundaryCondition)
          surfaces.each do |surface|
            if boundaryCondition == "Adiabatic"
              #need to remove subsurface as you cannot have a adiabatic surface with a
              #subsurface.
              surface.subSurfaces.each do |subsurface|
                subsurface.remove
              end

              #A bug with adiabatic surfaces. They do not hold the default contruction.
              surface.setConstruction(surface.construction.get()) if surface.isConstructionDefaulted
            end

            surface.setOutsideBoundaryCondition(boundaryCondition)
            adj_surface = surface.adjacentSurface
            unless adj_surface.empty?
              adj_surface.get.setOutsideBoundaryCondition(boundaryCondition)
            end
          end
        else
          puts "ERROR: Invalid Boundary Condition = " + boundary_condition
          puts "Correct Values are:"
          puts OpenStudio::Model::Surface::validOutsideBoundaryConditionValues
        end
      end

      def self.filter_by_boundary_condition(surfaces, boundary_conditions)
        if boundary_conditions.kind_of?(String)
          temp = boundary_conditions
          boundary_conditions = Array.new()
          boundary_conditions.push(temp)
        end

        # Ensure boundary conditions are valid.
        boundary_conditions.each do |boundary_condition|
          unless OpenStudio::Model::Surface::validOutsideBoundaryConditionValues.include?(boundary_condition)
            raise "ERROR: Invalid Boundary Condition = " + boundary_condition + "Correct Values are:" + OpenStudio::Model::Surface::validOutsideBoundaryConditionValues.to_s
          end
        end
        return_array = Array.new()

        if boundary_conditions.size == 0 or boundary_conditions[0].upcase == "All".upcase
          return_array = surfaces
        else
          surfaces.each do |surface|
            boundary_conditions.each do |condition|
              if surface.outsideBoundaryCondition == condition
                return_array.push(surface)
              end
            end
          end
        end
        return return_array
      end

      def self.filter_by_surface_types(surfaces, surfaceTypes)
        if surfaceTypes.kind_of?(String)
          temp = surfaceTypes
          surfaceTypes = Array.new()
          surfaceTypes.push(temp)
        end
        surfaceTypes.each do |surfaceType|
          unless OpenStudio::Model::Surface::validSurfaceTypeValues.include?(surfaceType)
            raise("ERROR: Invalid surface type = #{surfaceType} Correct Values are: #{OpenStudio::Model::Surface::validSurfaceTypeValues}")
          end
        end
        return_array = Array.new()
        if surfaceTypes.size == 0 or surfaceTypes[0].upcase == "All".upcase
          return_array = self
        else
          surfaces.each do |surface|
            surfaceTypes.each do |surfaceType|
              if surface.surfaceType == surfaceType
                return_array.push(surface)
              end
            end
          end
        end
        return return_array
      end

      # 2018-09-27 Chris Kirney
      # This method takes a surface in the x-y plane (z coordinates are
      # ignored) with an upwardly pointing normal and turns it into convex
      # quadrialaterals. If the original surface is already a convex
      # quadrilateral then this method will go to a lot of trouble to return
      # the same thing (only with the coordinates of the points rounded). If
      # the surface is already a concave surface then this method will return it
      # broken into a bunch of quadrilaters (maybe a triangle here and there).
      # Neither of the above are especially useful. However, the point of this
      # method is if you pass this a concave surface it will return convex
      # surfaces that you can then use with other methods that only apply to
      # convex surfaces (such as a method which fits skylights into a roof).
      # Note that surfaces per say are not returned. Rather, an array containing
      # 4 points arranged in counter clockwise order is returned. These points
      # are also in the x-y plane with an upwardly pointing normal. No z
      # coordinate is returned.
      #
      # The method works by first looking for upward pointing lines. It then
      # looks for cooresponding downward pointing lines. Since all of the
      # surfaces are closed there should always be enough upward and downward
      # pointing lines. Horizontal lines are ignored. It then checks to see
      # which y projections of the upward and downward pointing lines overlap.
      # It then sees which of these overlaping lines overlap. Ultimately you
      # wind up with a whole bunch of overlapping y projections that coorespond
      # with different upward pointing lines. These overlapping y projects are
      # either unique, or they precisely match other overlapping y projections.
      # The point is that, in the case of a convex shape, an upward pointing
      # line may overlap with some lines close, and some far away, with some
      # lines in between. The method then sorts through the overlapping y
      # projections to see which are closest to a given upward pointing line.
      # It keeps the unique ones, and the ones that are closest. The end result
      # should be downward pointing line segments that correspond to an upward
      # pointing line segment with no intervening lines. The last part of
      # the method assembles the quadrilaterals from the remaining downward
      # pointing line segments which correspond with a given upward pointing
      # line segment.
      def self.make_convex_surfaces(surface:, tol: 12)

        # Note that points on surfaces are given counterclockwise when looking
        # at the surface from the opposite direction as the outward normal (i.e.
        # the outward normal is pointing at you). I use point_a1, point_a2,
        # point_b1 and point b2 lots. For this, point_a refers to vectors
        # pointing up. In this case point_a1 is at the top of the vector and
        # point_a2 is at the bottom of the vector. Contrarily, point_b refers to
        # vectors pointing down. In this case point_b1 is at the bottom of the
        # vector and point_b2 is at the top. All of this comes about because I
        # cycle through the points starting at the 2nd point and and going to
        # the last point. I count vectors as starting from the last point and
        # going toward the current point. See following where P1 through P4 are
        # the points. When cycling through a is where you start and b is where
        # you end. the o is the tip of the outward normal pointing at you.
        #    P2b------------aP1
        #     a              b
        #     |              |
        #     |      o       |
        #     |              |
        #     b              a
        #     P3a-----------bP4

        surf_verts = []

        # Get the vertices from the surface, keep the x and y coordinates, and
        # turn the vertices from OpenStudio's data structure to a differet one
        # which is a little easier to deal with. Also, round them to the given
        # tolerance. This is done because some numbers that should match don't
        # because of tiny errors.
        surface.vertices.each do |vert|
          surf_vert = {
              x: vert.x.to_f.round(tol),
              y: vert.y.to_f.round(tol),
              z: vert.z.to_f
          }
          surf_verts << surf_vert
        end

        # If the surface is a triangle or less then do nothing and return it.
        return surf_verts if surf_verts.length <= 3

        # Adding the first vertex to the end so that it is accounted for.
        surf_verts << surf_verts[0]

        # Following we go through the points, look for upward pointing lines,
        # then look for downward pointing lines to their left (only to the left
        # because everything goes counter-clockwise). If there is a line find
        # how much the current upward pointing line overlaps with it in the
        # y direction.
        overlap_segs = []
        new_surfs = []
        for i in 1..(surf_verts.length - 1)

          # Is this line segment pointing up? If no, then ignore it and go to
          # the next line segment.
          if surf_verts[i][:y] > surf_verts[i - 1][:y]

            # Go through each line segment
            for j in 1..(surf_verts.length - 1)

              # Is the line segment to the left of the current (index i) line
              # segment? If no, then ignore it and go to the next one. I revised
              # this to check if the start or end of the current (index i) line
              # segment is to the left of the line segment being checked.
              if surf_verts[j][:x] < surf_verts[i][:x] || surf_verts[j - 1][:x] < surf_verts[i - 1][:x]

                # Is the line segment pointing down? If no, then ignore it and
                # go to the next line segment.
                if surf_verts[j][:y] < surf_verts[j - 1][:y]

                  # Do the y coordinates of the line segment overlap with the
                  # current (index i) line segment? If no then ignore it and go
                  # to the next line segment.
                  overlap_y = line_segment_overlap_y?(point_a1: surf_verts[i][:y], point_a2: surf_verts[i - 1][:y], point_b1: surf_verts[j][:y], point_b2: surf_verts[j - 1][:y])
                  unless overlap_y[:overlap_start].nil? || overlap_y[:overlap_end].nil?
                    unless overlap_y[:overlap_start] == overlap_y[:overlap_end]
                      overlap_seg = {
                          index_a1: i,
                          index_a2: i - 1,
                          index_b1: j,
                          index_b2: j - 1,
                          point_b1: surf_verts[j],
                          point_b2: surf_verts[j - 1],
                          overlap_y: overlap_y
                      }
                      overlap_segs << overlap_seg
                    end
                  end
                end
              end
            end
          end
        end

        # This part:
        # 1. Subdivides the overlapping segments found above into either
        #    unique overlaps between the upward and downward pointing lines or
        #    overlapping segments that exactly match one another.
        # 2. Goes through each upward pointing line and finds the closest
        #    overlapping downward pointing line segments (if these downward
        #    pointing segments belong together they are re-attached).
        # 3. Makes quadrilaterals (or triangles as the case may be) out of
        #    each upward pointing line and the closest downward pointing line
        #    segment.
        if overlap_segs.length > 1

          # Subdivide the overlapping segments found above into either
          # unique overlaps between the upward and downward pointing lines or
          # overlapping segments that exactly match one another.
          overlap_segs = subdivide_overlaps(overlap_segs: overlap_segs)

          # Remove redundant overlapping segments
          recheck = true
          while recheck
            recheck = false

            # Go through each overlapping segment and look for duplicate segments
            overlap_segs.each_with_index do |ind_overlap_seg, seg_index|

              # Find duplicate overlapping segments
              redundant_segs = overlap_segs.select { |check_seg| check_seg == ind_overlap_seg}

              # Remove the first one and then restart the while loop to recompile the seg_index
              if redundant_segs.size > 1
                overlap_segs.delete_at(seg_index)
                recheck = true
              end
            end
          end

          for i in 1..(surf_verts.length - 1)

            # Does the line point up? No then ignore and go on to the next one.
            if surf_verts[i][:y] > surf_verts[i - 1][:y]

              # Finds the closest overlapping downward pointing line segments
              # that correspond to this upward pointing line (if some of these
              # downward pointing segments belong together then re-attached
              # them).
              closest_overlaps = get_overlapping_segments(overlap_segs: overlap_segs, index: i, point_a1: surf_verts[i], point_a2: surf_verts[i - 1])
              closest_overlaps = closest_overlaps.sort_by {|closest_overlap| closest_overlap[:overlap_y][:overlap_start]}

              # Create the quadrilaterals out of the downward pointing line
              # segments closest to the current upward pointing line.
              for j in 0..(closest_overlaps.length - 1)
                new_surf = []
                z_loc = surf_verts[closest_overlaps[j][:index_a1]][:z]
                y_loc = closest_overlaps[j][:overlap_y][:overlap_start]
                x_loc = line_segment_overlap_x_coord(y_check: y_loc, point_b1: surf_verts[closest_overlaps[j][:index_a1]], point_b2: surf_verts[closest_overlaps[j][:index_a2]])
                new_surf << {x: x_loc.to_f.round(tol), y: y_loc.to_f.round(tol), z: z_loc.to_f.round(tol)}
                x_loc = line_segment_overlap_x_coord(y_check: y_loc, point_b1: closest_overlaps[j][:point_b1], point_b2: closest_overlaps[j][:point_b2])
                z_loc = surf_verts[closest_overlaps[j][:index_b2]][:z]
                new_surf << {x: x_loc.to_f.round(tol), y: y_loc.to_f.round(tol), z: z_loc.to_f.round(tol)}
                y_loc = closest_overlaps[j][:overlap_y][:overlap_end]
                x_loc = line_segment_overlap_x_coord(y_check: y_loc, point_b1: closest_overlaps[j][:point_b1], point_b2: closest_overlaps[j][:point_b2])
                z_loc = surf_verts[closest_overlaps[j][:index_b1]][:z]
                new_surf << {x: x_loc.to_f.round(tol), y: y_loc.to_f.round(tol), z: z_loc.to_f.round(tol)}
                x_loc = line_segment_overlap_x_coord(y_check: y_loc, point_b1: surf_verts[closest_overlaps[j][:index_a1]], point_b2: surf_verts[closest_overlaps[j][:index_a2]])
                z_loc = surf_verts[closest_overlaps[j][:index_a2]][:z]
                new_surf << {x: x_loc.to_f.round(tol), y: y_loc.to_f.round(tol), z: z_loc.to_f.round(tol)}
                # Check if this should be a triangle.
                for k in 0..(new_surf.length - 1)
                  break_now = false
                  for l in 0..(new_surf.length - 1)
                    next if k == l
                    if (new_surf[k][:x] == new_surf[l][:x]) && (new_surf[k][:y] == new_surf[l][:y])
                      new_surf.delete_at(l)
                      break_now = true
                      break
                    end
                  end
                  if break_now == true
                    break
                  end
                end
                new_surfs << new_surf
              end
            end
          end
        elsif overlap_segs.length == 1

          # There is only one overlapping downward line, thus this is a
          # quadrilateral already so just return it. Remove the last vertex as
          # we had artificially added it at the start.
          surf_verts.pop
          new_surfs << surf_verts
        end
        return new_surfs
      end

      # This method takes the y projections of a bunch of overlapping line
      # segments and sorts them to determines which are unique and, if they are
      # not unique, which is closest to the current, upwardly pointing, line.
      # If several overlapping segments belong to the same line they are put
      # together (after the 'subdivide_overlaps' method broke them apart). The
      # end result is the method returns the closet point downward pointing line
      # segments closest to the given upward pointing line segment.
      #
      # overlap_segs: This is an array of hashes that looks like:
      #   {
      #     index_a1: i,
      #     index_a2: i-1,
      #     index_b1: j,
      #     index_b2: j-1,
      #     point_b1: surf_verts[j],
      #     point_b2: surf_verts[j-1],
      #     overlap_y: overlap_y
      #   }
      #
      # index_a1: The index of the array of points that cooresponds with the top of line a (points up)
      # index_a1: The index of the array of points that cooresponds with the bottom of line a (points up)
      # index_b1: The index of the array of points that cooresponds with the bottom of line b (points down)
      # index_b1: The index of the array of points that cooresponds with the top of line b (points down)
      # point_b1: The coordinates of the bottom of line b
      # point_b2: The coordinates of the top of line b
      #
      # overlap_y: A hash that contains the coordinates of the top and bottom of
      # the y projection of the overlapping lines (line a and line b)
      #   overlap_y = {
      #     overlap_start: overlap_start,
      #     overlap_end: overlap_end
      #   }
      # overlap_start: The y coordinate of the top of the overlap
      # overlap_end:   The y coordinate of the bottom of the overlap
      #
      # index: The index of the array of points that cooresponds with the top of of the current upward pointing line.
      #
      # point_a1:  The coordinates of the top of the first line
      # point_a2:  The coordinates of the  bottom of the first line
      #
      # This naming convention was chosen because this method was originally
      # designed to work with the 'make_concave_surfaces' method (see above).
      # That method choses lines that point up and then sees where they overlap
      # with lines pointing down. The point_1 of each line is the end of the
      # line. In this case a lines point up and b lines point down.
      def self.get_overlapping_segments(overlap_segs:, index:, point_a1:, point_a2:)
        closest_overlaps = []
        linea_overlaps = []

        # This goes through all the line segments and determines which
        # correspond to the current upward pointing line segment(line a). It
        # also determines the x coordinate distance between the top and bottom
        # of the overlapping portions of the line segments.
        curr_overlap_segs = overlap_segs.select { |seg| (seg[:index_a1] == index) && (seg[:index_a2] == (index - 1)) }
        curr_overlap_segs.each do |overlap_seg|
          line_a_x_top = line_segment_overlap_x_coord(y_check: overlap_seg[:overlap_y][:overlap_start], point_b1: point_a1, point_b2: point_a2)
          line_a_x_bottom = line_segment_overlap_x_coord(y_check: overlap_seg[:overlap_y][:overlap_end], point_b1: point_a1, point_b2: point_a2)
          line_b_x_top = line_segment_overlap_x_coord(y_check: overlap_seg[:overlap_y][:overlap_start], point_b1: overlap_seg[:point_b1], point_b2: overlap_seg[:point_b2])
          line_b_x_bottom = line_segment_overlap_x_coord(y_check: overlap_seg[:overlap_y][:overlap_end], point_b1: overlap_seg[:point_b1], point_b2: overlap_seg[:point_b2])
          x_distance_top = line_a_x_top - line_b_x_top
          x_distance_bottom = line_a_x_bottom - line_b_x_bottom
          linea_overlap = {
            dx_top: x_distance_top,
            dx_bottom: x_distance_bottom,
            overlap: overlap_seg
          }
          linea_overlaps << linea_overlap
        end

        # This sorts through the overlapping downward pointing line segments
        # corresponding to the current upward pointing line a. The overlapping
        # downward pointing line segments closest to the current upward pointing
        # line segment are kept. The other are discarded. Unique overlapping
        # line segments are kept as well. There should only be unique
        # overlapping line segments or overlapping line segments that precisely
        # match one another because of the 'subdivide_overlaps' method which
        # this method is supposed to work with.
        linea_overlaps.each do |line_a_overlap|
          overlaps = linea_overlaps.select { |seg| seg[:overlap][:overlap_y] == line_a_overlap[:overlap][:overlap_y]}
          if overlaps.size > 1
            redundant_overlap = closest_overlaps.select { |dup_seg| dup_seg[:overlap_y] == overlaps[0][:overlap][:overlap_y] }
            closest_overlaps << (overlaps.min_by { |dup_seg| dup_seg[:dx_top] })[:overlap] if redundant_overlap.empty?
          elsif overlaps.size == 1
            closest_overlaps << overlaps[0][:overlap]
          end
        end

        # This combines the line segments that belong together. These were
        # broken apart because of the 'subdivide_overlaps' method.
        overlap_exts = [closest_overlaps[0]]
        for j in 0..(closest_overlaps.length - 1)
          index = 0
          found = false
          for l in 0..(overlap_exts.length - 1)
            if overlap_exts[l][:index_b1] == closest_overlaps[j][:index_b1] && overlap_exts[l][:index_b2] == closest_overlaps[j][:index_b2]
              index = l
              found = true
              break
            end
          end
          if found == false
            overlap_exts << closest_overlaps[j]
            index = overlap_exts.length - 1
          end
          for k in 0..(closest_overlaps.length - 1)
            if (closest_overlaps[j][:index_b1] == closest_overlaps[k][:index_b1]) && (closest_overlaps[j][:index_b2] == closest_overlaps[k][:index_b2])
              if closest_overlaps[k][:overlap_y][:overlap_start] >= overlap_exts[index][:overlap_y][:overlap_start]
                overlap_exts[index][:overlap_y][:overlap_start] = closest_overlaps[k][:overlap_y][:overlap_start]
              end
              if closest_overlaps[k][:overlap_y][:overlap_end] <= overlap_exts[index][:overlap_y][:overlap_end]
                overlap_exts[index][:overlap_y][:overlap_end] = closest_overlaps[k][:overlap_y][:overlap_end]
              end
            end
          end
        end
        return overlap_exts
      end

      # This method was originally written to work with the
      # 'make_concave_surfaces' method above.It takes the y-components of a
      # bunch of line segemnts and cuts them up until they either are unique (no
      # other overlapping components) or they match the y-components of other
      # line segments. overlap_segs: This is an array of hashes that looks like:
      # {
      #   index_a1: i,
      #   index_a2: i-1,
      #   index_b1: j,
      #   index_b2: j-1,
      #   point_b1: surf_verts[j],
      #   point_b2: surf_verts[j-1],
      #   overlap_y: overlap_y
      # }
      #
      # index_a1:  The index of the array of points that cooresponds with the top of line a (points up)
      # index_a1:  The index of the array of points that cooresponds with the bottom of line a (points up)
      # index_b1:  The index of the array of points that cooresponds with the bottom of line b (points down)
      # index_b1:  The index of the array of points that cooresponds with the top of line b (points down)
      # point_b1:  The coordinates of the bottom of line b
      # point_b2:  The coordinates of the top of line b
      #
      # overlap_y: A hash that contains the coordinates of the top and bottom of
      #            the y projection of the overlapping lines (line a and line b)
      #   overlap_y = {
      #     overlap_start: overlap_start,
      #     overlap_end: overlap_end
      #   }
      # overlap_start:  The y coordinate of the top of the overlap
      # overlap_end:  The y coordinate of the bottom of the overlap
      def self.subdivide_overlaps(overlap_segs:)
        restart = true

        # Keep doing this until the y projections of the lines are either unique
        # or the match the y projections of other lines.
        while restart == true
          restart = false
          overlap_segs.each_with_index do |overlap_seg, curr_seg_index|
            for j in 0..(overlap_segs.length - 1)

              # Skip this y projection if it is the same as that in overlap_seg
              if overlap_seg == overlap_segs[j]
                next
              end

              # Check to see if the y projection of line a overlaps with the y
              # projection of line b
              overlap_segs_overlap = line_segment_overlap_y?(point_a1: overlap_seg[:overlap_y][:overlap_start], point_a2: overlap_seg[:overlap_y][:overlap_end], point_b1: overlap_segs[j][:overlap_y][:overlap_end], point_b2: overlap_segs[j][:overlap_y][:overlap_start])

              # If the y projections of the two lines overlap then the
              # components of overlap_segs_overlap should not be nil.
              unless ((overlap_segs_overlap[:overlap_start].nil?) || (overlap_segs_overlap[:overlap_end].nil?))

                # If the two overlaping segments start and end at the same point
                # then do nothing and go to the next segment.
                if (overlap_seg[:overlap_y][:overlap_start] == overlap_segs[j][:overlap_y][:overlap_start]) && (overlap_seg[:overlap_y][:overlap_end] == overlap_segs[j][:overlap_y][:overlap_end])
                  next

                  # If the start point of one overlapping segment shares the
                  # end point of the other overlapping segment then they are not
                  # really overlapping. Ignore and go to the next point.
                elsif overlap_segs_overlap[:overlap_start] == overlap_segs_overlap[:overlap_end]
                  next

                  # If the overlap_seg segment covers beyond the overlap_segs[j]
                  # segment then break overlap_seg into three smaller pieces:
                  # - One piece for where overlap_seg starts to where overlap_segs[j] starts;
                  # - One piece to cover overlap_segs[j] (the middle part); and
                  # - One piece for where overlap_segs[j] ends to where overlap_seg ends (the bottom part).
                  # The overlap_segs[j] remains as it is associated with another
                  # upward pointing line segment. If overlap_seg starts at the
                  # same point as overlap_segs[j] or ends at the same point as
                  # overlap_segs[j] then overlap_seg is broken into two pieces
                  # (no mid piece).
                elsif (overlap_seg[:overlap_y][:overlap_start] >= overlap_segs[j][:overlap_y][:overlap_start]) && (overlap_seg[:overlap_y][:overlap_end] <= overlap_segs[j][:overlap_y][:overlap_end])

                  # If the overlap_seg and overlap_segs[j] start at the same
                  # point replace overlap_seg with two segments ( one top and
                  # one bottom).
                  if overlap_seg[:overlap_y][:overlap_start] == overlap_segs[j][:overlap_y][:overlap_start]
                    overlap_top = {
                        index_a1: overlap_seg[:index_a1],
                        index_a2: overlap_seg[:index_a2],
                        index_b1: overlap_seg[:index_b1],
                        index_b2: overlap_seg[:index_b2],
                        point_b1: overlap_seg[:point_b1],
                        point_b2: overlap_seg[:point_b2],
                        overlap_y: overlap_segs_overlap
                    }
                    overlap_bottom_over = {
                        overlap_start: overlap_segs_overlap[:overlap_end],
                        overlap_end: overlap_seg[:overlap_y][:overlap_end]
                    }
                    overlap_bottom = {
                        index_a1: overlap_seg[:index_a1],
                        index_a2: overlap_seg[:index_a2],
                        index_b1: overlap_seg[:index_b1],
                        index_b2: overlap_seg[:index_b2],
                        point_b1: overlap_seg[:point_b1],
                        point_b2: overlap_seg[:point_b2],
                        overlap_y: overlap_bottom_over
                    }
                    # Delete the existing y projection overlaps and replace it
                    # with the ones we just made.
                    overlap_segs.delete_at(curr_seg_index)
                    overlap_segs << overlap_top
                    overlap_segs << overlap_bottom
                  elsif overlap_seg[:overlap_y][:overlap_end] == overlap_segs[j][:overlap_y][:overlap_end]

                    # If the overlap_seg and overlap_segs[j] end at the same
                    # point replace overlap_seg with two segments ( one top and
                    # one bottom).
                    overlap_top_over = {
                        overlap_start: overlap_seg[:overlap_y][:overlap_start],
                        overlap_end: overlap_segs_overlap[:overlap_start]
                    }
                    overlap_top = {
                        index_a1: overlap_seg[:index_a1],
                        index_a2: overlap_seg[:index_a2],
                        index_b1: overlap_seg[:index_b1],
                        index_b2: overlap_seg[:index_b2],
                        point_b1: overlap_seg[:point_b1],
                        point_b2: overlap_seg[:point_b2],
                        overlap_y: overlap_top_over
                    }
                    overlap_bottom = {
                        index_a1: overlap_seg[:index_a1],
                        index_a2: overlap_seg[:index_a2],
                        index_b1: overlap_seg[:index_b1],
                        index_b2: overlap_seg[:index_b2],
                        point_b1: overlap_seg[:point_b1],
                        point_b2: overlap_seg[:point_b2],
                        overlap_y: overlap_segs_overlap
                    }

                    # Delete the existing y projection overlaps and replace it
                    # with the ones we just made.
                    overlap_segs.delete_at(curr_seg_index)
                    overlap_segs << overlap_top
                    overlap_segs << overlap_bottom
                  elsif (overlap_seg[:overlap_y][:overlap_start] > overlap_segs[j][:overlap_y][:overlap_start]) && (overlap_seg[:overlap_y][:overlap_end] < overlap_segs[j][:overlap_y][:overlap_end])

                    # If the overlap_seg stretches above and below
                    # overlap_segs[j] then break overlap_seg into three pieces
                    # (one top, one middle, one bottom).
                    overlap_top_over = {
                        overlap_start: overlap_seg[:overlap_y][:overlap_start],
                        overlap_end: overlap_segs_overlap[:overlap_start]
                    }
                    overlap_top = {
                        index_a1: overlap_seg[:index_a1],
                        index_a2: overlap_seg[:index_a2],
                        index_b1: overlap_seg[:index_b1],
                        index_b2: overlap_seg[:index_b2],
                        point_b1: overlap_seg[:point_b1],
                        point_b2: overlap_seg[:point_b2],
                        overlap_y: overlap_top_over
                    }
                    overlap_mid = {
                        index_a1: overlap_seg[:index_a1],
                        index_a2: overlap_seg[:index_a2],
                        index_b1: overlap_seg[:index_b1],
                        index_b2: overlap_seg[:index_b2],
                        point_b1: overlap_seg[:point_b1],
                        point_b2: overlap_seg[:point_b2],
                        overlap_y: overlap_segs_overlap
                    }
                    overlap_bottom_over = {
                        overlap_start: overlap_segs_overlap[:overlap_end],
                        overlap_end: overlap_seg[:overlap_y][:overlap_end]
                    }
                    overlap_bottom = {
                        index_a1: overlap_seg[:index_a1],
                        index_a2: overlap_seg[:index_a2],
                        index_b1: overlap_seg[:index_b1],
                        index_b2: overlap_seg[:index_b2],
                        point_b1: overlap_seg[:point_b1],
                        point_b2: overlap_seg[:point_b2],
                        overlap_y: overlap_bottom_over
                    }

                    # Delete the existing y projection overlaps and replace it
                    # with the ones we just made.
                    overlap_segs.delete_at(curr_seg_index)
                    overlap_segs << overlap_top
                    overlap_segs << overlap_mid
                    overlap_segs << overlap_bottom
                  end
                  restart = true
                  break

                  # If the overlap_segs[j] segment covers beyond the overlap_seg
                  # segment then break overlap_segs[j] into three smaller
                  # pieces:
                  # - One piece for where overlap_segs[j] starts to where overlap_seg starts;
                  # - One piece to cover overlap_seg (the middle part); and
                  # - One piece for where overlap_seg ends to where overlap_segs[j] ends (the bottom part).
                  # The overlap_seg remains as it is associated with another
                  # upward pointing line segment. If overlap_segs[j] starts at
                  # the same point as overlap_seg or ends at the same point as
                  # overlap_seg then overlap_segs[j] is broken into two pieces
                  # (no mid piece).
                elsif overlap_seg[:overlap_y][:overlap_start] <= overlap_segs[j][:overlap_y][:overlap_start] && overlap_seg[:overlap_y][:overlap_end] >= overlap_segs[j][:overlap_y][:overlap_end]

                  # If the overlap_seg and overlap_segs[j] start at the same
                  # point replace overlap_segs[j] with two segments (one top and
                  # one bottom).
                  if overlap_seg[:overlap_y][:overlap_start] == overlap_segs[j][:overlap_y][:overlap_start]
                    overlap_top = {
                        index_a1: overlap_segs[j][:index_a1],
                        index_a2: overlap_segs[j][:index_a2],
                        index_b1: overlap_segs[j][:index_b1],
                        index_b2: overlap_segs[j][:index_b2],
                        point_b1: overlap_segs[j][:point_b1],
                        point_b2: overlap_segs[j][:point_b2],
                        overlap_y: overlap_segs_overlap
                    }
                    overlap_bottom_over = {
                        overlap_start: overlap_segs_overlap[:overlap_end],
                        overlap_end: overlap_segs[j][:overlap_y][:overlap_end]
                    }
                    overlap_bottom = {
                        index_a1: overlap_segs[j][:index_a1],
                        index_a2: overlap_segs[j][:index_a2],
                        index_b1: overlap_segs[j][:index_b1],
                        index_b2: overlap_segs[j][:index_b2],
                        point_b1: overlap_segs[j][:point_b1],
                        point_b2: overlap_segs[j][:point_b2],
                        overlap_y: overlap_bottom_over
                    }

                    # Delete the existing y projection overlaps and replace it
                    # with the ones we just made.
                    overlap_segs.delete_at(j)
                    overlap_segs << overlap_top
                    overlap_segs << overlap_bottom
                  elsif overlap_seg[:overlap_y][:overlap_end] == overlap_segs[j][:overlap_y][:overlap_end]

                    # If the overlap_seg and overlap_segs[j] end at the same
                    # point replace overlap_segs[j] with two segments (one top
                    # and one bottom).
                    overlap_top_over = {
                        overlap_start: overlap_segs[j][:overlap_y][:overlap_start],
                        overlap_end: overlap_segs_overlap[:overlap_start]
                    }
                    overlap_top = {
                        index_a1: overlap_segs[j][:index_a1],
                        index_a2: overlap_segs[j][:index_a2],
                        index_b1: overlap_segs[j][:index_b1],
                        index_b2: overlap_segs[j][:index_b2],
                        point_b1: overlap_segs[j][:point_b1],
                        point_b2: overlap_segs[j][:point_b2],
                        overlap_y: overlap_top_over
                    }
                    overlap_bottom = {
                        index_a1: overlap_segs[j][:index_a1],
                        index_a2: overlap_segs[j][:index_a2],
                        index_b1: overlap_segs[j][:index_b1],
                        index_b2: overlap_segs[j][:index_b2],
                        point_b1: overlap_segs[j][:point_b1],
                        point_b2: overlap_segs[j][:point_b2],
                        overlap_y: overlap_segs_overlap
                    }

                    # Delete the existing y projection overlaps and replace it
                    # with the ones we just made.
                    overlap_segs.delete_at(j)
                    overlap_segs << overlap_top
                    overlap_segs << overlap_bottom
                  elsif overlap_seg[:overlap_y][:overlap_start] < overlap_segs[j][:overlap_y][:overlap_start] && overlap_seg[:overlap_y][:overlap_end] > overlap_segs[j][:overlap_y][:overlap_end]

                    # If the overlap_segs[j] stretches above and below
                    # overlap_seg then break overlap_segs[j] into three pieces
                    # (one top, one middle, one bottom).
                    overlap_top_over = {
                        overlap_start: overlap_segs[j][:overlap_y][:overlap_start],
                        overlap_end: overlap_segs_overlap[:overlap_start]
                    }
                    overlap_top = {
                        index_a1: overlap_segs[j][:index_a1],
                        index_a2: overlap_segs[j][:index_a2],
                        index_b1: overlap_segs[j][:index_b1],
                        index_b2: overlap_segs[j][:index_b2],
                        point_b1: overlap_segs[j][:point_b1],
                        point_b2: overlap_segs[j][:point_b2],
                        overlap_y: overlap_top_over
                    }
                    overlap_mid = {
                        index_a1: overlap_segs[j][:index_a1],
                        index_a2: overlap_segs[j][:index_a2],
                        index_b1: overlap_segs[j][:index_b1],
                        index_b2: overlap_segs[j][:index_b2],
                        point_b1: overlap_segs[j][:point_b1],
                        point_b2: overlap_segs[j][:point_b2],
                        overlap_y: overlap_segs_overlap
                    }
                    overlap_bottom_over = {
                        overlap_start: overlap_segs_overlap[:overlap_end],
                        overlap_end: overlap_segs[j][:overlap_y][:overlap_end]
                    }
                    overlap_bottom = {
                        index_a1: overlap_segs[j][:index_a1],
                        index_a2: overlap_segs[j][:index_a2],
                        index_b1: overlap_segs[j][:index_b1],
                        index_b2: overlap_segs[j][:index_b2],
                        point_b1: overlap_segs[j][:point_b1],
                        point_b2: overlap_segs[j][:point_b2],
                        overlap_y: overlap_bottom_over
                    }

                    # Delete the existing y projection overlaps and replace it
                    # with the ones we just made.
                    overlap_segs.delete_at(j)
                    overlap_segs << overlap_top
                    overlap_segs << overlap_mid
                    overlap_segs << overlap_bottom
                  end
                  restart = true
                  break

                # If overlap_seg covers the top of overlap_segs[j] then break
                # overlap_seg into a top and an overlap portion ond break
                # overlap_segs[j] into an overlap portion and a bottom portion.
                elsif (overlap_seg[:overlap_y][:overlap_start] >= overlap_segs[j][:overlap_y][:overlap_start]) && (overlap_seg[:overlap_y][:overlap_end] <= overlap_segs[j][:overlap_y][:overlap_start]) && (overlap_seg[:overlap_y][:overlap_end] > overlap_segs[j][:overlap_y][:overlap_end])
                  overlap_top_over = {
                      overlap_start: overlap_seg[:overlap_y][:overlap_start],
                      overlap_end: overlap_segs_overlap[:overlap_start]
                  }
                  overlap_top = {
                      index_a1: overlap_seg[:index_a1],
                      index_a2: overlap_seg[:index_a2],
                      index_b1: overlap_seg[:index_b1],
                      index_b2: overlap_seg[:index_b2],
                      point_b1: overlap_seg[:point_b1],
                      point_b2: overlap_seg[:point_b2],
                      overlap_y: overlap_top_over
                  }
                  overlap_mid_seg = {
                      index_a1: overlap_seg[:index_a1],
                      index_a2: overlap_seg[:index_a2],
                      index_b1: overlap_seg[:index_b1],
                      index_b2: overlap_seg[:index_b2],
                      point_b1: overlap_seg[:point_b1],
                      point_b2: overlap_seg[:point_b2],
                      overlap_y: overlap_segs_overlap
                  }
                  overlap_mid_segs = {
                      index_a1: overlap_segs[j][:index_a1],
                      index_a2: overlap_segs[j][:index_a2],
                      index_b1: overlap_segs[j][:index_b1],
                      index_b2: overlap_segs[j][:index_b2],
                      point_b1: overlap_segs[j][:point_b1],
                      point_b2: overlap_segs[j][:point_b2],
                      overlap_y: overlap_segs_overlap
                  }
                  overlap_bottom_over = {
                      overlap_start: overlap_segs_overlap[:overlap_end],
                      overlap_end: overlap_segs[j][:overlap_y][:overlap_end]
                  }
                  overlap_bottom = {
                      index_a1: overlap_segs[j][:index_a1],
                      index_a2: overlap_segs[j][:index_a2],
                      index_b1: overlap_segs[j][:index_b1],
                      index_b2: overlap_segs[j][:index_b2],
                      point_b1: overlap_segs[j][:point_b1],
                      point_b2: overlap_segs[j][:point_b2],
                      overlap_y: overlap_bottom_over
                  }

                  # Delete the existing y projection overlaps and replace it
                  # with the ones we just made.
                  if curr_seg_index > j
                    overlap_segs.delete_at(curr_seg_index)
                    overlap_segs.delete_at(j)
                  else
                    overlap_segs.delete_at(j)
                    overlap_segs.delete_at(curr_seg_index)
                  end
                  overlap_segs << overlap_top
                  overlap_segs << overlap_mid_seg
                  overlap_segs << overlap_mid_segs
                  overlap_segs << overlap_bottom
                  restart = true
                  break
                elsif (overlap_seg[:overlap_y][:overlap_start] >= overlap_segs[j][:overlap_y][:overlap_end]) && (overlap_seg[:overlap_end] < overlap_segs[j][:overlap_end]) && (overlap_seg[:overlap_y][:overlap_start] <= overlap_segs[j][:overlap_y][:overlap_start])

                  # If overlap_seg covers the bottom of overlap_segs[j] then
                  # break overlap_segs[j] into a top and an overlap portion
                  # and break overlap_seg into an overlap portion and a bottom
                  # portion.
                  overlap_top_over = {
                      overlap_start: overlap_segs[j][:overlap_y][:overlap_start],
                      overlap_end: overlap_segs_overlap[:overlap_start]
                  }
                  overlap_top = {
                      index_a1: overlap_segs[j][:index_a1],
                      index_a2: overlap_segs[j][:index_a2],
                      index_b1: overlap_segs[j][:index_b1],
                      index_b2: overlap_segs[j][:index_b2],
                      point_b1: overlap_segs[j][:point_b1],
                      point_b2: overlap_segs[j][:point_b2],
                      overlap_y: overlap_top_over
                  }
                  overlap_mid_seg = {
                      index_a1: overlap_seg[:index_a1],
                      index_a2: overlap_seg[:index_a2],
                      index_b1: overlap_seg[:index_b1],
                      index_b2: overlap_seg[:index_b2],
                      point_b1: overlap_seg[:point_b1],
                      point_b2: overlap_seg[:point_b2],
                      overlap_y: overlap_segs_overlap
                  }
                  overlap_mid_segs = {
                      index_a1: overlap_segs[j][:index_a1],
                      index_a2: overlap_segs[j][:index_a2],
                      index_b1: overlap_segs[j][:index_b1],
                      index_b2: overlap_segs[j][:index_b2],
                      point_b1: overlap_segs[j][:point_b1],
                      point_b2: overlap_segs[j][:point_b2],
                      overlap_y: overlap_segs_overlap
                  }
                  overlap_bottom_over = {
                      overlap_start: overlap_segs_overlap[:overlap_end],
                      overlap_end: overlap_seg[:overlap_y][:overlap_end]
                  }
                  overlap_bottom = {
                      index_a1: overlap_seg[:index_a1],
                      index_a2: overlap_seg[:index_a2],
                      index_b1: overlap_seg[:index_b1],
                      index_b2: overlap_seg[:index_b2],
                      point_b1: overlap_seg[:point_b1],
                      point_b2: overlap_seg[:point_b2],
                      overlap_y: overlap_bottom_over
                  }

                  # Delete the existing y projection overlaps and replace it
                  # with the ones we just made.
                  if curr_seg_index > j
                    overlap_segs.delete_at(curr_seg_index)
                    overlap_segs.delete_at(j)
                  else
                    overlap_segs.delete_at(j)
                    overlap_segs.delete_at(curr_seg_index)
                  end
                  overlap_segs << overlap_top
                  overlap_segs << overlap_mid_seg
                  overlap_segs << overlap_mid_segs
                  overlap_segs << overlap_bottom
                  restart = true
                  break
                end
              end
            end
            if restart == true
              break
            end
          end
        end
        return overlap_segs
      end

      # This method determines if the y component of 2 lines overlap.
      # point_a1:  The top of the first line
      # point_a2:  The bottom of the first line
      # point_b1:  The bottom of the second line
      # point_b2:  The top of the second line.
      # This naming convention was chosen because this method was originally
      # designed to work with the 'make_concave_surfaces' method (see above).
      # That method choses lines that point up and then sees where they overlap
      # with lines pointing down. The point_1 of each line is the end of the
      # line. In this case a lines point up and b lines point down.
      def self.line_segment_overlap_y?(point_a1:, point_a2:, point_b1:, point_b2:)
        overlap_start = nil
        overlap_end = nil

        # If line a overlaps with the bottom of line b do this:
        if (point_a1 >= point_b1) && (point_a2 <= point_b1)
          overlap_start = point_a1
          overlap_end = point_b1

          # This checks if all of line b is overlapped by line a
          if point_a1 >= point_b2
            overlap_start = point_b2
          end

          # If line a overlaps with the top of line b do this:
        elsif (point_a1 >= point_b2) && (point_a2 <= point_b2)
          overlap_start = point_b2
          overlap_end = point_a2

          # This checks if all of line b is overlapped by line a
          if point_a2 <= point_b1
            overlap_end = point_b1
          end

          # This checks if all of line a fits in line b
        elsif (point_a1 <= point_b2) && (point_a2 >= point_b1)
          overlap_start = point_a1
          overlap_end = point_a2
        end

        # Overlap vectors always point down. Thus overlap_start is the y
        # location of the top of the overlap vector and overlap_end is the y
        # location of the bottom of the overlap vector. The overlap vector will
        # later be constructed using point_b1 and point_b2 and checking which
        # overlaps are closest (and not obstructed) by other overlaps.
        overlap_y = {
            overlap_start: overlap_start,
            overlap_end: overlap_end
        }
        return overlap_y
      end

      # This method determines the x coordinate of where a given y coordinate
      # crosses a given line.
      # y_check:  The y coordinate that you want to determine the x coordinate for on a line
      # point_b1: The coordinates of the bottom of the line
      # point_b2: The coordinates of the top of the line
      def self.line_segment_overlap_x_coord(y_check:, point_b1:, point_b2:)
        # If the line is vertical then all x coordinates are the same
        if point_b1[:x] == point_b2[:x]
          xcross = point_b2[:x]
          # If the line is horizontal you cannot find the y intercept
        elsif (point_b1[:y] == point_b2[:y])
          raise("This line is horizontal so no y intercept can be found.")
          # Otherwise determine the line coefficients and get the intercept
        else
          a = (point_b1[:y] - point_b2[:y]) / (point_b1[:x] - point_b2[:x])
          b = point_b1[:y] - a * point_b1[:x]
          xcross = (y_check - b) / a
        end
        return xcross
      end

      # This method finds the centroid of a surface using the point averaging
      # method. OpenStudio already has something which does this but you have
      # to turn something into a special OpenStudio surface first which you may
      # not want to do.
      def self.surf_centroid(surf:)
        new_surf_cent = {
            x: 0,
            y: 0,
            z: 0
        }
        surf.each do |surf_vert|
          new_surf_cent[:x] += surf_vert[:x]
          new_surf_cent[:y] += surf_vert[:y]
          new_surf_cent[:z] += surf_vert[:z]
        end
        new_surf_cent[:x] /= surf.length
        new_surf_cent[:y] /= surf.length
        new_surf_cent[:z] /= surf.length
        return new_surf_cent
      end

      # This method calculates the surface area of a 2-D polygon from an array
      # of OpenStudio vertices. It ignores any z vertices. This method assumes
      # that the polygon is complete, has no holes, does not cross itself, and
      # that the vertices are provided in counter-clockwise order. This method
      # is used in cases when you want to find the area of something before
      # creating an OpenStudio surface/subsurface.
      #
      # @param vertices [Array[OpenStudio::Point3d]]
      # @return [Float] Area of polygon represented by the vertices.
      def self.getSurfaceAreafromVertices(vertices:)
        area = 0.0
        numberVertices = vertices.size

        # Check that a polygon is actually provided and not just a line or
        # point. Return 0 if the vertices are a line or point.
        return 0.0 if numberVertices < 3

        # Go through the vertices and get the cross product. This adopted from:
        # https://web.archive.org/web/20100405070507/http://valis.cs.uiuc.edu/~sariel/research/CG/compgeom/msg00831.html
        vertices.each_with_index do |vertex, i|
          j = (i + 1) % numberVertices
          area += vertex.x.to_f * vertices[j].y.to_f
          area -= vertex.y.to_f * vertices[j].x.to_f
        end
        return area
      end

      # Calculate the perimeter from a set of OpenStudio vertices. Calculated by
      # iterating through vertex pairs, subtracting the difference, and getting
      # the length of the returned Vector3d object.
      #
      # @param vertices [Array[OpenStudio::Point3d]]
      # @return [Float] Perimeter from the vertices.
      def self.getSurfacePerimeterFromVertices(vertices:)
        perimeter = 0.0
        return 0.0 if vertices.size < 2
        (vertices.size - 1).times do |i|
          perimeter += (vertices[i] - vertices[(i + 1) % vertices.size]).length
        end
        return perimeter
      end
    end # module Surfaces
  end # module Geometry
end
