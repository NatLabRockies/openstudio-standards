# QAQC Guide

The QAQC module runs screening checks on an OpenStudio model and, when simulation results are connected, on its EnergyPlus results. Findings are prompts for review, not a substitute for engineering judgment or a determination of code compliance.

## Basic pre-simulation check

Load a prepared model, run the Model Readiness checklist, inspect the results, and write a report:

```ruby
require 'openstudio'
require 'openstudio-standards'

standard = Standard.build('90.1-2019')
model = standard.safe_load_model('path/to/model.osm')
runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: model)

results = runner.run_checklist(:model_readiness)
results.each do |result|
  puts "#{result.name}: #{result.status} (#{result.flags.size} flags)"
end

runner.create_report(
  name: 'Pre-simulation QAQC',
  output_format: :html,
  output_path: 'qaqc_pre_simulation.html'
)
```

Pass `target_standard:` when you want checks that depend on a particular standard or template to use it. If omitted, standard-dependent checks may be skipped.

## Pre- and post-simulation workflow

Post-simulation checks need SQL results from the same model. Request QAQC output variables before running the simulation, then connect the resulting SQL file to both the model and runner. The standard simulation helper attaches the SQL file to the model; assigning `runner.sql` synchronizes the runner context.

```ruby
require 'openstudio'
require 'openstudio-standards'

target_standard = '90.1-2019'
standard = Standard.build(target_standard)
model = standard.safe_load_model('path/to/model.osm')
runner = OpenstudioStandards::QAQC::QAQCRunner.new(model: model)

runner.run_checklist(:model_readiness, target_standard: target_standard)
runner.prepare_simulation_outputs

run_dir = File.join(Dir.pwd, 'qaqc_simulation')
raise 'EnergyPlus simulation failed' unless standard.model_run_simulation_and_log_errors(model, run_dir)

sql = model.sqlFile.get
begin
  runner.sql = sql
  runner.run_checklist(:simulation_review, target_standard: target_standard)

  runner.create_report(
    name: 'Model QAQC',
    output_format: :both,
    output_path: File.join(Dir.pwd, 'qaqc_results'),
    reference_standard: target_standard
  )
  runner.export_json(json_path: File.join(Dir.pwd, 'qaqc_results.json'))
  runner.export_csv(csv_path: File.join(Dir.pwd, 'qaqc_results.csv'))
ensure
  sql.close
end
```

The model must have a usable weather file for the simulation. `prepare_simulation_outputs` changes the model and does not run or update an existing simulation. Run the simulation after preparing outputs.

## Run a check with custom arguments

Use `run_check` to call one check with its own arguments. This example replaces the `:simulation_review` checklist call in the workflow above; don't run the same check in both places. The standard is passed as a positional argument, and the unmet-hour limit is a keyword argument:

```ruby
result = runner.run_check(
  :check_unmet_hours,
  'Unmet Hours',
  '90.1-2019',
  max_unmet_hrs: 300.0
)
puts "#{result.name}: #{result.status}"
```

The unmet-hour threshold controls only that check; it does not establish overall compliance with ASHRAE 90.1. Use `run_checklist` for a standard checklist and `run_check` or `run_checks` when you need to customize individual check arguments.

## Checklists and outputs

| Checklist | Scope and prerequisites |
| --- | --- |
| `:model_readiness` | Pre-simulation QA for model inputs, configuration, site, geometry, envelope, loads, HVAC, and service water. Some standard-dependent checks require a target standard. |
| `:simulation_review` | Post-simulation QC for diagnostics and performance, excluding calibration and benchmark comparisons. Most checks require matching simulation SQL. EnergyPlus diagnostics can use an error file without SQL. |
| `:reference_alignment` | Limited 90.1 envelope, interior lighting, and HVAC efficiency screening; requires a 90.1 vintage as `target_standard`. Relative or strict comparison mode controls applicable numeric comparisons. This is not a compliance determination. |
| `:utility_bill_calibration` | Compares simulation results with utility bills attached to the model; requires both. |
| `:benchmark_comparison` | Total and end-use EUI and heating/cooling peak comparisons; requires simulation SQL and separately simulated benchmark SQL supplied to the runner or created using `run_benchmark`. The EUI checks also require a target standard. |

Legacy IDs remain supported: `:qa`, `:qc` and `:qc_basic`, `:ashrae_90_1`, and `:calibration` map to their corresponding new names. The legacy `:qc_benchmark` still includes both simulation review and benchmark comparisons.

Checklists accumulate results. Reference Alignment overlaps Model Readiness, but can use different comparison arguments. When selecting both, combine their specs by method and prefer the alignment specs to avoid duplicate results. For example:

```ruby
alignment = OpenstudioStandards::QAQC::QAQCRunner.checklist_specs(:reference_alignment, target_standard: target_standard)
readiness = OpenstudioStandards::QAQC::QAQCRunner.checklist_specs(:model_readiness, target_standard: target_standard)
alignment_methods = alignment.map { |spec| spec[:method] }
runner.run_checks(readiness.reject { |spec| alignment_methods.include?(spec[:method]) } + alignment)
```

Reports are available as HTML, Markdown, or both. `export_json` and `export_csv` provide structured check results. Each result includes a status and flags; a skipped or execution-error check is not a pass. Review the report's prerequisites, findings, and remediation guidance before acting on them.
