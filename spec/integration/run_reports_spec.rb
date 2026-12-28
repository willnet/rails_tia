require 'open3'
require 'rbconfig'
require 'rails_tia/cli'

RSpec.describe 'CI run reports' do
  around do |example|
    Dir.mktmpdir do |root|
      @root = root
      @reports = File.join(root, 'history')
      example.run
    end
  end

  let(:env) do
    {
      'RAILS_TIA_REPORT_DIR' => 'history', 'RAILS_TIA_CONFIG' => nil, 'RAILS_TIA_FRAGMENT_PATH' => nil,
      'RAILS_TIA_FORCE_FULL_RUN' => nil,
      'GITHUB_SHA' => 'tested-sha', 'CI_COMMIT_SHA' => nil, 'GITHUB_RUN_ID' => '42',
      'GITHUB_RUN_ATTEMPT' => '2', 'CI_NODE_INDEX' => '3', 'TEST_ENV_NUMBER' => '2',
    }
  end

  def run_ruby(args, overrides = {})
    Open3.capture3(env.merge(overrides), RbConfig.ruby, '-I', File.expand_path('../../lib', __dir__),
                   *args, chdir: @root)
  end

  def cli(*args, overrides: {})
    run_ruby([File.expand_path('../../exe/rails-tia', __dir__), *args], overrides)
  end

  def records(type)
    Dir.glob(File.join(@reports, "#{type}-*.json")).to_h { |path| [path, JSON.parse(File.read(path))] }
  end

  def run_formatter(*args)
    run_ruby(%w(-rrails_tia/boot -S rspec --require rails_tia/formatter --format RailsTia::Formatter) + args)
  end

  it 'selects unmapped specs and reports them without mapped and changed specs when the glob starts with ./' do
    File.write(File.join(@root, '.rails_tia.yml'), "spec_glob: ./spec/**/*_spec.rb\n")
    Dir.mkdir(File.join(@root, 'spec'))
    %w[mapped changed missing].each { |name| File.write(File.join(@root, "spec/#{name}_spec.rb"), '') }
    config = RailsTia::Configuration.load(root: @root)
    RailsTia::Map.new(generated_at: Time.now).add('spec/mapped_spec.rb', ['lib/a.rb']).dump(config.map_path)
    File.write(File.join(@root, 'changes'), "lib/a.rb\nspec/changed_spec.rb\n")

    out, err, status = cli('select', '--changed-files-from', 'changes')
    expect(status).to be_success, err
    expect(out.lines(chomp: true)).to eq %w[spec/changed_spec.rb spec/mapped_spec.rb spec/missing_spec.rb]
    expect(err).to include('Selected 1 spec missing from the map: spec/missing_spec.rb')
    expect(records('select').values.fetch(0)).to include(
      'unmapped_specs' => ['spec/missing_spec.rb'], 'unmapped_spec_count' => 1, 'added_unmapped_spec_count' => 1,
    )
  end

  it 'selects and counts each spec once when alternatives in the glob overlap' do
    File.write(File.join(@root, '.rails_tia.yml'), "spec_glob: 'spec/{**,models}/*_spec.rb'\n")
    FileUtils.mkdir_p(File.join(@root, 'spec/models'))
    %w[spec/mapped_spec.rb spec/models/missing_spec.rb].each { |path| File.write(File.join(@root, path), '') }
    config = RailsTia::Configuration.load(root: @root)
    RailsTia::Map.new(generated_at: Time.now).add('spec/mapped_spec.rb', ['lib/a.rb']).dump(config.map_path)
    File.write(File.join(@root, 'changes'), "README.md\n")

    out, err, status = cli('select', '--changed-files-from', 'changes')
    expect(status).to be_success, err
    expect(out).to eq("spec/models/missing_spec.rb\n")
    expect(records('select').values.fetch(0)).to include(
      'total_spec_count' => 2, 'spec_ratio' => 0.5, 'unmapped_spec_count' => 1, 'added_unmapped_spec_count' => 1,
    )
  end

  it 'identifies the CircleCI job that wrote a report' do
    FileUtils.mkdir_p(File.join(@root, 'spec'))
    File.write(File.join(@root, 'spec/a_spec.rb'), "RSpec.describe('a') { it { expect(true).to be true } }")
    others = %w(GITHUB_SHA GITHUB_RUN_ID GITHUB_RUN_ATTEMPT GITHUB_REPOSITORY GITHUB_JOB CI_PROJECT_PATH CI_PIPELINE_ID
                CI_JOB_NAME CI_JOB_ID CI_NODE_INDEX).to_h { |name| [name, nil] }

    _, err, status = run_ruby(%w(-rrails_tia/boot -S rspec --require rails_tia/formatter --format RailsTia::Formatter),
                              others.merge('CIRCLE_SHA1' => 'circle-sha', 'CIRCLE_PIPELINE_ID' => 'pipeline-1',
                                           'CIRCLE_PROJECT_USERNAME' => 'example', 'CIRCLE_PROJECT_REPONAME' => 'app',
                                           'CIRCLE_JOB' => 'map', 'CIRCLE_BUILD_NUM' => '123',
                                           'CIRCLE_NODE_INDEX' => '1', 'CIRCLE_NODE_TOTAL' => '2'))
    expect(status).to be_success, err
    expect(records('map_worker').values.fetch(0)).to include(
      'commit_sha' => 'circle-sha', 'run_id' => 'pipeline-1', 'repository' => 'example/app',
      'job' => 'map', 'job_id' => '123', 'node' => '1',
    )
  end

  it 'links measured worker output, a replayable map, a selection and a full-suite audit' do
    FileUtils.mkdir_p(File.join(@root, 'spec'))
    File.write(File.join(@root, 'answer.rb'), "def answer\n  6 * 7\nend\n")
    File.write(File.join(@root, 'spec/answer_spec.rb'), <<~SPEC)
      require_relative '../answer'
      RSpec.describe('answer') { it { expect(answer).to eq(42) } }
    SPEC
    File.write(File.join(@root, 'spec/other_spec.rb'), "RSpec.describe('other') { it { expect(true).to be true } }")

    _, err, status = run_formatter
    expect(status).to be_success, err
    worker = records('map_worker').values.fetch(0)
    expect(worker).to include('schema_version' => 1, 'spec_count' => 2, 'example_count' => 2, 'failed' => false,
                              'rails_tia_version' => RailsTia::VERSION,
                              'node' => '3', 'worker' => '2', 'run_id' => '42', 'attempt' => '2')
    expect(worker['coverage_calls']).to be >= 2
    expect(worker['timings_seconds'].values_at('coverage', 'scan', 'write_fragment')).to all(be >= 0)

    _, err, status = cli('map', 'merge')
    expect(status).to be_success, err
    merged = records('map_merge').values.fetch(0)
    expect(merged.fetch('fragment_ids')).to eq([worker.fetch('fragment_id')])
    expect(merged).to include('map_commit_sha' => 'tested-sha', 'map_run_id' => '42')
    id = merged.fetch('map_id')
    archive = File.join(@reports, 'maps', "#{id}.json.gz")
    expect(merged.fetch('timings_seconds').fetch('archive_map')).to be >= 0
    [archive, records('map_merge').keys.fetch(0)].each do |path|
      expect(File.stat(path).mode & 0o777).to eq(0o644 & ~File.umask)
    end
    archived = Zlib::GzipReader.open(archive, &:read)
    expect(Digest::SHA256.hexdigest(archived)).to eq(id)
    expect(JSON.parse(archived).fetch('specs')).to contain_exactly('spec/answer_spec.rb', 'spec/other_spec.rb')

    # Re-merging the same fragments also supports an uncompressed local map.
    _, err, status = cli('map', 'merge', '--output', 'plain.json')
    expect(status).to be_success, err
    expect(records('map_merge').values.map { |row| row.fetch('map_id') }.uniq).to eq([id])
    expect(File.read(File.join(@root, 'plain.json'))).to eq(archived)

    File.write(File.join(@root, 'changes'), "answer.rb\n")
    out, err, status = cli('select', '--changed-files-from', 'changes')
    expect(status).to be_success, err
    expect(out).to eq("spec/answer_spec.rb\n")
    path, selection = records('select').first
    expect(selection).to include('map_id' => id, 'changed_files' => ['answer.rb'], 'spec_ratio' => 0.5,
                                 'changed_files_source' => 'file', 'base_sha' => nil)
    map_fields = { 'reason_code' => nil, 'map_id' => id, 'map_commit_sha' => 'tested-sha',
                   'map_generated_at' => merged.fetch('generated_at'), 'map_run_id' => '42' }
    expect(selection).to include(map_fields)
    expect(JSON.parse(File.read(File.join(@root, 'tmp/rails_tia/metrics.json')))).to include(map_fields)
    expect(selection.fetch('matches').fetch('answer.rb')).to eq(
      'mapped_specs' => 1, 'static_specs' => 0, 'changed_spec' => false,
    )
    expect(selection).to include('unmatched_files' => [], 'unmatched_file_count' => 0,
                                 'unmapped_specs' => [], 'unmapped_spec_count' => 0, 'added_unmapped_spec_count' => 0)

    FileUtils.mkdir_p(File.join(@root, 'junit'))
    File.write(File.join(@root, 'junit/a.xml'), '<testsuite/>')
    args = ['audit', '--selection-report', path, '--junit', 'junit', '--expect-junit', 'a.xml', '--expect-junit', 'b.xml']
    expect(cli(*args).last.exitstatus).to eq(1)
    incomplete = records('audit').values.fetch(0)
    expect(incomplete).to include('valid' => false, 'junit_complete' => false, 'missed_specs' => nil,
                                  'missing_junit_files' => ['b.xml'])
    expect(incomplete.fetch('validation_errors').join).to include('b.xml')

    File.write(File.join(@root, 'junit/b.xml'), '<testsuite><testcase file="spec/other_spec.rb"><failure/></testcase></testsuite>')
    expect(cli(*args).last.exitstatus).to eq(1)
    complete = records('audit').values.find { |audit| audit['junit_complete'] }
    expect(complete).to include('prediction_id' => selection.fetch('report_id'), 'map_id' => id, 'valid' => true,
                                'failed_specs' => ['spec/other_spec.rb'], 'missed_specs' => ['spec/other_spec.rb'])

    # The retried audit replaces the incomplete one, and the map comes from the merge reports.
    out, err, status = cli('stats', '--reports', 'history', '--format', 'json')
    expect(status).to be_success, err
    summary = JSON.parse(out)
    expect(summary.fetch('select')).to match([a_hash_including(
      'changed_files_source' => 'file', 'run_count' => 1, 'merge_request_count' => 1, 'full_run_count' => 0,
      'executed_spec_ratio' => { 'count' => 1, 'p50' => 0.5, 'p90' => 0.5, 'mean' => 0.5 },
    )])
    expect(summary.fetch('audit')).to match([a_hash_including(
      'against' => 'selection', 'report_count' => 2, 'audit_count' => 1, 'valid_count' => 1,
      'missed_specs' => { 'spec/other_spec.rb' => 1 },
    )])
    expect(summary.fetch('maps').fetch('series')).to match([a_hash_including(
      'map_id' => id, 'spec_count' => 2, 'source_count' => merged.fetch('source_count'), 'selection_count' => 1,
    )])
    expect(summary.fetch('map_generation')).to include('report_count' => 1, 'run_count' => 1)
    expect(summary.fetch('map_generation').fetch('series').first.fetch('max_suite_seconds'))
      .to eq(worker.fetch('suite_seconds').round(1))
  end

  it 'distinguishes successful empty selections, full runs, failed input, and disabled reporting' do
    args = %w(select --changed-files-from changes)
    File.write(File.join(@root, 'changes'), "unused.rb\n")
    FileUtils.mkdir_p(File.join(@root, 'spec'))
    File.write(File.join(@root, 'spec/sample_spec.rb'), '')
    expect(cli(*args, overrides: { 'RAILS_TIA_REPORT_DIR' => '' }).first).to eq("spec\n")
    expect(File.exist?(@reports)).to be(false)

    expect(cli(*args).first).to eq("spec\n")
    expect(records('select').values.first).to include('full_run' => true, 'reason_code' => 'missing_map',
                                                      'map_id' => nil, 'map_run_id' => nil, 'matches' => nil,
                                                      'selected_spec_count' => 1, 'total_spec_count' => 1)
    map_path = RailsTia::Map.new(generated_at: Time.now).add('spec/sample_spec.rb', ['other.rb'])
      .dump(File.join(@root, 'tmp/rails_tia/map.json.gz'))
    expect(cli(*args, overrides: { 'RAILS_TIA_REPORT_DIR' => '' }).first).to be_empty
    map_id = Digest::SHA256.hexdigest(Zlib::GzipReader.open(map_path, &:read))
    expect(JSON.parse(File.read(File.join(@root, 'tmp/rails_tia/metrics.json')))).to include('map_id' => map_id)
    stdout, stderr, = cli(*args)
    expect(stdout).to be_empty
    expect(stderr.lines.last).to eq("[rails_tia] No specs found for 1 changed file: unused.rb\n")
    expect(records('select').values).to include(a_hash_including('full_run' => false, 'selected_specs' => [],
                                                                  'selected_spec_count' => 0,
                                                                  'unmatched_files' => ['unused.rb'],
                                                                  'unmatched_file_count' => 1))
    stdout, _, status = cli('select', '--changed-files-from', 'absent')
    expect(status.exitstatus).to eq(1)
    expect(stdout).to be_empty
    expect(records('select').size).to eq(2)
  end

  it 'records the prediction behind a forced full run and audits failures against it' do
    FileUtils.mkdir_p(File.join(@root, 'spec'))
    %w(spec/answer_spec.rb spec/other_spec.rb).each { |spec| File.write(File.join(@root, spec), '') }
    RailsTia::Map.new(generated_at: Time.now).add('spec/answer_spec.rb', ['answer.rb'])
      .add('spec/other_spec.rb', ['other.rb']).dump(File.join(@root, 'tmp/rails_tia/map.json.gz'))
    File.write(File.join(@root, 'changes'), "answer.rb\n")

    FileUtils.mkdir_p(File.join(@root, 'timings'))
    File.write(File.join(@root, 'timings/all.xml'), '<testsuite><testcase file="spec/answer_spec.rb" time="1.0"/>' \
                                                    '<testcase file="spec/other_spec.rb" time="3.0"/></testsuite>')
    out, err, status = cli('select', '--changed-files-from', 'changes', '--junit-dir', 'timings',
                           overrides: { 'RAILS_TIA_FORCE_FULL_RUN' => '1' })
    expect(status).to be_success, err
    expect(out).to eq("spec\n")
    expect(err).to include('Full run forced by RAILS_TIA_FORCE_FULL_RUN', 'Prediction without full-run rules: 1 / 2 (50.0%)')
    selection_path, selection = records('select').first
    expect(selection).to include(
      'full_run' => true, 'reason_code' => 'forced', 'forced' => true, 'selected_spec_count' => 2,
      'selected_specs' => %w(spec/answer_spec.rb spec/other_spec.rb), 'prediction_error' => nil,
      'time_ratio' => 1.0,
      'prediction' => { 'specs' => ['spec/answer_spec.rb'], 'spec_count' => 1, 'spec_ratio' => 0.5, 'time_ratio' => 0.25 },
    )
    expect(selection.fetch('matches')).to eq(
      'answer.rb' => { 'mapped_specs' => 1, 'static_specs' => 0, 'changed_spec' => false },
    )
    expect(JSON.parse(File.read(File.join(@root, 'tmp/rails_tia/metrics.json')))).not_to have_key('prediction')

    xml = File.join(@root, 'shard.xml')
    args = ['audit', '--junit', '.', '--selection-report', selection_path]
    File.write(xml, '<testsuite><testcase file="spec/other_spec.rb"><failure/></testcase></testsuite>')
    expect(cli(*args).last).to be_success
    expect(cli(*args, '--against', 'selection').last).to be_success
    _, err, status = cli(*args, '--against', 'prediction')
    expect(status.exitstatus).to eq(1)
    expect(err).to include('Prediction missed 1 failing specs', 'spec/other_spec.rb')
    expect(records('audit').values).to include(
      a_hash_including('against' => 'selection', 'full_run' => true, 'missed_specs' => []),
      a_hash_including('against' => 'prediction', 'full_run' => false, 'valid' => true,
                       'missed_specs' => ['spec/other_spec.rb']),
    )
    expect(records('audit').values.count { |row| row['against'] == 'selection' }).to eq(2)
    File.write(xml, '<testsuite><testcase file="spec/answer_spec.rb"><failure/></testcase></testsuite>')
    expect(cli(*args, '--against', 'prediction').last).to be_success
    audit_count = records('audit').size
    expect(cli(*args, '--against', 'everything').last.exitstatus).to eq(1)
    expect(records('audit').size).to eq(audit_count)
  end

  it 'keeps a full run when the prediction cannot be computed and explains why audit cannot use it' do
    # A brace alternative expands outside the project only at selection time.
    project = File.join(@root, 'project')
    FileUtils.mkdir_p(File.join(project, 'spec'))
    File.write(File.join(project, 'spec/a_spec.rb'), '')
    File.write(File.join(@root, 'outside_spec.rb'), '')
    File.write(File.join(project, '.rails_tia.yml'), <<~YAML)
      full_run:
        paths: [Gemfile.lock]
      static_mapping:
        - source: 'Gemfile\\.lock'
          test_glob: '{..,spec}/*_spec.rb'
    YAML
    RailsTia::Map.new(generated_at: Time.now).add('spec/a_spec.rb', ['a.rb'])
      .dump(File.join(project, 'tmp/rails_tia/map.json.gz'))
    File.write(File.join(project, 'changes'), "Gemfile.lock\n")
    overrides = { 'RAILS_TIA_REPORT_DIR' => @reports }

    out, err, status = cli('select', '--root', 'project', '--changed-files-from', 'project/changes', overrides: overrides)
    expect(status).to be_success, err
    expect(out).to eq("spec\n")
    expect(err).to include('Cannot compute the prediction for a full run', 'Full-run path changed: Gemfile.lock')
    selection_path, selection = records('select').first
    expect(selection).to include('full_run' => true, 'reason_code' => 'path', 'prediction' => nil, 'matches' => nil)
    expect(selection.fetch('prediction_error')).to start_with('RailsTia::StaticMapping::InvalidGlob:')

    File.write(File.join(@root, 'shard.xml'), '<testsuite/>')
    _, err, status = cli('audit', '--root', 'project', '--junit', '.', '--selection-report', selection_path,
                         '--against', 'prediction', overrides: overrides)
    expect(status.exitstatus).to eq(1)
    expect(err).to include('Selection report has no prediction (reason_code: path, error: RailsTia::StaticMapping::InvalidGlob:')
  end

  it 'cannot audit against a prediction the selection report does not have' do
    File.write(File.join(@root, 'changes'), "answer.rb\n")
    expect(cli('select', '--changed-files-from', 'changes').last).to be_success
    selection_path, selection = records('select').first
    expect(selection).to include('reason_code' => 'missing_map', 'forced' => false, 'prediction' => nil)
    File.write(File.join(@root, 'shard.xml'), '<testsuite/>')

    _, err, status = cli('audit', '--junit', '.', '--selection-report', selection_path, '--against', 'prediction')
    expect(status.exitstatus).to eq(1)
    expect(err).to include('Selection report has no prediction (reason_code: missing_map)')
    expect(records('audit').values.first).to include('against' => 'prediction', 'valid' => false, 'missed_specs' => nil)

    File.write(File.join(@root, 'predicted.txt'), '')
    _, err, status = cli('audit', '--junit', '.', '--predicted', 'predicted.txt', '--against', 'prediction')
    expect(status.exitstatus).to eq(1)
    expect(err).to include('--against prediction requires --selection-report')
  end

  it 'audits a full run after the fact from the changes since the previous full run' do
    git_env = { 'GIT_CONFIG_GLOBAL' => File::NULL, 'GIT_CONFIG_NOSYSTEM' => '1' }
    git = lambda do |*args|
      output, status = Open3.capture2e(git_env, 'git', '-c', 'commit.gpgsign=false', '-c', 'user.name=Test',
                                       '-c', 'user.email=test@example.com', *args, chdir: @root)
      raise output unless status.success?

      output.strip
    end
    names = %w(a b c d)
    %w(spec app).each { |dir| FileUtils.mkdir_p(File.join(@root, dir)) }
    names.each do |name|
      File.write(File.join(@root, "spec/#{name}_spec.rb"), '')
      File.write(File.join(@root, "app/#{name}.rb"), "# #{name}\n")
    end
    File.write(File.join(@root, '.rails_tia.yml'), "full_run:\n  paths: [Gemfile.lock]\n")
    git.call('init', '-q')
    git.call('add', '-A')
    git.call('commit', '-qm', 'Previous full run')
    base = git.call('rev-parse', 'HEAD')
    File.write(File.join(@root, 'app/a.rb'), "# changed\n")
    File.write(File.join(@root, 'Gemfile.lock'), '')
    git.call('add', '-A')
    git.call('commit', '-qm', 'Failed full run')
    map = RailsTia::Map.new(generated_at: Time.now)
    names.each { |name| map.add("spec/#{name}_spec.rb", ["app/#{name}.rb"]) }
    map.dump(File.join(@root, 'tmp/rails_tia/map.json.gz'))

    out, err, status = cli('select', '--base', base, overrides: git_env)
    expect(status).to be_success, err
    expect(out).to eq("spec\n")
    selection_path, selection = records('select').first
    expect(selection).to include('reason_code' => 'path', 'changed_files_source' => 'base', 'base_sha' => base,
                                 'changed_files' => %w(Gemfile.lock app/a.rb))
    expect(selection.fetch('prediction').fetch('specs')).to eq(['spec/a_spec.rb'])

    testcase = ->(name, example) { %(<testcase classname="spec.#{name}_spec" name="#{example}" file="./spec/#{name}_spec.rb"><failure/></testcase>) }
    FileUtils.mkdir_p(File.join(@root, 'junit'))
    File.write(File.join(@root, 'junit/head.xml'),
               "<testsuite>#{testcase.('a', 'a')}#{testcase.('b', 'b')}#{testcase.('c', 'c')}#{testcase.('d', 'd')}</testsuite>")
    FileUtils.mkdir_p(File.join(@root, 'baseline'))
    File.write(File.join(@root, 'baseline/head.xml'), "<testsuite>#{testcase.('b', 'b')}#{testcase.('d', 'other')}</testsuite>")
    File.write(File.join(@root, 'flaky.txt'), "# Known flaky specs\n\nspec/c_spec.rb\n")
    File.write(File.join(@root, 'more-flaky.txt'), "spec/c_spec.rb\n  spec/e_*_spec.rb  \n")

    _, err, status = cli('audit', '--selection-report', selection_path, '--against', 'prediction', '--junit', 'junit',
                         '--baseline-junit', 'baseline', '--ignore', 'flaky.txt', '--ignore', 'more-flaky.txt')
    expect(status.exitstatus).to eq(1)
    expect(err).to include('Prediction missed 1 failing specs (4 failing specs: 1 predicted, ' \
                           "1 also failed at the baseline, 1 ignored):\n  - spec/d_spec.rb")
    expect(records('audit').values.first).to include(
      'prediction_id' => selection.fetch('report_id'), 'valid' => true,
      'failed_specs' => %w(spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb spec/d_spec.rb),
      'missed_specs' => ['spec/d_spec.rb'], 'baseline_excluded_specs' => ['spec/b_spec.rb'],
      'ignored_specs' => ['spec/c_spec.rb'], 'ignore_patterns' => %w(spec/c_spec.rb spec/e_*_spec.rb),
      'baseline_junit_file_count' => 1,
    )

    records('audit').each_key { |path| File.delete(path) }
    File.write(File.join(@root, 'baseline/truncated.xml'), '<testsuite>')
    _, err, status = cli('audit', '--selection-report', selection_path, '--against', 'prediction', '--junit', 'junit',
                         '--baseline-junit', 'baseline', '--ignore', 'flaky.txt')
    expect(status.exitstatus).to eq(1)
    expect(err).to include('Cannot validate audit', 'Baseline JUnit: Could not read junit.xml')
    expect(records('audit').values.first).to include(
      'valid' => false, 'missed_specs' => nil, 'baseline_excluded_specs' => nil, 'ignored_specs' => nil,
      'ignore_patterns' => ['spec/c_spec.rb'], 'baseline_junit_file_count' => 1,
    )
  end

  it 'invalidates an audit when the baseline directory includes the current run' do
    FileUtils.mkdir_p(File.join(@root, 'reports/current'))
    File.write(File.join(@root, 'reports/previous.xml'), '<testsuite/>')
    File.write(File.join(@root, 'reports/current/head.xml'),
               '<testsuite><testcase file="spec/a_spec.rb" name="new"><failure/></testcase></testsuite>')
    File.write(File.join(@root, 'predicted'), '')

    _, err, status = cli('audit', '--predicted', 'predicted', '--junit', 'reports/current', '--baseline-junit', 'reports')

    expect(status.exitstatus).to eq(1)
    expect(err).to include('Cannot validate audit', 'same JUnit XML file')
    expect(records('audit').values.first).to include('valid' => false, 'missed_specs' => nil,
                                                    'baseline_excluded_specs' => nil)
  end

  it 'rejects an unrecognized force value without printing a selection' do
    File.write(File.join(@root, 'changes'), "answer.rb\n")
    out, err, status = cli('select', '--changed-files-from', 'changes', overrides: { 'RAILS_TIA_FORCE_FULL_RUN' => 'on' })
    expect(status.exitstatus).to eq(1)
    expect(out).to be_empty
    expect(err).to include('RAILS_TIA_FORCE_FULL_RUN must be 1, true, 0, or false: "on"')
  end

  it 'audits full-run selection reports and rejects corrupt or mismatched predictions' do
    File.write(File.join(@root, 'changes'), "source.rb\n")
    expect(cli('select', '--changed-files-from', 'changes').last).to be_success
    selection_path = records('select').keys.fetch(0)
    File.write(File.join(@root, 'shard.xml'), '<testsuite><testcase file="spec/a_spec.rb"><error/></testcase></testsuite>')
    args = ['audit', '--junit', '.', '--selection-report', selection_path]
    expect(cli(*args).last).to be_success
    expect(records('audit').values.first).to include('full_run' => true, 'missed_specs' => [], 'junit_complete' => nil,
                                                     'baseline_excluded_specs' => nil, 'ignored_specs' => nil,
                                                     'ignore_patterns' => nil, 'baseline_junit_file_count' => nil)
    expect(cli(*args, overrides: { 'GITHUB_SHA' => 'other' }).last.exitstatus).to eq(1)
    File.write(selection_path, '{}')
    expect(cli(*args).last.exitstatus).to eq(1)
    _, err, status = cli('audit', '--junit', '.', '--selection-report', @root)
    expect(status.exitstatus).to eq(1)
    expect(err).to start_with('[rails_tia] Cannot read selection report')
    expect(records('audit').size).to eq(1)
  end

  it 'finishes RSpec output, merges the map and returns the actual selection when history cannot be written' do
    File.write(@reports, 'occupied')
    FileUtils.mkdir_p(File.join(@root, 'spec'))
    File.write(File.join(@root, 'spec/a_spec.rb'), "RSpec.describe('a') { it { expect(true).to be true } }")
    _, err, status = run_formatter('--format', 'json', '--out', 'suite.json')
    expect(err).to include('Cannot save run report')
    expect(status).to be_success, err
    expect(JSON.parse(File.read(File.join(@root, 'suite.json'))).fetch('summary'))
      .to include('example_count' => 1, 'failure_count' => 0)

    _, err, status = cli('map', 'merge')
    expect(err).to include('Cannot save run report', 'Merged 1 fragments')
    expect(status).to be_success, err
    config = RailsTia::Configuration.load(root: @root)
    expect(RailsTia::Map.load(config.map_path).specs).to contain_exactly('spec/a_spec.rb')

    File.write(File.join(@root, 'changes'), "spec/a_spec.rb\n")
    out, err, status = cli('select', '--changed-files-from', 'changes')
    expect(err).to include('Cannot save run report')
    expect(out).to eq("spec/a_spec.rb\n")
    expect(status).to be_success, err
  end

  it 'preserves audit diagnostics and exit status when the history directory is unwritable' do
    File.write(@reports, 'occupied')
    predicted = File.join(@root, 'predicted.txt')
    File.write(predicted, '')
    File.write(File.join(@root, 'shard.xml'), '<testsuite><testcase file="spec/a_spec.rb"><failure/></testcase></testsuite>')
    args = %w(audit --predicted predicted.txt --junit . --expect-junit shard.xml)
    _, err, status = cli(*args)
    expect(status.exitstatus).to eq(1)
    expect(err).to include('Cannot save run report', 'Prediction missed 1 failing specs')

    File.write(predicted, "spec/a_spec.rb\n")
    _, err, status = cli(*args)
    expect(status).to be_success, err
    expect(err).to include('Cannot save run report', 'No missed failures')
  end

  it 'warns if a history field cannot be encoded and publishes no partial report' do
    report = RailsTia::RunReport.new('select', @reports)
    expect { report.write { { job: "\xff".b.force_encoding('UTF-8') } } }
      .to output(/Cannot save run report/).to_stderr
    expect(Dir.children(@reports)).to be_empty
  end

  it 'distinguishes an unreadable shard from a readable one with an unidentified failing spec' do
    File.write(File.join(@root, 'predicted.txt'), '')
    FileUtils.mkdir_p(File.join(@root, 'junit/nodes'))
    file = File.join(@root, 'junit/nodes/1.xml')
    args = %w(audit --predicted predicted.txt --junit junit --expect-junit ./nodes//1.xml)
    File.write(file, '<testsuite>')
    expect(cli(*args).last.exitstatus).to eq(1)
    expect(records('audit').values.first).to include('junit_complete' => false, 'missing_junit_files' => [],
                                                     'valid' => false, 'prediction_id' => nil)
    File.write(file, '<testsuite><testcase><failure/></testcase></testsuite>')
    expect(cli(*args).last.exitstatus).to eq(1)
    complete = records('audit').values.find { |row| row['junit_complete'] }
    expect(complete).to include('missing_junit_files' => [], 'valid' => false, 'missed_specs' => nil)
    expect(complete.fetch('validation_errors').join).to include('no file attribute')
  end

  it 'keeps the worker measurements from failed tests and records the failed specs in their map' do
    FileUtils.mkdir_p(File.join(@root, 'spec'))
    File.write(File.join(@root, 'spec/failing_spec.rb'), "RSpec.describe('failure') { it { expect(false).to be true } }")
    expect(run_formatter.last.exitstatus).to eq(1)
    expect(records('map_worker').values.first).to include(
      'failed' => true, 'complete' => true, 'failed_spec_count' => 1, 'example_count' => 1,
    )
    map = RailsTia::Map.load(Dir.glob(File.join(@root, 'tmp/rails_tia/fragments/*')).fetch(0))
    expect(map.failed_specs).to contain_exactly('spec/failing_spec.rb')
  end
end
