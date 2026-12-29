require 'date'
require 'json'
require 'time'
require 'rails_tia/run_report'

module RailsTia
  # Summarize run reports over a period: how often selection falls back to a full run and why, how much of the
  # suite runs, which failures audits missed, how the maps used for prediction change, and how long map
  # generation takes.
  class Stats
    SCHEMA_VERSION = 1
    SOURCES = %w(ci file base unknown).freeze
    COMMON_FIELDS = %w(report_id recorded_at repository run_id commit_sha).freeze
    # Full-run reports list every spec in several fields, so only the fields the summary reads are kept.
    FIELDS = {
      'select' => %w(full_run reason_code forced spec_ratio time_ratio prediction prediction_error
                     changed_files_source base_sha changed_files map_id),
      'audit' => %w(against prediction_id valid missed_specs retry_passed_specs baseline_excluded_specs
                   ignored_specs),
      'map_merge' => %w(map_id map_commit_sha generated_at spec_count source_count edge_count),
      'map_worker' => %w(job node worker suite_seconds),
    }.freeze
    # Nodes and retries of one CI run record the same changes, while a job that evaluates several commits
    # with --base or --changed-files-from records different ones.
    SELECT_RUN = %w(repository run_id commit_sha changed_files_source base_sha changed_files).freeze
    AUDIT_RUN = %w(repository run_id commit_sha against).freeze
    WORKER = %w(repository run_id job node worker).freeze

    Report = Struct.new(:type, :data, :recorded_at)
    class InvalidReport < StandardError; end

    # A date alone means midnight UTC. A time needs an explicit offset, because Ruby would otherwise read it
    # in the local zone of whoever runs the command.
    def self.parse_time(value, option)
      return nil if value.nil?

      if value.match?(/\A\d{4}-\d{2}-\d{2}\z/)
        date = Date.iso8601(value)
        return Time.utc(date.year, date.month, date.day)
      end
      raise ArgumentError unless value.match?(/(?:Z|[+-]\d{2}:?\d{2})\z/)

      Time.iso8601(value)
    rescue ArgumentError
      raise RailsTia::Error, "Invalid #{option}: #{value.inspect} " \
                             '(use a date such as 2026-12-05 or a time such as 2026-12-05T09:00:00+09:00)'
    end

    def self.load(dirs, since: nil, before: nil)
      reports = []
      skipped = []
      dirs.each do |dir|
        raise RailsTia::Error, "Report directory not found: #{dir}" unless File.directory?(dir)

        Dir.glob("**/{#{FIELDS.keys.join(',')}}-*.json", base: dir).sort.each do |relative|
          path = File.join(dir, relative)
          reports << read(path)
        rescue InvalidReport => e
          skipped << { 'path' => path, 'error' => e.message }
        end
      end
      new(reports.uniq { |report| report.data['report_id'] }, skipped: skipped, since: since, before: before)
    end

    # The writers emit UTF-8, which a CI image with LANG=C would otherwise read as US-ASCII.
    def self.read(path)
      type = File.basename(path)[/\A(#{FIELDS.keys.join('|')})-/, 1]
      data = JSON.parse(File.read(path, encoding: Encoding::UTF_8))
      raise InvalidReport, 'not a JSON object' unless data.is_a?(Hash)
      unless data['schema_version'] == RunReport::SCHEMA_VERSION
        raise InvalidReport, "unsupported schema_version #{data['schema_version'].inspect}"
      end
      raise InvalidReport, "type #{data['type'].inspect} does not match the file name" unless data['type'] == type
      raise InvalidReport, 'missing report_id' unless data['report_id'].is_a?(String) && !data['report_id'].empty?

      time = recorded_at(data['recorded_at'])
      validate_fields(type, data)
      data = data.slice(*COMMON_FIELDS, *FIELDS.fetch(type))
      data['prediction'] = data['prediction'].slice('spec_ratio', 'time_ratio') if data['prediction'].is_a?(Hash)
      Report.new(type, data, time)
    rescue JSON::ParserError, EncodingError => e
      raise InvalidReport, "invalid JSON: #{e.message.scrub.lines.first&.strip}"
    rescue SystemCallError, IOError => e
      raise InvalidReport, e.message
    end

    def self.validate_fields(type, data)
      case type
      when 'select'
        raise InvalidReport, 'invalid full_run' unless [true, false].include?(data['full_run'])
        %w(changed_files_source reason_code).each do |key|
          raise InvalidReport, "invalid #{key}" unless data[key].nil? || data[key].is_a?(String)
        end
        prediction = data['prediction']
        raise InvalidReport, 'invalid prediction' unless prediction.nil? || prediction.is_a?(Hash)

        [data, prediction].compact.each do |metrics|
          raise InvalidReport, 'missing spec_ratio' unless metrics.key?('spec_ratio')
          %w(spec_ratio time_ratio).each do |key|
            value = metrics[key]
            raise InvalidReport, "invalid #{key}" unless value.nil? || (value.is_a?(Numeric) && value.finite? && value >= 0)
          end
        end
      when 'audit'
        raise InvalidReport, 'invalid valid flag' unless [true, false].include?(data['valid'])
        raise InvalidReport, 'invalid against' unless [nil, 'selection', 'prediction'].include?(data['against'])
        id = data['prediction_id']
        raise InvalidReport, 'invalid prediction_id' unless id.nil? || (id.is_a?(String) && !id.empty?)
        return unless data['valid']

        %w(missed_specs retry_passed_specs baseline_excluded_specs ignored_specs).each do |key|
          specs = data[key]
          next if specs.nil? && key != 'missed_specs'

          raise InvalidReport, "invalid #{key}" unless specs.is_a?(Array) && specs.all?(String)
        end
        unless (data['retry_passed_specs'].to_a - data['missed_specs']).empty?
          raise InvalidReport, 'retry_passed_specs has files that are not in missed_specs'
        end
      when 'map_merge'
        raise InvalidReport, 'invalid map_id' unless data['map_id'].is_a?(String) && !data['map_id'].empty?
        %w(spec_count source_count edge_count).each do |key|
          raise InvalidReport, "invalid #{key}" unless data[key].is_a?(Integer) && data[key] >= 0
        end
      when 'map_worker'
        seconds = data['suite_seconds']
        raise InvalidReport, 'invalid suite_seconds' unless seconds.is_a?(Numeric) && seconds.finite? && seconds >= 0
      end
    end

    def self.recorded_at(value)
      Time.iso8601(value.to_s)
    rescue ArgumentError
      raise InvalidReport, "invalid recorded_at #{value.inspect}"
    end
    private_class_method :read, :validate_fields, :recorded_at

    attr_reader :skipped

    def initialize(reports, skipped: [], since: nil, before: nil)
      @reports = reports
      @skipped = skipped
      @since = since
      @before = before
    end

    def to_h
      @to_h ||= begin
        times = @reports.map(&:recorded_at)
        {
          'schema_version' => SCHEMA_VERSION,
          'since' => @since&.utc&.iso8601, 'until' => @before&.utc&.iso8601,
          'first_recorded_at' => times.min&.utc&.iso8601, 'last_recorded_at' => times.max&.utc&.iso8601,
          'report_count' => @reports.size, 'skipped_file_count' => @skipped.size, 'skipped_files' => @skipped,
          'select' => select_groups, 'audit' => audit_groups, 'maps' => maps, 'map_generation' => map_generation,
        }
      end
    end

    # Sections are separated by blank lines, because Markdown would otherwise continue the previous list item
    # with the next section's first line.
    def to_text
      data = to_h
      skipped = data['skipped_file_count'].positive? ? ", #{data['skipped_file_count']} skipped" : ''
      period = "#{data['since'] || data['first_recorded_at'] || '-'} – #{data['until'] || data['last_recorded_at'] || '-'}"
      sections = ["rails_tia stats: #{period} (#{plural(data['report_count'], 'report')} read#{skipped})"]
      sections.concat(select_text(data['select']), audit_text(data['audit']), [maps_text(data['maps'])],
                      [map_generation_text(data['map_generation'])])
      sections.join("\n\n")
    end

    private

    def of_type(type)
      @reports.select { |report| report.type == type }
    end

    # The reports of each CI run, oldest first. Parallel nodes can each select, and retried jobs write again,
    # so a run counts once, with its latest report. Reports outside CI have no run ID and stand alone.
    def run_key(report, fields)
      run_id?(report) ? report.data.values_at(*fields) : [:report, report.data['report_id']]
    end

    def by_run(reports, fields)
      groups = reports.group_by do |report|
        key = run_key(report, fields)
        key << yield(report) if block_given?
        key
      end
      groups.values.map { |group| group.sort_by { |report| [report.recorded_at, report.data['report_id']] } }
    end

    # A run belongs to the period of its latest report, so nodes or retries on both sides of a boundary count
    # in one period only.
    def in_period?(time)
      (@since.nil? || time >= @since) && (@before.nil? || time < @before)
    end

    def run_id?(report)
      !report.data['run_id'].to_s.empty?
    end

    def select_runs
      @select_runs ||= by_run(of_type('select'), SELECT_RUN).select { |run| in_period?(run.last.recorded_at) }
    end

    def source(report)
      report.data['changed_files_source'] || 'unknown'
    end

    # --base and --changed-files-from count as merge requests, so mixing their runs with CI's would skew the
    # merge request figures.
    def select_groups
      select_runs.group_by { |run| source(run.last) }.sort_by { |name, _| [SOURCES.index(name) || SOURCES.size, name] }
                 .map { |name, runs| select_group(name, runs.map(&:last), runs.sum(&:size)) }
    end

    # Pipelines outside merge requests always run the full suite, so they stay out of the rates.
    def select_group(name, runs, report_count)
      merge_requests = runs.reject { |report| report.data['reason_code'] == 'not_merge_request' }
      full_runs = merge_requests.select { |report| report.data['full_run'] == true }
      predictions = merge_requests.map { |report| report.data['prediction'] || {} }
      {
        'changed_files_source' => name, 'report_count' => report_count, 'run_count' => runs.size,
        'not_merge_request_count' => runs.size - merge_requests.size, 'merge_request_count' => merge_requests.size,
        'full_run_count' => full_runs.size,
        'full_run_reasons' => tally(full_runs.map { |report| report.data['reason_code'] || 'unknown' }),
        'forced_count' => merge_requests.count { |report| report.data['forced'] == true },
        'prediction_error_count' => merge_requests.count { |report| report.data['prediction_error'] },
        'executed_spec_ratio' => distribution(merge_requests.map { |report| report.data['spec_ratio'] }, mean: true),
        'executed_time_ratio' => distribution(merge_requests.map { |report| report.data['time_ratio'] }, mean: true),
        'predicted_spec_ratio' => distribution(predictions.map { |prediction| prediction['spec_ratio'] }),
        'predicted_time_ratio' => distribution(predictions.map { |prediction| prediction['time_ratio'] }),
      }
    end

    # Auditing a full run against its selection cannot find a miss, so those audits are kept apart from audits
    # against the prediction.
    def audit_groups
      selections = of_type('select').to_h { |report| [report.data['report_id'], run_key(report, SELECT_RUN)] }
      runs = by_run(of_type('audit'), AUDIT_RUN) do |report|
        id = report.data['prediction_id']
        selections.fetch(id, id)
      end
      runs.select! { |run| in_period?(run.last.recorded_at) }
      runs.group_by { |run| against(run.last) }.sort.map do |name, group|
        audits = group.map(&:last)
        valid = audits.select { |report| report.data['valid'] == true }
        missed = valid.map { |report| report.data['missed_specs'] }
        {
          'against' => name, 'report_count' => group.sum(&:size),
          'audit_count' => audits.size, 'valid_count' => valid.size, 'invalid_count' => audits.size - valid.size,
          'missed_audit_count' => missed.count(&:any?), 'missed_specs' => tally(missed.flat_map(&:uniq)),
          'retry_passed_specs' => tally(valid.flat_map { |report| report.data['retry_passed_specs'].to_a.uniq }),
          'baseline_excluded_count' => valid.sum { |report| report.data['baseline_excluded_specs'].to_a.size },
          'ignored_count' => valid.sum { |report| report.data['ignored_specs'].to_a.size },
        }
      end
    end

    def against(report)
      report.data['against'] || 'selection'
    end

    # Merges per node record partial maps and map fetch records the full map again in every job, so only the
    # maps that selections used are reported. Their merge can predate the period.
    def maps
      merges = {}
      of_type('map_merge').each { |report| merges[report.data['map_id']] ||= report.data }
      used = select_runs.map { |run| run.last.data['map_id'] }.grep(String).tally
      series = used.map do |id, uses|
        merge = merges.fetch(id, {})
        {
          'map_id' => id, 'map_commit_sha' => merge['map_commit_sha'], 'generated_at' => merge['generated_at'],
          'spec_count' => merge['spec_count'], 'source_count' => merge['source_count'],
          'edge_count' => merge['edge_count'], 'selection_count' => uses,
        }
      end
      series.sort_by! { |map| [map['generated_at'] ? 0 : 1, map['generated_at'].to_s, map['map_id']] }
      {
        'used_count' => series.size, 'without_merge_report_count' => series.count { |map| map['spec_count'].nil? },
        'series' => series,
      }
    end

    # The slowest worker sets how long a parallel run takes, so each run contributes its maximum.
    def map_generation
      workers = by_run(of_type('map_worker'), WORKER)
      runs = workers.group_by { |reports| run_id?(reports.last) ? reports.last.data.values_at('repository', 'run_id') : [:report, reports.last.data['report_id']] }
                    .values.select { |run| in_period?(run.map { |reports| reports.last.recorded_at }.max) }
      measured = runs.map { |run| map_run(run.map(&:last)) }.sort_by { |time, run| [time, run['run_id'].to_s] }
      maxima = measured.map { |_, run| run['max_suite_seconds'] }
      {
        'report_count' => runs.sum { |run| run.sum(&:size) }, 'run_count' => measured.size,
        'suite_seconds' => distribution(maxima).merge('latest' => maxima.last), 'series' => measured.map(&:last),
      }
    end

    def map_run(workers)
      seconds = workers.map { |report| report.data['suite_seconds'] }

      last = workers.max_by { |report| [report.recorded_at, report.data['report_id']] }
      [last.recorded_at, {
        'repository' => last.data['repository'], 'run_id' => last.data['run_id'], 'commit_sha' => last.data['commit_sha'],
        'recorded_at' => last.data['recorded_at'], 'worker_count' => workers.size, 'max_suite_seconds' => seconds.max.round(1),
      }]
    end

    def distribution(values, mean: false)
      values = values.grep(Numeric).sort
      result = { 'count' => values.size, 'p50' => percentile(values, 50), 'p90' => percentile(values, 90) }
      result['mean'] = values.empty? ? nil : (values.sum.to_f / values.size).round(4) if mean
      result
    end

    # Nearest rank, so a percentile is always one of the observed values. Integer arithmetic avoids a float
    # product such as 0.9 * n rounding up to the next rank.
    def percentile(sorted, percent)
      sorted[((percent * sorted.size) + 99) / 100 - 1] unless sorted.empty?
    end

    def tally(values)
      values.tally.sort_by { |value, count| [-count, value] }.to_h
    end

    def select_text(groups)
      return ['select: no reports'] if groups.empty?

      groups.map do |group|
        lines = ["select (changed files from #{group['changed_files_source']}): " \
                 "#{plural(group['run_count'], 'run')} from #{plural(group['report_count'], 'report')}"]
        if group['not_merge_request_count'].positive?
          lines << "- not merge requests: #{plural(group['not_merge_request_count'], 'run')}, excluded below"
        end
        lines << "- merge requests: #{merge_request_text(group)}"
        lines << "- executed spec_ratio: #{ratio_text(group['executed_spec_ratio'])}"
        lines << "- executed time_ratio: #{ratio_text(group['executed_time_ratio'])}"
        lines << "- predicted spec_ratio: #{ratio_text(group['predicted_spec_ratio'])}"
        lines << "- predicted time_ratio: #{ratio_text(group['predicted_time_ratio'])}"
        lines << "- prediction errors: #{group['prediction_error_count']}"
        lines.join("\n")
      end
    end

    def merge_request_text(group)
      runs = group['merge_request_count']
      full = group['full_run_count']
      text = "#{plural(runs, 'run')}, #{plural(full, 'full run')}"
      text += format(' (%.1f%%)', full * 100.0 / runs) if runs.positive?
      text += ": #{group['full_run_reasons'].map { |reason, count| "#{reason} #{count}" }.join(', ')}" if full.positive?
      "#{text}; forced #{group['forced_count']}"
    end

    def ratio_text(stats)
      return 'no runs' if stats['count'].zero?

      parts = %w(p50 p90).map { |key| "#{key} #{percent(stats[key])}" }
      parts << "mean #{percent(stats['mean'])}" if stats.key?('mean')
      "#{parts.join(', ')} (#{plural(stats['count'], 'run')})"
    end

    def audit_text(groups)
      return ['audit: no reports'] if groups.empty?

      groups.map do |group|
        lines = ["audit against #{group['against']}: #{plural(group['audit_count'], 'audit')} from " \
                 "#{plural(group['report_count'], 'report')}, #{group['valid_count']} valid, #{group['invalid_count']} invalid"]
        missed = group['missed_specs']
        if missed.empty?
          lines << (group['valid_count'].positive? ? '- no missed failures' : '- missed failures unknown without a valid audit')
        else
          lines << "- #{plural(group['missed_audit_count'], 'audit')} missed #{plural(missed.size, 'test file')}"
          missed.each do |spec, count|
            passed = group['retry_passed_specs'][spec]
            lines << "  - #{spec} (#{plural(count, 'audit')}#{", passed on retry in #{passed}" if passed})"
          end
        end
        if (group['baseline_excluded_count'] + group['ignored_count']).positive?
          lines << "- excluded: #{group['baseline_excluded_count']} failed at the baseline, #{group['ignored_count']} ignored"
        end
        lines.join("\n")
      end
    end

    def maps_text(maps)
      lines = ["maps used by selections: #{maps['used_count']}"]
      %w(spec_count source_count edge_count).each do |key|
        values = maps['series'].filter_map { |map| map[key] }
        next if values.empty?

        lines << "- #{key} #{delimit(values.first)} → #{delimit(values.last)} " \
                 "(min #{delimit(values.min)}, max #{delimit(values.max)})"
      end
      if maps['without_merge_report_count'].positive?
        lines << "- #{plural(maps['without_merge_report_count'], 'map')} without a merge report"
      end
      lines.join("\n")
    end

    def map_generation_text(generation)
      return 'map generation: no reports' if generation['report_count'].zero?

      lines = ["map generation: #{plural(generation['run_count'], 'run')} from #{plural(generation['report_count'], 'report')}"]
      seconds = generation['suite_seconds']
      unless seconds['count'].zero?
        lines << "- slowest worker suite_seconds: p50 #{seconds['p50'].round}s, p90 #{seconds['p90'].round}s, " \
                 "latest #{seconds['latest'].round}s"
      end
      lines.join("\n")
    end

    def percent(value)
      format('%.1f%%', value * 100)
    end

    def plural(count, noun)
      "#{delimit(count)} #{noun}#{'s' unless count == 1}"
    end

    def delimit(number)
      number.to_s.reverse.scan(/\d{1,3}/).join(',').reverse
    end
  end
end
