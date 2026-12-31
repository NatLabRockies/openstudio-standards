require_relative '../helpers/minitest_helper'

class TestSpaceType < Minitest::Test
    def test_water_heater_efficiency_lookup
        std = Standard.build('90.1-2019')
        volume_gal = 10.0
        capacity_btu_per_hr = 20_472
        water_heater_mixed = nil
        fuel_type = 'Electricity'
        wh_props = std.water_heater_mixed_get_efficiency_requirement(water_heater_mixed, fuel_type, capacity_btu_per_hr, volume_gal)
        # this is a valid lookup for the water heater data data, so not sure why the test checks for an empty hash
        # assert(wh_props == {})

        volume_gal = 19.9
        capacity_btu_per_hr = 20_472
        water_heater_mixed = nil
        fuel_type = 'NaturalGas'
        wh_props = std.water_heater_mixed_get_efficiency_requirement(water_heater_mixed, fuel_type, capacity_btu_per_hr, volume_gal)
        assert_equal(0.6483, wh_props['uniform_energy_factor_base'])
        assert_equal(0.0017, wh_props['uniform_energy_factor_volume_allowance'])

        volume_gal = 19.9
        capacity_btu_per_hr = 135_000
        water_heater_mixed = nil
        fuel_type = 'Oil'
        wh_props = std.water_heater_mixed_get_efficiency_requirement(water_heater_mixed, fuel_type, capacity_btu_per_hr, volume_gal)
        assert_equal(0.6194, wh_props['uniform_energy_factor_base'])
        assert_equal(0.0016, wh_props['uniform_energy_factor_volume_allowance'])

        volume_gal = 19.9
        capacity_btu_per_hr = 150_000
        water_heater_mixed = nil
        fuel_type = 'NaturalGas'
        wh_props = std.water_heater_mixed_get_efficiency_requirement(water_heater_mixed, fuel_type, capacity_btu_per_hr, volume_gal)
        assert_equal(0.80, wh_props['thermal_efficiency'])
    end

    # Create an air loop that is always available, and optionally serves a dwelling unit
    def create_air_loop(model, dwelling: false)
        air_loop_hvac = OpenStudio::Model::AirLoopHVAC.new(model)
        air_loop_hvac.setAvailabilitySchedule(model.alwaysOnDiscreteSchedule)
        return air_loop_hvac unless dwelling

        space_type = OpenStudio::Model::SpaceType.new(model)
        space_type.setName('MidriseApartment Apartment')
        floor_print = OpenStudio::Point3dVector.new
        [[0, 0], [0, 10], [10, 10], [10, 0]].each { |x, y| floor_print << OpenStudio::Point3d.new(x, y, 0) }
        space = OpenStudio::Model::Space.fromFloorPrint(floor_print, 3, model).get
        space.setSpaceType(space_type)
        zone = OpenStudio::Model::ThermalZone.new(model)
        space.setThermalZone(zone)
        air_loop_hvac.addBranchForZone(zone)
        return air_loop_hvac
    end

    def test_energy_recovery_ventilator_flow_limit
        # limits are in the cooling record only in 1A and 1B, both records in 4A, and the heating record only in 7A
        expected_limits_cfm = { '1A' => 500, '1B' => 5000, '4A' => 80, '7A' => 80 }
        ['90.1-2016', '90.1-2019'].each do |template|
            std = Standard.build(template)
            air_loop_hvac = create_air_loop(OpenStudio::Model::Model.new)
            expected_limits_cfm.each do |climate_zone, limit_cfm|
                assert_equal(limit_cfm, std.air_loop_hvac_energy_recovery_ventilator_flow_limit(air_loop_hvac, "ASHRAE 169-2013-#{climate_zone}", 0.45), "Unexpected limit for #{template} in #{climate_zone}.")
            end
            # neither record has limits in 3C
            assert_nil(std.air_loop_hvac_energy_recovery_ventilator_flow_limit(air_loop_hvac, 'ASHRAE 169-2013-3C', 0.45))
        end
    end

    def test_energy_recovery_ventilator_flow_limit_dwelling
        # 90.1-2019 requires energy recovery for nontransient dwelling units at any airflow, except in 3C
        # there is no heating record for dwelling units in 3A
        std = Standard.build('90.1-2019')
        air_loop_hvac = create_air_loop(OpenStudio::Model::Model.new, dwelling: true)
        ['1A', '3A', '5A'].each do |climate_zone|
            assert_equal(0, std.air_loop_hvac_energy_recovery_ventilator_flow_limit(air_loop_hvac, "ASHRAE 169-2013-#{climate_zone}", 0.05), "Unexpected limit in #{climate_zone}.")
        end
        assert_nil(std.air_loop_hvac_energy_recovery_ventilator_flow_limit(air_loop_hvac, 'ASHRAE 169-2013-3C', 0.05))
    end
end
