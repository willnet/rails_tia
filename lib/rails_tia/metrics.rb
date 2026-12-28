require 'fileutils'
require 'json'

module RailsTia
  # Record how much work each prediction eliminates.
  #
  # Always record savings and full-run reasons when using selective execution in CI.
  # When JUnit XML is available, also estimate savings using measured durations.
  class Metrics
    def initialize(config:, result:, junit_report: nil, map: nil, map_id: nil)
      @config = config
      @result = result
      @junit_report = junit_report
      @map = map
      @map_id = map_id
    end

    def to_h
      base = {
        'full_run' => @result.full_run?,
        'reason' => @result.reason,
        'reason_code' => @result.reason_code,
        'own_reason_code' => @result.own_reason_code,
        'changed_file_count' => @result.sources.size,
        'changed_file_since_map_count' => @result.sources_since_map&.size,
        'unmatched_file_count' => @result.unmatched_files&.size,
        'selected_spec_count' => @result.specs.size,
        'total_spec_count' => all_specs.size,
        'unmapped_spec_count' => unmapped_specs&.size,
        'added_unmapped_spec_count' => @result.added_unmapped_specs&.size,
        'added_failed_spec_count' => @result.added_failed_specs&.size,
        'spec_ratio' => ratio(@result.specs.size, all_specs.size),
        'map_id' => @map_id,
        'map_commit_sha' => @map&.commit_sha,
        'map_generated_at' => @map&.generated_at&.utc&.iso8601,
        'map_run_id' => @map&.run_id,
      }
      base.merge(time_metrics)
    end

    # Describe the map's selection without full-run rules, or nil when the map could not be used.
    def prediction
      specs = @result.prediction
      return nil if specs.nil?

      data = { 'specs' => specs, 'spec_count' => specs.size, 'spec_ratio' => ratio(specs.size, all_specs.size) }
      data['time_ratio'] = time_ratio(specs) if timed?
      data
    end

    def unmapped_specs
      return nil if @map.nil? || @map.empty?

      @unmapped_specs ||= @map.unmapped_specs(all_specs) - @result.sources - @result.sources_since_map.to_a
    end

    def write(path = @config.metrics_path, data: to_h)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.pretty_generate(data))
      path
    end

    def summary(data = to_h, prediction: nil)
      [selection_summary(data, prediction), unmapped_summary, failed_summary, unmatched_summary].compact.join("\n")
    end

    private

    def selection_summary(data, prediction)
      if data['full_run']
        line = "[rails_tia] Full run: #{data['reason']} (#{data['total_spec_count']} specs)"
        return line if prediction.nil?

        line + format("\n[rails_tia] Prediction without full-run rules: %d / %d (%.1f%%)",
                      prediction['spec_count'], data['total_spec_count'], (prediction['spec_ratio'] || 0) * 100)
      else
        format(
          '[rails_tia] Selected specs: %d / %d (%.1f%%)%s',
          data['selected_spec_count'],
          data['total_spec_count'],
          (data['spec_ratio'] || 0) * 100,
          data['time_ratio'] ? format(' / Estimated runtime %.1f%%', data['time_ratio'] * 100) : '',
        )
      end
    end

    def unmapped_summary = added_summary(@result.added_unmapped_specs, 'missing from the map')

    def failed_summary = added_summary(@result.added_failed_specs, 'that failed when the map was generated')

    def added_summary(specs, description)
      return nil if @result.full_run? || specs.nil? || specs.empty?

      "[rails_tia] Selected #{specs.size} #{specs.size == 1 ? 'spec' : 'specs'} #{description}: #{Fallback.sample(specs)}"
    end

    def unmatched_summary
      files = @result.unmatched_files
      return nil if files.nil? || files.empty?

      "[rails_tia] No specs found for #{files.size} changed #{files.size == 1 ? 'file' : 'files'}: #{Fallback.sample(files)}"
    end

    def all_specs
      @all_specs ||= @config.all_specs
    end

    def timed?
      !(@junit_report.nil? || @junit_report.empty?)
    end

    def seconds(specs)
      durations = @junit_report.durations
      specs.sum { |spec| durations[spec] }
    end

    def time_ratio(specs)
      ratio(seconds(specs), seconds(all_specs))
    end

    def time_metrics
      return {} unless timed?

      selected = seconds(@result.specs)
      total = seconds(all_specs)
      {
        'estimated_seconds' => selected.round(1),
        'total_estimated_seconds' => total.round(1),
        'time_ratio' => ratio(selected, total),
      }
    end

    def ratio(numerator, denominator)
      return nil if denominator.nil? || denominator.zero?

      (numerator.to_f / denominator).round(4)
    end
  end
end
