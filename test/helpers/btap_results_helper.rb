require 'fileutils'
require 'minitest'

module BTAP

  # BTAPResultsHelper
  #
  # Helper methods for the BtapResults suite of tests.
  class ResultsHelper < Minitest::Test
    @@cached = (not ENV["BTAP_RESULTS_USE_CACHE"].nil?)
    puts "BTAP Results caching enabled." if @@cached

    def initialize(test_path:, model_name:, run_dir:)
      @test_path         = File.expand_path(test_path)
      @test_filename     = File.basename(test_path, '.rb')
      @model_name        = model_name
      @run_dir           = File.expand_path(run_dir)
      @cache_folder      = File.expand_path("#{__dir__}/../btap_costing/tests/cache/#{@test_filename}")
      @model_cached_path = @cache_folder + "/output.osm"
      @sql_cached_path   = @cache_folder + "/eplusout.sql"
    end

    class << self
      def cached
        return @@cached
      end
    end

    def cache_osm_and_sql_if_env(model_path:, sql_path:)
      unless ENV["BTAP_RESULTS_CACHE_FILES"].nil?
        FileUtils.mkdir_p(@cache_folder)
        FileUtils.cp(model_path, @model_cached_path)
        FileUtils.cp(sql_path, @sql_cached_path)
        puts "Wrote cache files to #{@cache_folder}"
      end
    end

    def get_analysis(output_folder:)
      return BTAP::NoSimAnalysis.new(
        model_path:    @model_cached_path,
        sql_file_path: @sql_cached_path,
        output_folder: output_folder,
        datapoint_id:  'test_run')
    end

    def evaluate_regression_files(test_instance:, cost_result:)
      cost_results_path = "#{@run_dir}/cost_results.json"
      btap_items_path   = "#{@run_dir}/btap_items.json"
      test_instance.assert(
        File.exist?(cost_results_path),
        "Could not find cost_results.json at this path:#{cost_results_path}")

      test_instance.assert(
        File.exist?(cost_results_path),
        "Could not find btap_items.json at this path:#{btap_items_path}")

      regression_files_folder  = "#{File.dirname(@test_path)}/regression_files"
      expected_result_filename = "#{regression_files_folder}/#{@model_name}_expected_result.cost.json"
      test_result_filename     = "#{regression_files_folder}/#{@model_name}_test_result.cost.json"
      test_result_json         = JSON.parse(File.read(cost_results_path))

      FileUtils.rm(test_result_filename) if File.exist?(test_result_filename)
      if File.exist?(expected_result_filename)
        expected_result_json = JSON.parse(File.read(expected_result_filename))
        unless expected_result_json == test_result_json
          FileUtils.cp(cost_results_path, test_result_filename)
          test_instance.assert(false, "Regression test for #{@model_name} produces differences. Examine expected and test result differences in test/btap_costing/tests/regression_files/")
        end
      else
        puts "No expected test file present. Generating expected file #{expected_result_filename}. Please ensure the results are correct."
        FileUtils.cp(cost_results_path, expected_result_filename)
      end
      puts "Regression test for #{@model_name} passed."

      differences = BTAP::get_differences_results_and_items(JSON.parse(File.read(btap_items_path)), test_result_json)
        test_instance.assert(
          differences.empty?,
          "Itemized cost list for #{@model_name} does not match the costing results:\n#{differences.join("\n")}")
    end
  end

  # Check that the itemized cost list (btap_items.json) re-costs to the same
  # totals as the costing results. Totals in cost_results.json are rounded
  # to the dollar, and some costs (e.g. envelope layers) are rounded to the
  # cent per unit before being multiplied by large quantities, so allow a
  # small tolerance.
  # @param btap_items   [Hash] Itemized list of line-items costed
  # @param cost_results [Hash] Human readable summary of costs
  def self.get_differences_results_and_items(btap_items, cost_results)
    cost_list_output = BTAP::Costing.new(attributes: nil).cost_list_items(btap_items: btap_items)
    cost_sum         = cost_results['totals']

    differences = cost_sum.keys.filter_map do |category|
      result_cost = cost_sum[category].to_f
      list_cost   = cost_list_output[category].to_f
      tolerance   = [1.0, 1.0e-4 * result_cost.abs].max
      next if (result_cost - list_cost).abs <= tolerance

      "#{category}: cost results #{result_cost}, itemized cost list #{list_cost.round(2)}"
    end
    return differences
  end
end
