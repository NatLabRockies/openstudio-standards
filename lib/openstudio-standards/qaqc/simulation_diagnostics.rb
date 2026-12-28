module OpenstudioStandards
  module QAQC
    # Review the EnergyPlus error file, including when a failed run did not produce SQL.
    # @param category [String] reporting category
    # @param err_path [String, nil] explicit error file; otherwise use eplusout.err beside the model SQL
    # @param name_only [Boolean] return metadata only
    # @return [CheckResult, Array<String>] diagnostics or metadata
    # @note This reports simulation diagnostics, not a standards compliance assessment.
    def self.check_energyplus_diagnostics(category, err_path: nil, name_only: false)
      method = 'check_energyplus_diagnostics'
      name = 'EnergyPlus Simulation Diagnostics'
      description = 'Review EnergyPlus completion status, diagnostic counts, and severe and fatal messages.'
      return [name, category, description] if name_only

      sql = @sql
      sql = @model.sqlFile.get if sql.nil? && !@model.nil? && !@model.sqlFile.empty?
      source = err_path
      source = File.join(File.dirname(sql.path.to_s), 'eplusout.err') if source.nil? && !sql.nil?
      if source.nil? || source.to_s.strip.empty?
        return unavailable_energyplus_diagnostics(category, nil, 'No error-file path or simulation SQL path was supplied.',
                                                  fix: 'Supply err_path or connect the SQL file from the intended simulation so the diagnostics check can locate eplusout.err.')
      end

      source = File.expand_path(source.to_s)
      unless File.file?(source)
        return unavailable_energyplus_diagnostics(category, source, "EnergyPlus error file not found: #{source}.",
                                                  fix: 'Verify the simulation output directory and error-file path. Restore the matching eplusout.err file or rerun the simulation if it is missing.')
      end

      result = CheckResult.new(check_method: method, name: name, category: category, description: description,
                               reference_basis: 'EnergyPlus simulation diagnostics')
      begin
        counts = { warning: 0, severe: 0, fatal: 0 }
        entries = []
        current = nil
        completion = 'Unknown or incomplete'
        totals = nil
        simulation_runtime_seconds = nil
        File.foreach(source, encoding: 'bom|utf-8') do |line|
          line = line.chomp
          elapsed = line.match(/Elapsed Time=(?:(\d+)hr\s*)?(?:(\d+)min\s*)?(\d+(?:\.\d+)?)sec/i)
          if elapsed
            simulation_runtime_seconds = (elapsed[1].to_i * 3600) + (elapsed[2].to_i * 60) + elapsed[3].to_f
          end
          primary = line.match(/^\s*\*\*\s*(Warning|Severe|Fatal)\s*\*\*\s*(.*)$/i)
          recurring = line.match(/^\s*\*{5,}\s+\*\*\s*(Severe|Fatal)\s*\*\*\s*(.*)$/i)
          if (match = primary || recurring)
            kind = match[1].downcase.to_sym
            counts[kind] += 1 if primary
            current = nil
            if [:severe, :fatal].include?(kind)
              current = { kind: kind, message: line, group: match[2], recurring: !recurring.nil? }
              entries << current
            end
          elsif current && line.match?(/^\s*(?:\*{5,}\s+)?\*\*\s*~~~\s*\*\*/)
            current[:message] << "\n" << line
          else
            current = nil
          end

          next unless line.match?(/EnergyPlus (?:Completed Successfully|Terminated)/i)

          completion = line.match?(/EnergyPlus Completed Successfully/i) ? 'Completed successfully' : 'Terminated'
          total_match = line.match(/(\d+)\s+Warnings?\s*;\s*(\d+)\s+Severe Errors?/i)
          totals = { warning: total_match[1].to_i, severe: total_match[2].to_i } if total_match
        end
        result.details = {
          source: source, completion: completion,
          simulation_runtime_seconds: simulation_runtime_seconds,
          warning_count: totals ? totals[:warning] : counts[:warning],
          severe_count: totals ? totals[:severe] : counts[:severe], fatal_count: counts[:fatal],
          count_basis: totals ? 'EnergyPlus completion summary; fatal messages counted in file' : 'Observed message records; totals unavailable'
        }
        if result.details[:warning_count].positive?
          result.flags << QAQCFlag.new(severity: :warning, check_method: method,
                                       message: "EnergyPlus reported #{result.details[:warning_count]} warnings; see the error file for details.",
                                       fix: 'Review the warnings in eplusout.err, prioritize recurring or consequential issues, and correct unintended model inputs before accepting the results.')
        end
        entries.each do |entry|
          object_type = "EnergyPlus #{entry[:kind].to_s.capitalize}"
          object_type += ' (recurring summary)' if entry[:recurring]
          result.flags << QAQCFlag.new(severity: :error, check_method: method, object_type: object_type,
                                       message: entry[:message], report_group: entry[:group],
                                       fix: 'Review the reported severe or fatal diagnostic and its continuation lines in eplusout.err, correct the underlying input or resource issue, and rerun the simulation.')
        end
        if result.details[:severe_count].positive? && entries.none? { |entry| entry[:kind] == :severe }
          result.flags << QAQCFlag.new(severity: :error, check_method: method,
                                       message: 'EnergyPlus reported severe errors, but individual severe messages could not be found in the error file.',
                                       fix: 'Review the complete eplusout.err file and simulation logs, including recurring-error summaries, to locate and resolve the severe errors.')
        end
        if completion == 'Terminated' && counts[:fatal].zero?
          result.flags << QAQCFlag.new(severity: :error, check_method: method, message: 'EnergyPlus reported that the simulation terminated.', fix: 'Review the fatal and severe diagnostics and simulation logs, resolve the cause of termination, and rerun the simulation before relying on its results.')
        elsif completion == 'Unknown or incomplete'
          result.flags << QAQCFlag.new(severity: :info, check_method: method,
                                       message: 'No EnergyPlus completion marker was found; the simulation may be incomplete.',
                                       fix: 'Confirm whether the simulation is still running and whether the error file is complete. If the run stopped, investigate its logs and rerun it before accepting results.')
        end
      rescue SystemCallError, IOError => e
        return unavailable_energyplus_diagnostics(category, source, "EnergyPlus error file could not be read: #{e.message}.",
                                                  fix: 'Verify the error-file path, read permissions, and any file locks, then rerun the diagnostics check against the intended simulation output.')
      end
      result
    end

    # @api private
    def self.unavailable_energyplus_diagnostics(category, source, reason, fix: nil)
      method = 'check_energyplus_diagnostics'
      result = CheckResult.new(check_method: method, name: 'EnergyPlus Simulation Diagnostics', category: category,
                               description: 'Review EnergyPlus completion status, diagnostic counts, and severe and fatal messages.',
                               reference_basis: 'EnergyPlus simulation diagnostics', skip_reason: reason,
                               flags: [QAQCFlag.new(severity: :info, check_method: method, message: reason, fix: fix)])
      result.details = { source: source, completion: 'Not assessed', warning_count: nil, severe_count: nil,
                         fatal_count: nil, simulation_runtime_seconds: nil, count_basis: 'Not assessed' }
      result
    end
    private_class_method :unavailable_energyplus_diagnostics
  end
end
