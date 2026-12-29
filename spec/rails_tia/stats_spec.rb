require 'json'
require 'securerandom'
require 'zlib'
require 'rails_tia/stats'

RSpec.describe RailsTia::Stats do
  around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  end

  # Writes a report as RunReport would. Every report belongs to CI run 1 unless the example says otherwise.
  def report(type, fields = {}, dir: @dir, name: nil)
    data = {
      'schema_version' => 1, 'type' => type, 'report_id' => SecureRandom.uuid, 'recorded_at' => '2026-12-10T00:00:00Z',
      'repository' => 'group/app', 'run_id' => '1', 'commit_sha' => 'abc',
    }.merge(fields)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, name || "#{type}-#{data['report_id']}.json"), JSON.generate(data))
    data
  end

  def selection(run_id, spec_ratio, fields = {})
    prediction = spec_ratio < 1 ? { 'specs' => [], 'spec_count' => 0, 'spec_ratio' => spec_ratio } : nil
    report('select', {
      'run_id' => run_id, 'full_run' => spec_ratio >= 1, 'reason_code' => nil, 'forced' => false,
      'spec_ratio' => spec_ratio, 'prediction' => prediction, 'prediction_error' => nil,
      'changed_files_source' => 'ci', 'map_id' => 'map',
    }.merge(fields))
  end

  def summary(dirs = [@dir], **options)
    described_class.load(dirs, **options).to_h
  end

  describe 'selections' do
    it 'reports the share of the suite that ran and the share the map predicted in merge requests' do
      [0.02, 0.03, 0.04, 0.05, 0.06, 0.08, 0.10].each_with_index do |ratio, index|
        selection("selected-#{index}", ratio, 'time_ratio' => ratio / 2)
      end
      selection('path', 1.0, 'reason_code' => 'path', 'prediction' => { 'spec_ratio' => 0.05 })
      selection('label', 1.0, 'reason_code' => 'label', 'prediction' => { 'spec_ratio' => 0.12 })
      selection('missing', 1.0, 'reason_code' => 'missing_map', 'map_id' => nil)
      selection('push-1', 1.0, 'reason_code' => 'not_merge_request', 'time_ratio' => 1.0)
      selection('push-2', 1.0, 'reason_code' => 'not_merge_request')

      expect(summary.fetch('select')).to eq([{
        'changed_files_source' => 'ci', 'report_count' => 12, 'run_count' => 12,
        'not_merge_request_count' => 2, 'merge_request_count' => 10, 'full_run_count' => 3,
        'full_run_reasons' => { 'label' => 1, 'missing_map' => 1, 'path' => 1 },
        'forced_count' => 0, 'prediction_error_count' => 0,
        'executed_spec_ratio' => { 'count' => 10, 'p50' => 0.06, 'p90' => 1.0, 'mean' => 0.338 },
        'executed_time_ratio' => { 'count' => 7, 'p50' => 0.025, 'p90' => 0.05, 'mean' => 0.0271 },
        'predicted_spec_ratio' => { 'count' => 9, 'p50' => 0.05, 'p90' => 0.12 },
        'predicted_time_ratio' => { 'count' => 0, 'p50' => nil, 'p90' => nil },
      }])
    end

    it 'takes percentiles by nearest rank' do
      selection('a', 0.1)
      selection('b', 0.9)

      expect(summary.fetch('select').first.fetch('executed_spec_ratio')).to eq(
        'count' => 2, 'p50' => 0.1, 'p90' => 0.9, 'mean' => 0.5,
      )
    end

    it 'counts forced runs and prediction errors among merge requests only' do
      selection('forced', 1.0, 'reason_code' => 'forced', 'forced' => true)
      selection('forced-path', 1.0, 'reason_code' => 'path', 'forced' => true, 'prediction_error' => 'RuntimeError: x')
      selection('push', 1.0, 'reason_code' => 'not_merge_request', 'forced' => true, 'prediction_error' => 'x')

      expect(summary.fetch('select').first).to include(
        'merge_request_count' => 2, 'forced_count' => 2, 'prediction_error_count' => 1,
        'full_run_reasons' => { 'forced' => 1, 'path' => 1 },
      )
    end

    it 'keeps selections from --base, --changed-files-from, and older reports apart from CI' do
      selection('1', 0.1, 'changed_files_source' => 'base')
      selection('1', 0.2)
      selection('2', 0.3, 'changed_files_source' => 'file')
      selection('3', 0.4, 'changed_files_source' => nil)
      selection('4', 0.5)

      groups = summary.fetch('select')
      expect(groups.map { |group| group.fetch('changed_files_source') }).to eq(%w(ci file base unknown))
      expect(groups.map { |group| group.fetch('run_count') }).to eq([2, 1, 1, 1])
    end

    it 'counts a CI run once however many nodes and retries wrote its selection' do
      18.times do |node|
        selection('7', 1.0, 'reason_code' => 'missing_map', 'map_id' => nil, 'node' => (node + 1).to_s)
      end
      selection('7', 0.1, 'node' => '3', 'recorded_at' => '2026-12-10T00:05:00Z')
      selection('8', 0.2)
      selection('8', 0.2, 'repository' => 'group/other')
      2.times { selection(nil, 0.3) }

      group = summary.fetch('select').first
      expect(group).to include('report_count' => 23, 'run_count' => 5, 'full_run_count' => 0)
      expect(group.fetch('executed_spec_ratio')).to include('count' => 5, 'p90' => 0.3)
    end

    it 'counts each commit a job evaluates with --base or --changed-files-from' do
      %w(aaa bbb).each { |base| 2.times { selection('9', 0.1, 'changed_files_source' => 'base', 'base_sha' => base) } }
      [%w(a.rb), %w(b.rb)].each { |files| selection('9', 0.1, 'changed_files_source' => 'file', 'changed_files' => files) }

      expect(summary.fetch('select').map { |group| group.values_at('changed_files_source', 'run_count', 'report_count') })
        .to eq([['file', 2, 2], ['base', 2, 4]])
    end

    it 'counts a run in the period of its latest report' do
      selection('10', 1.0, 'reason_code' => 'missing_map', 'recorded_at' => '2026-12-04T23:59:00Z')
      selection('10', 0.1, 'recorded_at' => '2026-12-05T00:01:00Z')

      expect(summary(before: Time.utc(2026, 12, 5)).fetch('select')).to eq([])
      expect(summary(since: Time.utc(2026, 12, 5)).fetch('select').first)
        .to include('run_count' => 1, 'report_count' => 2, 'full_run_count' => 0)
    end
  end

  describe 'audits' do
    def audit(run_id, against, fields = {})
      report('audit', { 'run_id' => run_id, 'against' => against, 'valid' => true, 'full_run' => false,
                        'missed_specs' => [], 'baseline_excluded_specs' => nil, 'ignored_specs' => nil }.merge(fields))
    end

    it 'keeps misses from different changes while replacing retries even when the selection ID changes' do
      attempts = [['aaa', %w(spec/a_spec.rb)], ['bbb', %w(spec/b_spec.rb)], ['bbb', []]]
      attempts.each_with_index do |(base, misses), index|
        selected = selection('1', 0.1, 'changed_files_source' => 'base', 'base_sha' => base,
                                      'recorded_at' => '2026-12-09T23:59:00Z')
        audit('1', 'prediction', 'prediction_id' => selected.fetch('report_id'),
                                 'recorded_at' => "2026-12-10T00:00:0#{index}Z",
                                 'missed_specs' => misses)
      end

      expect(summary(since: Time.utc(2026, 12, 10)).fetch('audit')).to match([a_hash_including(
        'report_count' => 3, 'audit_count' => 2, 'missed_audit_count' => 1, 'missed_specs' => { 'spec/a_spec.rb' => 1 },
      )])
    end

    it 'uses the prediction ID when the selection reports are unavailable' do
      %w(a b b).each { |id| audit('1', 'prediction', 'prediction_id' => id) }

      expect(summary.fetch('audit').first).to include('report_count' => 3, 'audit_count' => 2)
    end

    it 'separates audits by comparison target and counts misses only in valid audits' do
      audit('1', 'prediction', 'valid' => false, 'missed_specs' => nil, 'recorded_at' => '2026-12-10T00:00:00Z')
      audit('1', 'prediction', 'missed_specs' => %w(spec/a_spec.rb spec/b_spec.rb), 'recorded_at' => '2026-12-10T00:01:00Z')
      audit('2', 'prediction', 'missed_specs' => %w(spec/a_spec.rb))
      audit('3', 'prediction', 'valid' => false, 'missed_specs' => nil)
      audit('4', 'prediction', 'baseline_excluded_specs' => %w(spec/c_spec.rb), 'ignored_specs' => %w(spec/d_spec.rb spec/e_spec.rb))
      audit('4', 'selection', 'full_run' => true)

      expect(summary.fetch('audit')).to eq([
        {
          'against' => 'prediction', 'report_count' => 5, 'audit_count' => 4, 'valid_count' => 3, 'invalid_count' => 1,
          'missed_audit_count' => 2, 'missed_specs' => { 'spec/a_spec.rb' => 2, 'spec/b_spec.rb' => 1 },
          'retry_passed_specs' => {},
          'baseline_excluded_count' => 1, 'ignored_count' => 2,
        },
        {
          'against' => 'selection', 'report_count' => 1, 'audit_count' => 1, 'valid_count' => 1, 'invalid_count' => 0,
          'missed_audit_count' => 0, 'missed_specs' => {}, 'retry_passed_specs' => {}, 'baseline_excluded_count' => 0, 'ignored_count' => 0,
        },
      ])
    end

    it 'skips a report whose retry passes are not missed failures' do
      audit('1', 'prediction', 'missed_specs' => [], 'retry_passed_specs' => %w(spec/a_spec.rb))

      expect(summary).to include('audit' => [], 'skipped_files' => [a_hash_including('error' => /retry_passed_specs/)])
    end

    it 'does not report that no failure was missed if no audit is valid' do
      audit('1', 'prediction', 'valid' => false, 'missed_specs' => nil)
      expect(described_class.load([@dir]).to_text).to include('0 valid, 1 invalid', 'missed failures unknown without a valid audit')

      audit('2', 'prediction', 'missed_specs' => [])
      expect(described_class.load([@dir]).to_text).to include("1 valid, 1 invalid\n- no missed failures\n")
    end

    it 'counts in how many audits a missed file passed on retry' do
      audit('1', 'prediction', 'missed_specs' => %w(spec/a_spec.rb spec/b_spec.rb), 'retry_passed_specs' => %w(spec/a_spec.rb))
      audit('2', 'prediction', 'missed_specs' => %w(spec/a_spec.rb), 'retry_passed_specs' => [])
      audit('3', 'prediction', 'missed_specs' => %w(spec/a_spec.rb))

      expect(summary.fetch('audit').first).to include(
        'missed_specs' => { 'spec/a_spec.rb' => 3, 'spec/b_spec.rb' => 1 }, 'retry_passed_specs' => { 'spec/a_spec.rb' => 1 },
      )
      expect(described_class.load([@dir]).to_text).to include(<<~TEXT.chomp)
        - 3 audits missed 2 test files
          - spec/a_spec.rb (3 audits, passed on retry in 1)
          - spec/b_spec.rb (1 audit)
      TEXT
    end
  end

  describe 'maps' do
    def merge(map_id, at, counts = {})
      report('map_merge', { 'run_id' => SecureRandom.uuid, 'map_id' => map_id, 'recorded_at' => at,
                            'generated_at' => at, 'map_commit_sha' => "#{map_id}-sha" }.merge(counts))
    end

    it 'follows the maps that selections used, including maps merged before the period' do
      merge('node-1', '2026-12-01T00:00:00Z', 'spec_count' => 10, 'source_count' => 5, 'edge_count' => 40)
      merge('full-1', '2026-12-01T00:00:00Z', 'spec_count' => 100, 'source_count' => 50, 'edge_count' => 500)
      merge('full-1', '2026-12-09T00:00:00Z', 'generated_at' => '2026-12-01T00:00:00Z',
                                              'spec_count' => 100, 'source_count' => 50, 'edge_count' => 500)
      merge('full-2', '2026-12-08T00:00:00Z', 'spec_count' => 110, 'source_count' => 48, 'edge_count' => 450)
      selection('1', 0.1, 'map_id' => 'full-1')
      selection('2', 0.1, 'map_id' => 'full-1')
      selection('3', 0.1, 'map_id' => 'full-2')
      selection('4', 0.1, 'map_id' => 'unrecorded')
      selection('5', 1.0, 'reason_code' => 'missing_map', 'map_id' => nil)
      selection('6', 0.1, 'map_id' => 'node-1', 'recorded_at' => '2026-12-02T00:00:00Z')

      maps = summary(since: Time.utc(2026, 12, 5)).fetch('maps')
      expect(maps).to include('used_count' => 3, 'without_merge_report_count' => 1)
      expect(maps.fetch('series')).to eq([
        { 'map_id' => 'full-1', 'map_commit_sha' => 'full-1-sha', 'generated_at' => '2026-12-01T00:00:00Z',
          'spec_count' => 100, 'source_count' => 50, 'edge_count' => 500, 'selection_count' => 2 },
        { 'map_id' => 'full-2', 'map_commit_sha' => 'full-2-sha', 'generated_at' => '2026-12-08T00:00:00Z',
          'spec_count' => 110, 'source_count' => 48, 'edge_count' => 450, 'selection_count' => 1 },
        { 'map_id' => 'unrecorded', 'map_commit_sha' => nil, 'generated_at' => nil,
          'spec_count' => nil, 'source_count' => nil, 'edge_count' => nil, 'selection_count' => 1 },
      ])
    end
  end

  describe 'map generation' do
    def worker(run_id, node, worker, seconds, at)
      report('map_worker', { 'run_id' => run_id, 'job' => 'rspec-map', 'node' => node, 'worker' => worker,
                             'suite_seconds' => seconds, 'recorded_at' => at })
    end

    it 'takes the slowest worker of each run after replacing retried workers' do
      worker('1', '1', '1', 100.0, '2026-12-08T00:00:00Z')
      worker('1', '1', '2', 150.04, '2026-12-08T00:00:00Z')
      worker('1', '2', '1', 120.0, '2026-12-08T00:00:00Z')
      worker('2', '1', '1', 200.0, '2026-12-09T00:00:00Z')
      worker('2', '1', '1', 90.0, '2026-12-09T01:00:00Z')
      worker('2', '2', '1', 130.0, '2026-12-09T00:00:00Z')
      worker('3', '1', '1', 110.0, '2026-12-10T00:00:00Z')
      report('map_worker', { 'run_id' => '3', 'job' => 'minitest-map', 'node' => '1', 'worker' => '1',
                             'suite_seconds' => 100.0, 'recorded_at' => '2026-12-10T00:00:00Z' })
      worker(nil, nil, nil, 50.0, '2026-12-11T00:00:00Z')

      generation = summary.fetch('map_generation')
      expect(generation).to include(
        'report_count' => 9, 'run_count' => 4,
        'suite_seconds' => { 'count' => 4, 'p50' => 110.0, 'p90' => 150.0, 'latest' => 50.0 },
      )
      expect(generation.fetch('series').map { |run| run.values_at('run_id', 'worker_count', 'max_suite_seconds') })
        .to eq([['1', 3, 150.0], ['2', 2, 130.0], ['3', 2, 110.0], [nil, 1, 50.0]])
      expect(summary(since: Time.utc(2026, 12, 9, 0, 30)).fetch('map_generation'))
        .to include('report_count' => 6, 'run_count' => 3)
    end
  end

  describe 'reading reports' do
    it 'includes reports from the start of the period and excludes those from its end' do
      %w(2026-12-04T23:59:59Z 2026-12-05T00:00:00Z 2026-12-11T23:59:59Z 2026-12-12T00:00:00Z).each do |at|
        selection(at, 0.1, 'recorded_at' => at)
      end

      data = summary(since: Time.utc(2026, 12, 5), before: Time.utc(2026, 12, 12))
      expect(data).to include('report_count' => 4, 'since' => '2026-12-05T00:00:00Z', 'until' => '2026-12-12T00:00:00Z',
                              'first_recorded_at' => '2026-12-04T23:59:59Z', 'last_recorded_at' => '2026-12-12T00:00:00Z')
      expect(data.fetch('select').first).to include('run_count' => 2)
    end

    it 'searches subdirectories and skips files that are not valid run reports' do
      report('select', { 'full_run' => false, 'spec_ratio' => 0.1 }, dir: File.join(@dir, 'job-1/tmp/rails_tia/reports'))
      File.write(File.join(@dir, 'select-broken.json'), '{')
      File.write(File.join(@dir, 'select-array.json'), '[]')
      report('select', { 'schema_version' => 2 }, name: 'select-future.json')
      report('audit', {}, name: 'select-mislabeled.json')
      report('select', { 'report_id' => '' }, name: 'select-anonymous.json')
      report('select', { 'recorded_at' => 'yesterday' }, name: 'select-undated.json')
      File.write(File.join(@dir, 'notes.json'), '{')

      data = summary
      expect(data.fetch('report_count')).to eq(1)
      expect(data.fetch('skipped_files').to_h { |file| [File.basename(file.fetch('path')), file.fetch('error')] }).to match(
        'select-anonymous.json' => 'missing report_id',
        'select-array.json' => 'not a JSON object',
        'select-broken.json' => a_string_starting_with('invalid JSON'),
        'select-future.json' => 'unsupported schema_version 2',
        'select-mislabeled.json' => 'type "audit" does not match the file name',
        'select-undated.json' => 'invalid recorded_at "yesterday"',
      )
    end

    it 'skips incomplete reports before they can replace earlier results or change the rates' do
      selection('1', 1.0, 'reason_code' => 'path')
      report('select', { 'spec_ratio' => 0.1, 'run_id' => '2', 'changed_files_source' => 'ci' })
      report('select', { 'full_run' => 'false', 'spec_ratio' => 0.1 })
      report('audit', { 'valid' => true, 'missed_specs' => ['spec/a_spec.rb'] })
      report('audit', { 'valid' => true, 'recorded_at' => '2026-12-11T00:00:00Z' })
      report('audit', { 'valid' => true, 'missed_specs' => [nil] })
      report('audit', { 'valid' => true, 'missed_specs' => [], 'retry_passed_specs' => 'spec/a_spec.rb' })
      report('audit', { 'missed_specs' => [] })
      report('map_worker', {})
      report('map_merge', { 'map_id' => 'map' })

      data = summary
      expect(data).to include('report_count' => 2, 'skipped_file_count' => 8)
      expect(data.fetch('select').first).to include('merge_request_count' => 1, 'full_run_count' => 1)
      expect(data.fetch('audit').first).to include('missed_specs' => { 'spec/a_spec.rb' => 1 })
    end

    it 'reads reports as UTF-8 whatever the locale and skips binary files' do
      selection('1', 1.0, 'reason_code' => 'label', 'changed_files' => ['app/models/注文.rb'])
      File.binwrite(File.join(@dir, 'select-gzipped.json'), Zlib.gzip('{}'))
      original = Encoding.default_external
      Encoding.default_external = Encoding::US_ASCII

      data = summary
      expect(data.fetch('select').first).to include('full_run_reasons' => { 'label' => 1 })
      expect(data.fetch('skipped_files')).to match([a_hash_including('error' => a_string_starting_with('invalid JSON'))])
    ensure
      Encoding.default_external = original
    end

    it 'counts a report found in two directories once' do
      first = File.join(@dir, 'first')
      second = File.join(@dir, 'second')
      data = report('select', { 'full_run' => false, 'spec_ratio' => 0.1 }, dir: first)
      report('select', data, dir: second)

      expect(summary([first, second]).fetch('report_count')).to eq(1)
    end

    it 'rejects a directory that does not exist' do
      expect { summary([File.join(@dir, 'missing')]) }.to raise_error(RailsTia::Error, /Report directory not found/)
    end
  end

  describe '.parse_time' do
    it 'reads a date as midnight UTC and a time with its offset' do
      expect(described_class.parse_time('2026-12-05', '--since')).to eq(Time.utc(2026, 12, 5))
      expect(described_class.parse_time('2026-12-05T09:00:00+09:00', '--since')).to eq(Time.utc(2026, 12, 5))
      expect(described_class.parse_time('2026-12-05T00:00:00Z', '--since')).to eq(Time.utc(2026, 12, 5))
      expect(described_class.parse_time(nil, '--since')).to be_nil
    end

    it 'rejects a time without an offset and an invalid date' do
      ['2026-12-05T00:00:00', '2026-02-30', 'last week'].each do |value|
        expect { described_class.parse_time(value, '--until') }.to raise_error(
          RailsTia::Error,
          "Invalid --until: #{value.inspect} (use a date such as 2026-12-05 or a time such as 2026-12-05T09:00:00+09:00)",
        )
      end
    end
  end

  describe '#to_text' do
    it 'summarizes every report type in plain lines' do
      selection('1', 0.1, 'time_ratio' => 0.05, 'map_id' => 'full', 'recorded_at' => '2026-12-06T00:00:00Z')
      selection('2', 1.0, 'reason_code' => 'path', 'prediction' => { 'spec_ratio' => 0.2 }, 'map_id' => 'full')
      selection('3', 1.0, 'reason_code' => 'not_merge_request', 'map_id' => 'full')
      selection('4', 0.3, 'changed_files_source' => 'base', 'map_id' => 'full')
      report('map_merge', { 'map_id' => 'full', 'generated_at' => '2026-12-05T00:00:00Z', 'spec_count' => 1200,
                            'source_count' => 800, 'edge_count' => 25_000 })
      report('audit', { 'run_id' => '2', 'against' => 'prediction', 'valid' => true,
                        'missed_specs' => %w(spec/a_spec.rb), 'baseline_excluded_specs' => %w(spec/b_spec.rb),
                        'ignored_specs' => [] })
      report('map_worker', { 'suite_seconds' => 412.4, 'node' => '1', 'worker' => '1' })
      File.write(File.join(@dir, 'select-broken.json'), '{')

      expect(described_class.load([@dir]).to_text).to eq(<<~TEXT.chomp)
        rails_tia stats: 2026-12-06T00:00:00Z – 2026-12-10T00:00:00Z (7 reports read, 1 skipped)

        select (changed files from ci): 3 runs from 3 reports
        - not merge requests: 1 run, excluded below
        - merge requests: 2 runs, 1 full run (50.0%): path 1; forced 0
        - executed spec_ratio: p50 10.0%, p90 100.0%, mean 55.0% (2 runs)
        - executed time_ratio: p50 5.0%, p90 5.0%, mean 5.0% (1 run)
        - predicted spec_ratio: p50 10.0%, p90 20.0% (2 runs)
        - predicted time_ratio: no runs
        - prediction errors: 0

        select (changed files from base): 1 run from 1 report
        - merge requests: 1 run, 0 full runs (0.0%); forced 0
        - executed spec_ratio: p50 30.0%, p90 30.0%, mean 30.0% (1 run)
        - executed time_ratio: no runs
        - predicted spec_ratio: p50 30.0%, p90 30.0% (1 run)
        - predicted time_ratio: no runs
        - prediction errors: 0

        audit against prediction: 1 audit from 1 report, 1 valid, 0 invalid
        - 1 audit missed 1 test file
          - spec/a_spec.rb (1 audit)
        - excluded: 1 failed at the baseline, 0 ignored

        maps used by selections: 1
        - spec_count 1,200 → 1,200 (min 1,200, max 1,200)
        - source_count 800 → 800 (min 800, max 800)
        - edge_count 25,000 → 25,000 (min 25,000, max 25,000)

        map generation: 1 run from 1 report
        - slowest worker suite_seconds: p50 412s, p90 412s, latest 412s
      TEXT
    end

    it 'says when there is nothing to summarize' do
      expect(described_class.load([@dir]).to_text).to eq(<<~TEXT.chomp)
        rails_tia stats: - – - (0 reports read)

        select: no reports

        audit: no reports

        maps used by selections: 0

        map generation: no reports
      TEXT
    end
  end
end
