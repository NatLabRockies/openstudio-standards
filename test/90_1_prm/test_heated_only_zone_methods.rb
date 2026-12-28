require_relative '../helpers/minitest_helper'

# Unit tests of the ASHRAE 90.1-2019 PRM methods that decide if a heated-only thermal zone is served by
# the baseline System 9 or 10 (heating and ventilation)
class HeatedOnlyZoneMethodsTest < Minitest::Test
  def setup
    @prm = Standard.build('90.1-PRM-2019')
    @model = OpenStudio::Model::Model.new
  end

  # Create a thermal zone with one space, a thermostat and optionally a standards space type
  #
  # @param name [String] zone name
  # @param standards_space_type [String, nil] standards space type of the space, no space type if nil
  # @param cooled [Boolean] true if the cooling setpoint is below 91 F, false for a heated-only zone
  # @return [OpenStudio::Model::ThermalZone]
  def create_zone(name, standards_space_type, cooled: false)
    zone = OpenStudio::Model::ThermalZone.new(@model)
    zone.setName(name)
    add_space(zone, name, standards_space_type)
    heating_schedule = OpenStudio::Model::ScheduleConstant.new(@model)
    heating_schedule.setValue(21.0)
    cooling_schedule = OpenStudio::Model::ScheduleConstant.new(@model)
    cooling_schedule.setValue(cooled ? 24.0 : 40.0)
    thermostat = OpenStudio::Model::ThermostatSetpointDualSetpoint.new(@model)
    thermostat.setHeatingSetpointTemperatureSchedule(heating_schedule)
    thermostat.setCoolingSetpointTemperatureSchedule(cooling_schedule)
    zone.setThermostatSetpointDualSetpoint(thermostat)
    return zone
  end

  # Add a space with a floor to a thermal zone
  def add_space(zone, name, standards_space_type)
    space = OpenStudio::Model::Space.new(@model)
    space.setName(name)
    unless standards_space_type.nil?
      space_type = OpenStudio::Model::SpaceType.new(@model)
      space_type.setName("#{name} space type")
      space_type.setStandardsSpaceType(standards_space_type)
      space.setSpaceType(space_type)
    end
    floor = OpenStudio::Model::Surface.new(OpenStudio::Point3dVector.new([OpenStudio::Point3d.new(0, 0, 0), OpenStudio::Point3d.new(0, 5, 0), OpenStudio::Point3d.new(5, 5, 0), OpenStudio::Point3d.new(5, 0, 0)]), @model)
    floor.setSpace(space)
    space.setThermalZone(zone)
    return space
  end

  # Transfer air from the source zone to the receiving zone
  def add_mixing(receiving_zone, source_zone)
    zone_mixing = OpenStudio::Model::ZoneMixing.new(receiving_zone)
    zone_mixing.setSourceZone(source_zone)
    zone_mixing.setDesignFlowRate(0.05)
    return zone_mixing
  end

  def test_exchanges_air_without_mixing
    zone = create_zone('Storage', 'storage 50 to 1000 sf - all other')
    create_zone('Office', 'office - open', cooled: true)
    refute(@prm.thermal_zone_exchanges_air_with_cooled_zone?(zone))
  end

  def test_exchanges_air_receiving_from_cooled_zone
    zone = create_zone('Storage', 'storage 50 to 1000 sf - all other')
    cooled_zone = create_zone('Office', 'office - open', cooled: true)
    add_mixing(zone, cooled_zone)
    assert(@prm.thermal_zone_exchanges_air_with_cooled_zone?(zone))
  end

  def test_exchanges_air_transferring_to_cooled_zone
    zone = create_zone('Storage', 'storage 50 to 1000 sf - all other')
    cooled_zone = create_zone('Office', 'office - open', cooled: true)
    add_mixing(cooled_zone, zone)
    assert(@prm.thermal_zone_exchanges_air_with_cooled_zone?(zone))
  end

  def test_exchanges_air_with_heated_only_zone
    zone = create_zone('Storage', 'storage 50 to 1000 sf - all other')
    other_heated_only_zone = create_zone('Stair', 'stairwell')
    add_mixing(zone, other_heated_only_zone)
    refute(@prm.thermal_zone_exchanges_air_with_cooled_zone?(zone))
  end

  def test_exchanges_air_mixing_between_other_zones
    zone = create_zone('Storage', 'storage 50 to 1000 sf - all other')
    cooled_zone_1 = create_zone('Office 1', 'office - open', cooled: true)
    cooled_zone_2 = create_zone('Office 2', 'office - open', cooled: true)
    add_mixing(cooled_zone_1, cooled_zone_2)
    refute(@prm.thermal_zone_exchanges_air_with_cooled_zone?(zone))
  end

  def test_exchanges_air_mixing_without_source_zone
    zone = create_zone('Storage', 'storage 50 to 1000 sf - all other')
    zone_mixing = OpenStudio::Model::ZoneMixing.new(zone)
    zone_mixing.setDesignFlowRate(0.05)
    refute(@prm.thermal_zone_exchanges_air_with_cooled_zone?(zone))
  end

  def test_qualifies_eligible_space_types
    ['storage 50 to 1000 sf - all other', 'storage < 50 sf', 'stairwell', 'vestibule', 'electrical/mechanical', 'restroom - all other', 'Stairwell'].each do |space_type|
      zone = create_zone("Zone #{space_type}", space_type)
      assert(@prm.thermal_zone_qualifies_for_heated_only_system?(zone, 'other nonresidential'), "A heated-only #{space_type} zone should qualify for System 9 or 10.")
    end
  end

  def test_qualifies_ineligible_space_types
    ['office - open', 'corridor - all other', 'lobby - all other', 'dining - all other'].each do |space_type|
      zone = create_zone("Zone #{space_type}", space_type)
      refute(@prm.thermal_zone_qualifies_for_heated_only_system?(zone, 'other nonresidential'), "A heated-only #{space_type} zone should not qualify for System 9 or 10.")
    end
  end

  def test_qualifies_space_without_space_type
    zone = create_zone('No space type', nil)
    refute(@prm.thermal_zone_qualifies_for_heated_only_system?(zone, 'other nonresidential'))
  end

  def test_qualifies_zone_without_spaces
    zone = OpenStudio::Model::ThermalZone.new(@model)
    refute(@prm.thermal_zone_qualifies_for_heated_only_system?(zone, 'other nonresidential'))
  end

  def test_qualifies_zone_with_mixed_space_types
    zone = create_zone('Storage and office', 'storage 50 to 1000 sf - all other')
    add_space(zone, 'Office', 'office - open')
    refute(@prm.thermal_zone_qualifies_for_heated_only_system?(zone, 'other nonresidential'))
  end

  def test_qualifies_zone_with_several_eligible_space_types
    zone = create_zone('Storage and restroom', 'storage 50 to 1000 sf - all other')
    add_space(zone, 'Restroom', 'restroom - all other')
    assert(@prm.thermal_zone_qualifies_for_heated_only_system?(zone, 'other nonresidential'))
  end

  def test_qualifies_eligible_zone_exchanging_air_with_cooled_zone
    zone = create_zone('Restroom', 'restroom - all other')
    cooled_zone = create_zone('Office', 'office - open', cooled: true)
    add_mixing(zone, cooled_zone)
    refute(@prm.thermal_zone_qualifies_for_heated_only_system?(zone, 'other nonresidential'))
  end

  def test_qualifies_heated_only_storage_building
    # Every heated-only zone qualifies in a heated-only storage building, whatever its space type or air transfer
    zone = create_zone('Warehouse', 'office - open')
    cooled_zone = create_zone('Office', 'office - open', cooled: true)
    add_mixing(zone, cooled_zone)
    assert(@prm.thermal_zone_qualifies_for_heated_only_system?(zone, 'heated-only storage'))
  end

  def test_eligible_space_type_data
    keywords = @prm.standards_data['prm_heated_only_space_types'].map { |row| row['space_type_keyword'] }
    assert_equal(['electrical', 'mechanical', 'restroom', 'stair', 'storage', 'vestibule'], keywords.sort)
  end
end
