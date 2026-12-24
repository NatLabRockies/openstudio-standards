require_relative '../helpers/minitest_helper'
require_relative 'prm_check'
require_relative 'prm_test_model_generator'

# Part of the ASHRAE 90.1 Appendix G Performance Rating Method (PRM) baseline automation implementation test suite
# Checks that baseline fenestration is flush with the exterior wall and has no shading devices (Table G3.1 #5)
class AppendixGPRMTests < Minitest::Test
  # Create a single-space model with one south wall hosting
  # a recessed window with a shading control, a frame with reveals, and an overhang
  #
  # @param setback [Double] distance (m) by which the window is recessed into the wall
  # @return [Array] model, window
  def create_fenestration_test_model(setback)
    model = OpenStudio::Model::Model.new
    space = OpenStudio::Model::Space.new(model)

    # South wall in the y = 0 plane, outward normal -y
    wall_vertices = OpenStudio::Point3dVector.new
    wall_vertices << OpenStudio::Point3d.new(0, 0, 3)
    wall_vertices << OpenStudio::Point3d.new(0, 0, 0)
    wall_vertices << OpenStudio::Point3d.new(10, 0, 0)
    wall_vertices << OpenStudio::Point3d.new(10, 0, 3)
    wall = OpenStudio::Model::Surface.new(wall_vertices, model)
    wall.setSpace(space)

    # Window recessed into the wall (towards +y)
    window_vertices = OpenStudio::Point3dVector.new
    window_vertices << OpenStudio::Point3d.new(2, setback, 2)
    window_vertices << OpenStudio::Point3d.new(2, setback, 1)
    window_vertices << OpenStudio::Point3d.new(8, setback, 1)
    window_vertices << OpenStudio::Point3d.new(8, setback, 2)
    window = OpenStudio::Model::SubSurface.new(window_vertices, model)
    window.setSurface(wall)
    window.setSubSurfaceType('FixedWindow')

    # Interior blind
    blind = OpenStudio::Model::Blind.new(model)
    shading_control = OpenStudio::Model::ShadingControl.new(blind)
    window.addShadingControl(shading_control)

    # Frame with reveals
    frame = OpenStudio::Model::WindowPropertyFrameAndDivider.new(model)
    frame.setOutsideRevealDepth(0.1)
    frame.setInsideRevealDepth(0.1)
    frame.setInsideSillDepth(0.1)
    window.setWindowPropertyFrameAndDivider(frame)

    # Overhang
    window.addOverhang(0.5, 0.1)

    return model, window
  end

  def test_fenestration_shading_controls_removed
    std = Standard.build('90.1-PRM-2019')
    model, window = create_fenestration_test_model(0.15)
    refute_empty(window.shadingControls)

    assert(std.model_remove_fenestration_shading_controls(model))
    assert_empty(window.shadingControls, 'Window should not have shading controls in the baseline.')
    assert_empty(model.getShadingControls, 'Model should not have shading controls in the baseline.')
  end

  def test_fenestration_recesses_removed
    std = Standard.build('90.1-PRM-2019')
    model, window = create_fenestration_test_model(0.15)
    wall_plane = window.surface.get.plane

    assert(std.model_remove_fenestration_recesses(model))

    # Window is flush with the wall
    window.vertices.each do |vertex|
      assert_in_delta(0.0, (vertex - wall_plane.project(vertex)).length, 1.0e-6, "#{window.name} should be flush with its parent wall.")
    end
    assert_in_delta(6.0, window.grossArea, 1.0e-6, 'Window area should not change.')
  end

  def test_fenestration_frames_removed
    std = Standard.build('90.1-PRM-2019')
    model, window = create_fenestration_test_model(0.15)

    # Non-exterior window with its own frame should keep it
    interior_frame = OpenStudio::Model::WindowPropertyFrameAndDivider.new(model)
    interior_wall = window.surface.get.clone(model).to_Surface.get
    interior_wall.subSurfaces.each(&:remove)
    interior_wall.setOutsideBoundaryCondition('Adiabatic')
    interior_window = OpenStudio::Model::SubSurface.new(window.vertices, model)
    interior_window.setSurface(interior_wall)
    interior_window.setWindowPropertyFrameAndDivider(interior_frame)
    assert_equal('Adiabatic', interior_window.outsideBoundaryCondition)
    refute(window.windowPropertyFrameAndDivider.empty?)

    assert(std.model_remove_fenestration_frames(model))
    assert(window.windowPropertyFrameAndDivider.empty?, 'Exterior window should not have a frame and divider in the baseline.')
    assert(interior_window.windowPropertyFrameAndDivider.is_initialized, 'Non-exterior sub-surfaces should keep their frame and divider.')
    assert_equal(1, model.getWindowPropertyFrameAndDividers.size, 'Unused frame and divider objects should be removed.')
  end

  def test_fenestration_flush_window_unchanged
    std = Standard.build('90.1-PRM-2019')
    model, window = create_fenestration_test_model(0.0)
    original_vertices = window.vertices.map { |v| [v.x, v.y, v.z] }

    assert(std.model_remove_fenestration_recesses(model))
    assert_equal(original_vertices, window.vertices.map { |v| [v.x, v.y, v.z] })
  end

  def test_fenestration_overhangs_removed
    std = Standard.build('90.1-PRM-2019')
    model, = create_fenestration_test_model(0.15)
    refute_empty(model.getShadingSurfaces)

    assert(std.model_remove_external_shading_devices(model))
    assert_empty(model.getShadingSurfaces, 'Overhangs should not be modeled in the baseline.')
  end

  # Integration test: generate a baseline from a small office whose windows are recessed,
  # framed, shaded by a blind and an overhang
  def test_fenestration_shading_recess_baseline
    model_hash = prm_test_helper('fenestration_shading_recess', require_prototype = true, require_baseline = true)
    check_fenestration_shading_recess(model_hash['prototype'], model_hash['baseline'])
  end
end
