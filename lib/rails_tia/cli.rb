require 'json'
require 'optparse'
require 'rails_tia'
require 'rails_tia/audit'
require 'rails_tia/ci'
require 'rails_tia/ci/commit_diff'
require 'rails_tia/junit_report'
require 'rails_tia/metrics'
require 'rails_tia/run_report'
require 'rails_tia/stats'

module RailsTia
  class Cli
    USAGE = <<~TEXT.freeze
      Usage: rails-tia <command> [options]

        init                  Create a Rails configuration (--runner rspec|minitest)
        install-skill         Install the bundled skill (--agent codex|claude-code)
        select                Print selected specs (or full_run_token for a full run)
        map merge             Merge map fragments into a single map
        map fetch             Fetch and merge map fragments from CI
        audit                 Compare full-suite results with predictions to detect missed failures
        stats                 Summarize run reports (--reports DIR)
        doctor                Check configuration and environment
        version               Print the version

      Common options:
        --config PATH         Configuration file (default: .rails_tia.yml)
        --root PATH           Project root (default: current directory)

      Set RAILS_TIA_REPORT_DIR to write JSON reports for CI storage.
      Set RAILS_TIA_FORCE_FULL_RUN=1 to make select run the full suite.
    TEXT

    def self.start(argv)
      new(argv).run
    end

    def initialize(argv)
      @argv = argv.dup
      @options = {}
    end

    def run
      command = @argv.shift
      case command
      when 'init' then init
      when 'install-skill' then install_skill
      when 'select' then select
      when 'map' then map_command
      when 'audit' then audit
      when 'stats' then stats
      when 'doctor' then doctor
      when 'version', '--version', '-v' then puts(VERSION) || 0
      when nil, 'help', '--help', '-h' then puts(USAGE) || 0
      else
        warn "Unknown command: #{command}\n\n#{USAGE}"
        1
      end
    rescue Ci::Gitlab::AuthenticationError, Ci::GithubActions::Error, Http::Error, Ci::Git::CommandError,
           Ci::UnknownAdapterError, Ci::Base::UnsupportedError, Map::FormatError, RunReport::Error,
           StaticMapping::InvalidGlob, Fallback::InvalidForceValue, RailsTia::Error, Errno::ENOENT => e
      warn "[rails_tia] #{e.message}"
      1
    end

    private

    def init
      runner = nil
      parse!('init') do |parser|
        parser.on('--runner RUNNER', %w[rspec minitest], 'Test runner (rspec or minitest)') { |value| runner = value }
      end
      path = config_path
      require 'rails_tia/preset'
      preset = Preset.new(root: root, runner: runner || default_runner, config_path: path)
      contents = preset.render
      File.open(path, 'wx') { |file| file.write(contents) }
      puts "Created #{path}"
      preset.notices.each { |notice| warn "[rails_tia] #{notice}" }
      0
    rescue Errno::EEXIST
      warn "[rails_tia] #{path} already exists"
      1
    rescue SystemCallError, OptionParser::ParseError => e
      warn "[rails_tia] #{e.message}"
      1
    end

    def install_skill
      require 'rails_tia/skill_installer'

      agent = nil
      force = false
      parse!('install-skill') do |parser|
        parser.on('--agent AGENT', SkillInstaller::DIRECTORIES.keys, 'Target agent (codex or claude-code)') { |v| agent = v }
        parser.on('--force', 'Replace an existing skill with different contents') { force = true }
      end
      raise OptionParser::InvalidArgument, @argv.join(' ') unless @argv.empty?

      puts SkillInstaller.new(root).install(agent: agent, force: force)
      0
    rescue SystemCallError, OptionParser::ParseError => e
      warn "[rails_tia] #{e.message}"
      1
    end

    def default_runner
      return 'rspec' if File.directory?(File.join(root, 'spec'))

      File.directory?(File.join(root, 'test')) ? 'minitest' : 'rspec'
    end

    def select
      parse!('select') do |parser|
        parser.on('--junit-dir DIR', 'JUnit XML directory for timing-based savings estimates') { |v| @options[:junit_dir] = v }
        parser.on('--metrics PATH', 'Metrics output path') { |v| @options[:metrics] = v }
        parser.on('--changed-files-from PATH', 'Read changed files from a file instead of CI (- for stdin)') do |v|
          @options[:changed_files_from] = v
        end
        parser.on('--base REV', 'Use the files changed between REV and HEAD instead of CI') { |v| @options[:base] = v }
      end

      # Validate the override before fetching the diff so a bad value fails without API calls.
      forced = Fallback.forced_by_env?
      context, source, adapter = select_context
      context.force_full_run = forced
      report = RunReport.for('select', config)
      map_id = nil
      map = load_map { |json| map_id = Digest::SHA256.hexdigest(json) }
      compare_with_map(context, adapter, map) if adapter
      result = Predictor.new(config: config, map: map).call(context, trace: !!report)

      metrics = Metrics.new(config: config, result: result, junit_report: junit_report(@options[:junit_dir]),
                            map: map, map_id: map_id)
      data = metrics.to_h
      prediction = metrics.prediction
      metrics.write(@options[:metrics] || config.metrics_path, data: data)
      report&.write do
        data.merge(
          'changed_files' => result.sources, 'changed_files_since_map' => result.sources_since_map,
          'added_files_since_map' => context.added_files_since_map,
          'selected_specs' => result.specs,
          'forced' => result.forced?, 'matches' => result.matches, 'unmatched_files' => result.unmatched_files,
          'unmapped_specs' => metrics.unmapped_specs, 'added_failed_specs' => result.added_failed_specs,
          'prediction' => prediction, 'prediction_error' => result.prediction_error,
          'changed_files_source' => source, 'base_sha' => context.base_sha,
        )
      end
      puts(result.full_run? ? config.full_run_token : result.specs)
      warn metrics.summary(data, prediction: result.full_run? ? prediction : nil)
      0
    end

    def map_command
      case @argv.shift
      when 'merge' then map_merge
      when 'fetch' then map_fetch
      else
        warn "Usage: rails-tia map [merge|fetch]"
        1
      end
    end

    def map_merge
      parse!('map merge') do |parser|
        parser.on('--fragments DIR', 'Map fragment directory') { |v| @options[:fragments] = v }
        parser.on('-o', '--output PATH', 'Merged map output path') { |v| @options[:output] = v }
        parser.on('--expect-nodes LIST', 'Comma-separated CI nodes that must each send fragments') do |v|
          (@options[:expect_nodes] ||= []).concat(v.split(',', -1))
        end
        parser.on('--expect-processes N', 'Fragments required from each node, one per process 1 to N') do |v|
          @options[:expect_processes] = v
        end
      end
      expected = expected_workers

      dir = @options[:fragments] || config.map_fragment_dir
      fragments = Dir.glob(File.join(dir, '*.json*')).sort
      if fragments.empty?
        warn "[rails_tia] No map fragments found: #{dir}"
        return 1
      end

      validation = expected ? { expected_workers: expected } : {}
      commit = ENV['CI_COMMIT_SHA']
      if commit && %w[auto gitlab].include?(config.ci_adapter)
        validation.merge!(expected_commit: commit, max_age_days: config.map_max_age_days)
      end
      merge_fragments(fragments, **validation)
    end

    def expected_workers
      nodes = @options[:expect_nodes]
      processes = @options[:expect_processes]
      return if nodes.nil? && processes.nil?

      if nodes && (nodes.any?(&:empty?) || nodes.uniq.size != nodes.size)
        raise RailsTia::Error, '--expect-nodes must list distinct, non-empty CI nodes'
      end
      count = processes.nil? ? 1 : Integer(processes, 10, exception: false)
      raise RailsTia::Error, '--expect-processes must be a positive integer' unless count&.positive?

      require 'rails_tia/expected_workers'
      ExpectedWorkers.new(nodes: nodes || [nil], processes: count, commit_sha: RailsTia.commit_sha, run_id: RailsTia.run_id)
    end

    def map_fetch
      parse!('map fetch') do |parser|
        parser.on('--dest DIR', 'Fragment download directory') { |v| @options[:dest] = v }
        parser.on('--[no-]merge', 'Merge after downloading (default: enabled)') { |v| @options[:merge] = v }
      end

      adapter = Ci.build(config)
      dest = @options[:dest] || adapter.map_download_dir
      fragments = adapter.fetch_map_fragments(dest)
      if fragments.empty?
        # Ensure even a reused workspace falls back to a full run when no map is available.
        File.delete(config.map_path) if File.exist?(config.map_path)
        warn '[rails_tia] No map fragments available (selection will fall back to a full run)'
        return 0
      end

      warn "[rails_tia] Fetched #{fragments.size} fragments -> #{dest}"
      return 0 if @options[:merge] == false

      merge_fragments(fragments)
    end

    def merge_fragments(fragments, **validation)
      path = @options[:output] || config.map_path
      report = RunReport.for('map_merge', config)
      if report
        map = report.merge_map(fragments, path, **validation)
      else
        map = Map.merge_files(fragments, **validation)
        map.dump(path)
      end
      warn format('[rails_tia] Merged %d fragments -> %s (%s)', fragments.size, path, map_contents(map))
      0
    end

    def map_contents(map)
      contents = "#{map.specs.size} specs / #{map.sources.size} sources"
      contents += " / #{map.failed_specs.size} specs failed" if map.failed_specs.any?
      map.complete? ? contents : "#{contents} / incomplete"
    end

    def audit
      parse!('audit') do |parser|
        parser.on('--junit DIR', 'JUnit XML directory from a full-suite run') { |v| @options[:junit] = v }
        parser.on('--predicted PATH', 'Predicted spec list (one path per line)') { |v| @options[:predicted] = v }
        parser.on('--selection-report PATH', 'Use the JSON report from select as the prediction') { |v| @options[:selection_report] = v }
        parser.on('--against TARGET', %w[selection prediction],
                  'Compare with the selection report\'s selected specs (selection, default) or prediction') do |v|
          @options[:against] = v
        end
        parser.on('--expect-junit FILE', 'Expected XML path relative to --junit (repeat per shard)') do |v|
          (@options[:expected_junit] ||= []) << v
        end
        parser.on('--baseline-junit DIR', 'JUnit XML from the base commit; failures that also failed there are not missed') do |v|
          @options[:baseline_junit] = v
        end
        parser.on('--ignore FILE', 'Spec paths or globs, one per line, to exclude from missed failures (repeatable)') do |v|
          (@options[:ignore] ||= []) << v
        end
        parser.on('--retry-junit DIR', 'JUnit XML from a retry of the failures; missed failures that passed there are marked') do |v|
          @options[:retry_junit] = v
        end
        parser.on('--fail-on TARGET', %w[missed unresolved],
                  'Exit with status 1 for any miss (missed, default) or only for misses that did not pass on retry (unresolved)') do |v|
          @options[:fail_on] = v
        end
      end

      unless @options[:junit] && [@options[:predicted], @options[:selection_report]].compact.one?
        warn '[rails_tia] Required options: --junit and exactly one of --predicted or --selection-report'
        return 1
      end
      against = @options.fetch(:against, 'selection')
      if against == 'prediction' && @options[:selection_report].nil?
        warn '[rails_tia] --against prediction requires --selection-report'
        return 1
      end
      fail_on = @options.fetch(:fail_on, 'missed')
      if fail_on == 'unresolved' && @options[:retry_junit].nil?
        warn '[rails_tia] --fail-on unresolved requires --retry-junit'
        return 1
      end

      patterns = ignore_patterns(@options[:ignore])
      if @options[:selection_report]
        selection = RunReport.load_selection(@options[:selection_report])
        if selection['commit_sha'] && RailsTia.commit_sha && selection['commit_sha'] != RailsTia.commit_sha
          raise RunReport::Error, 'Selection report is from a different commit'
        end
        input_errors = []
        if against == 'prediction'
          prediction = selection['prediction']
          full_run = false
          if prediction
            predicted = prediction.fetch('specs')
          else
            predicted = []
            cause = selection['prediction_error'] ? ", error: #{selection['prediction_error']}" : ''
            input_errors << "Selection report has no prediction (reason_code: #{selection['reason_code'] || 'unknown'}#{cause})"
          end
        else
          predicted = selection.fetch('selected_specs')
          full_run = selection.fetch('full_run')
        end
      else
        predicted = File.readlines(@options[:predicted], chomp: true).reject(&:empty?)
        full_run = predicted == [config.full_run_token]
      end

      expected = @options.fetch(:expected_junit, [])
      junit = JunitReport.load_dir(@options[:junit], expected_files: expected)
      baseline = @options[:baseline_junit] && JunitReport.load_dir(@options[:baseline_junit])
      retried = @options[:retry_junit] && JunitReport.load_dir(@options[:retry_junit])
      result = Audit.new(junit_report: junit, predicted_specs: predicted, full_run: full_run,
                         input_errors: input_errors || [], baseline_report: baseline, ignore_patterns: patterns,
                         retry_report: retried, fail_on: fail_on).call
      report = RunReport.for('audit', config)
      report&.write do
        valid = result.validation_errors.empty?
        {
          prediction_id: selection&.fetch('report_id'), map_id: selection&.fetch('map_id', nil),
          against: against, full_run: full_run, valid: valid, failed_specs: result.failed_specs.sort,
          missed_specs: valid ? result.missed_specs.sort : nil, validation_errors: result.validation_errors,
          junit_file_count: junit.parsed_file_count, expected_junit_files: expected,
          missing_junit_files: junit.missing_files, junit_complete: junit.complete?,
          baseline_excluded_specs: valid ? result.baseline_excluded_specs&.sort : nil,
          ignored_specs: valid ? result.ignored_specs&.sort : nil,
          ignore_patterns: patterns, baseline_junit_file_count: baseline&.parsed_file_count,
          retry_passed_specs: valid ? result.retry_passed_specs&.sort : nil,
          retry_junit_file_count: retried&.parsed_file_count, fail_on: fail_on,
        }
      end
      if retried && result.missed_specs.any?
        reasons = retried.errors_outside_testcases
        reasons = ["No retry JUnit XML files found in #{@options[:retry_junit]}"] if retried.no_files?
        reasons.each { |reason| warn "[rails_tia] #{reason}, so no failure counts as passed on retry" }
      end
      warn result.summary
      result.ok? ? 0 : 1
    end

    def stats
      parse!('stats') do |parser|
        parser.on('--reports DIR', 'Run report directory, searched recursively (repeatable)') do |v|
          (@options[:reports] ||= []) << v
        end
        parser.on('--since TIME', 'Only reports recorded at or after TIME (a date, or a time with an offset)') do |v|
          @options[:since] = v
        end
        parser.on('--until TIME', 'Only reports recorded before TIME') { |v| @options[:until] = v }
        parser.on('--format FORMAT', %w[text json], 'Output format: text (default) or json') { |v| @options[:format] = v }
      end
      unless @options[:reports]
        warn '[rails_tia] Required option: --reports'
        return 1
      end
      # A shell glob after --reports would otherwise read only its first directory.
      unless @argv.empty?
        warn "[rails_tia] Unexpected arguments: #{@argv.join(' ')} (repeat --reports for each directory)"
        return 1
      end

      since = Stats.parse_time(@options[:since], '--since')
      before = Stats.parse_time(@options[:until], '--until')
      stats = Stats.load(@options[:reports], since: since, before: before)
      stats.skipped.each { |file| warn "[rails_tia] Skipped #{file['path']}: #{file['error']}" }
      puts(@options[:format] == 'json' ? JSON.pretty_generate(stats.to_h) : stats.to_text)
      0
    end

    def doctor
      parse!('doctor')
      checks = [
        ['Configuration', config_status],
        ['Spec discovery', spec_status],
        ['Coverage map', map_status],
        ['CI adapter', adapter_status],
        ['Static mappings', static_mapping_status],
      ]
      ok = checks.all? { |_, (result, _)| result }
      checks.each { |name, (result, detail)| puts format('%s %-16s %s', result ? 'ok  ' : 'NG  ', name, detail) }
      ok ? 0 : 1
    end

    def config_status
      path = config_path
      File.exist?(path) ? [true, path] : [false, "#{path} not found (using defaults)"]
    end

    def spec_status
      count = config.all_specs.size
      [count.positive?, "#{config.spec_glob} -> #{count} specs"]
    end

    def map_status
      return [false, "#{config.map_path} does not exist"] unless File.exist?(config.map_path)

      map = Map.load(config.map_path)
      stale = map.stale?(max_age_days: config.map_max_age_days)
      detail = "#{map_contents(map)} / generated #{map.generated_at&.utc&.iso8601 || 'unknown'}"
      detail += ' (stale)' if stale
      unmapped = map.empty? ? [] : map.unmapped_specs(config.all_specs)
      detail += " / #{unmapped.size} discovered specs not in the map: #{Fallback.sample(unmapped)}" if unmapped.any?
      [map.complete? && !stale, detail]
    rescue Map::FormatError => e
      [false, e.message]
    end

    def adapter_status
      adapter = Ci.build(config)
      [true, "#{adapter.class.name} (MR: #{adapter.merge_request?})"]
    rescue Ci::UnknownAdapterError => e
      [false, e.message]
    end

    def static_mapping_status
      StaticMapping.new(config.static_mapping_rules, root: root)
      [true, "#{config.static_mapping_rules.size} rules"]
    rescue RegexpError, KeyError, StaticMapping::InvalidGlob => e
      [false, e.message]
    end

    def parse!(command)
      OptionParser.new do |parser|
        parser.banner = "Usage: rails-tia #{command} [options]"
        parser.on('--config PATH') { |v| @options[:config] = v }
        parser.on('--root PATH') { |v| @options[:root] = v }
        yield parser if block_given?
      end.parse!(@argv)
    end

    def root
      @options[:root] || Dir.pwd
    end

    def config
      @config ||= Configuration.load(config_path, root: root)
    end

    def config_path
      @options[:config] || File.join(File.expand_path(root), Configuration::DEFAULT_PATH)
    end

    # Allow changed files to be supplied externally. This supports post-hoc audits of full runs and
    # offline evaluation of savings and missed failures using historical merge commits.
    def select_context
      base = @options[:base]
      path = @options[:changed_files_from]
      raise RailsTia::Error, '--base and --changed-files-from cannot be used together' if base && path

      if base
        diff = Ci::CommitDiff.new(config.root)
        sha = diff.resolve(base)
        # The prediction checks the working tree for specs, so the diff always ends at the checkout.
        [Context.new(changed_files: diff.changed_files(sha, 'HEAD'), base_sha: sha, merge_request: true), 'base']
      elsif path
        lines = path == '-' ? $stdin.read : File.read(path)
        [Context.new(changed_files: lines.split("\n").map(&:strip).reject(&:empty?), merge_request: true), 'file']
      else
        adapter = Ci.build(config)
        [adapter.context, 'ci', adapter]
      end
    end

    def compare_with_map(context, adapter, map)
      reason_code, = Fallback.new(config: config, map: map).decision(context)
      return if map.commit_sha.nil? || Predictor::UNPREDICTABLE_REASONS.include?(reason_code)

      changed = adapter.changed_files_since_map(map.commit_sha)
      added = adapter.added_files_since_map(map.commit_sha)
      context.changed_files_since_map = changed
      context.added_files_since_map = added
    rescue StandardError => e
      # Every spec runs regardless once a rule matches, so only the prediction depends on the comparison.
      raise unless reason_code

      context.map_comparison_error = "#{e.class}: #{e.message}"
    end

    def ignore_patterns(paths)
      return nil if paths.nil?

      paths.flat_map { |path| File.readlines(path, chomp: true) }.map(&:strip)
           .reject { |line| line.empty? || line.start_with?('#') }.uniq
    rescue SystemCallError => e
      raise RailsTia::Error, "Cannot read ignore file: #{e.message}"
    end

    def load_map(&on_json)
      path = config.map_path
      return Map.new unless File.exist?(path)

      Map.load(path, &on_json)
    end

    def junit_report(dir)
      return nil if dir.nil? || !Dir.exist?(dir)

      JunitReport.load_dir(dir)
    end
  end
end
