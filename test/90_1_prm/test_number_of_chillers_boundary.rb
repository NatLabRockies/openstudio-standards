require_relative '../helpers/minitest_helper'

# Unit test of the PRM chiller count at the 800 ton per-chiller limit
class AppendixGPRMTests < Minitest::Test
  def prm_chiller_count_for(cap_tons)
    model = OpenStudio::Model::Model.new
    loop = OpenStudio::Model::PlantLoop.new(model)
    loop.sizingPlant.setLoopType('Cooling')
    chiller = OpenStudio::Model::ChillerElectricEIR.new(model)
    chiller.setReferenceCapacity(OpenStudio.convert(cap_tons, 'ton', 'W').get)
    loop.addSupplyBranchForComponent(chiller)
    OpenStudio::Model::PumpVariableSpeed.new(model).addToNode(loop.supplyInletNode)

    std = Standard.build('90.1-PRM-2019')
    assert(std.plant_loop_apply_prm_number_of_chillers(loop))
    loop.supplyComponents.count { |sc| sc.to_ChillerElectricEIR.is_initialized }
  end

  def test_number_of_chillers_at_800_ton_boundary
    { 600 => 2, 799 => 2, 800 => 2, 1000 => 2, 1600 => 2, 1601 => 3, 2400 => 3 }.each do |tons, expected|
      assert_equal(expected, prm_chiller_count_for(tons), "Wrong chiller count for #{tons} tons")
    end
  end
end
