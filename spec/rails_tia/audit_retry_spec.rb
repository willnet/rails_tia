require 'rails_tia/cli'

RSpec.describe 'Marking missed failures that pass on retry' do
  around do |example|
    original = ENV.fetch('RAILS_TIA_REPORT_DIR', nil)
    Dir.mktmpdir do |root|
      @root = root
      ENV['RAILS_TIA_REPORT_DIR'] = File.join(root, 'reports')
      example.run
    end
  ensure
    ENV['RAILS_TIA_REPORT_DIR'] = original
  end

  # The formatter writes the file as "./spec/..." and derives the classname from it.
  def testcase(name, result = nil, file: 'spec/a_spec.rb', classname: 'spec.a_spec')
    %(<testcase classname="#{classname}" name="#{name}" file="./#{file}">#{"<#{result}/>" if result}</testcase>)
  end

  def junit(dir, *testcases, name: 'rspec.xml', attributes: '')
    path = File.join(@root, dir, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "<testsuite #{attributes}>#{testcases.join}</testsuite>")
  end

  def audit(*options, predicted: [])
    File.write(File.join(@root, 'predicted.txt'), predicted.map { |spec| "#{spec}\n" }.join)
    RailsTia::Cli.start(['audit', '--root', @root, '--junit', File.join(@root, 'initial'),
                         '--predicted', File.join(@root, 'predicted.txt'), *options])
  end

  def audit_with_retry(*options, **keywords)
    audit('--retry-junit', File.join(@root, 'retry'), *options, **keywords)
  end

  def report
    JSON.parse(File.read(Dir.glob(File.join(@root, 'reports/audit-*.json')).fetch(0)))
  end

  it 'keeps a missed failure that passed on retry and marks it apart from the unresolved ones' do
    junit('initial', testcase('x', 'failure'), testcase('y', 'error'),
          testcase('z', 'failure', file: 'spec/b_spec.rb'), testcase('w', 'failure', file: 'spec/c_spec.rb'))
    junit('retry', testcase('x'), testcase('y'), testcase('z', 'failure', file: 'spec/b_spec.rb'),
          testcase('w', file: 'spec/c_spec.rb'))

    expect { expect(audit_with_retry(predicted: %w(spec/c_spec.rb))).to eq(1) }.to output(<<~TEXT).to_stderr
      [rails_tia] Prediction missed 2 failing specs, 1 of which passed on retry:
        - spec/b_spec.rb
        - spec/a_spec.rb (passed on retry)
    TEXT
    expect(report).to include('valid' => true, 'missed_specs' => %w(spec/a_spec.rb spec/b_spec.rb),
                              'retry_passed_specs' => %w(spec/a_spec.rb), 'retry_junit_file_count' => 1, 'fail_on' => 'missed')
  end

  it 'records no retry result without --retry-junit' do
    junit('initial', testcase('x', 'failure'))

    expect { expect(audit).to eq(1) }.to output(<<~TEXT).to_stderr
      [rails_tia] Prediction missed 1 failing specs:
        - spec/a_spec.rb
    TEXT
    expect(report).to include('missed_specs' => %w(spec/a_spec.rb), 'retry_passed_specs' => nil,
                              'retry_junit_file_count' => nil)
  end

  it 'matches testcases across files of a parallel run and its retry' do
    junit('initial', testcase('x', 'failure'), name: 'node-1/rspec1.xml')
    junit('initial', testcase('y', 'failure', file: 'spec/b_spec.rb'), name: 'node-2/rspec2.xml')
    junit('retry', testcase('y', file: 'spec/b_spec.rb'), name: 'node-1/retry.xml')
    junit('retry', testcase('x'), name: 'node-2/retry.xml')

    expect { audit_with_retry }.to output(/missed 2 failing specs, 2 of which passed on retry/).to_stderr
  end

  {
    'failed again' => [%w(x failure), %w(x failure)],
    'ended in an error' => [%w(x failure), %w(x error)],
    'was skipped' => [%w(x failure), %w(x skipped)],
    'did not run' => [%w(x failure), %w(y)],
    'has no name' => [['', 'failure'], ['']],
  }.each do |reason, (first, second)|
    it "leaves a failure unresolved if its testcase #{reason}" do
      junit('initial', testcase(*first))
      junit('retry', testcase(*second))

      expect { expect(audit_with_retry('--fail-on', 'unresolved')).to eq(1) }
        .to output(/missed 1 failing specs, 0 of which passed on retry:\n  - spec\/a_spec\.rb$/).to_stderr
    end
  end

  it 'leaves a failure unresolved if only another file or classname passed on retry' do
    junit('initial', testcase('x', 'failure'))
    junit('retry', testcase('x', file: 'spec/b_spec.rb'), testcase('x', classname: 'spec.b_spec'))

    expect { audit_with_retry }.to output(/0 of which passed on retry/).to_stderr
  end

  it 'leaves a failure unresolved if the initial run has another testcase with the same name' do
    junit('initial', testcase('x', 'failure'), testcase('x'))
    junit('retry', testcase('x'))

    expect { audit_with_retry }.to output(/0 of which passed on retry/).to_stderr
  end

  [[nil, nil], ['failure', nil], ['skipped', nil]].each do |results|
    it "leaves a failure unresolved if the retry has two testcases with its name (#{results.map { |r| r || 'pass' }.join(', ')})" do
      junit('initial', testcase('x', 'failure'))
      results.each_with_index { |result, index| junit('retry', testcase('x', result), name: "#{index}.xml") }

      expect { audit_with_retry }.to output(/0 of which passed on retry/).to_stderr
    end
  end

  it 'leaves a spec unresolved while one of its testcases fails, even one that passed at first' do
    junit('initial', testcase('x', 'failure'), testcase('y', 'failure'),
          testcase('z', 'failure', file: 'spec/b_spec.rb'), testcase('w', file: 'spec/b_spec.rb'))
    junit('retry', testcase('x'), testcase('y', 'failure'),
          testcase('z', file: 'spec/b_spec.rb'), testcase('w', 'failure', file: 'spec/b_spec.rb'))

    expect { audit_with_retry }.to output(/missed 2 failing specs, 0 of which passed on retry/).to_stderr
  end

  it 'leaves a spec unresolved if the retry ran only one of its failing testcases' do
    junit('initial', testcase('x', 'failure'), testcase('y', 'failure'))
    junit('retry', testcase('x'))

    expect { audit_with_retry }.to output(/missed 1 failing specs, 0 of which passed on retry/).to_stderr
  end

  it 'accepts no pass from a retry with an error outside its testcases, even in another file' do
    junit('initial', testcase('x', 'failure'))
    junit('retry', testcase('x'))
    junit('retry', name: 'load_error.xml', attributes: 'tests="0" failures="0" errors="1"')

    expect { expect(audit_with_retry('--fail-on', 'unresolved')).to eq(1) }.to output(<<~TEXT).to_stderr
      [rails_tia] #{File.join(@root, 'retry/load_error.xml')}: An error outside the testcases does not identify its spec file, so no failure counts as passed on retry
      [rails_tia] Prediction missed 1 failing specs, 0 of which passed on retry:
        - spec/a_spec.rb
    TEXT
    expect(report).to include('valid' => true, 'missed_specs' => %w(spec/a_spec.rb), 'retry_passed_specs' => [])
  end

  it 'cannot validate a full run with an error outside its testcases, even if every failure passed on retry' do
    junit('initial', testcase('x', 'failure'), attributes: 'failures="1" errors="1"')
    junit('retry', testcase('x'))

    expect { expect(audit_with_retry('--fail-on', 'unresolved')).to eq(1) }.to output(/Cannot validate audit/).to_stderr
    expect(report).to include('valid' => false, 'missed_specs' => nil, 'retry_passed_specs' => nil)
  end

  it 'marks failures missed by the prediction of a selection report' do
    junit('initial', testcase('x', 'failure'), testcase('x', 'failure', file: 'spec/b_spec.rb'))
    junit('retry', testcase('x'), testcase('x', file: 'spec/b_spec.rb'))
    selection = File.join(@root, 'selection.json')
    File.write(selection, JSON.generate(
      'schema_version' => 1, 'type' => 'select', 'report_id' => 'id', 'full_run' => true,
      'selected_specs' => %w(spec/a_spec.rb spec/b_spec.rb), 'prediction' => { 'specs' => %w(spec/b_spec.rb) },
    ))

    args = ['audit', '--root', @root, '--junit', File.join(@root, 'initial'), '--retry-junit', File.join(@root, 'retry'),
            '--selection-report', selection, '--against', 'prediction']
    expect { expect(RailsTia::Cli.start(args)).to eq(1) }
      .to output(/missed 1 failing specs, 1 of which passed on retry:\n  - spec\/a_spec\.rb \(passed on retry\)$/).to_stderr
  end

  it 'keeps specs excluded by the baseline or an ignore file apart from those that passed on retry' do
    specs = %w(spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb spec/d_spec.rb)
    junit('initial', *specs.map { |spec| testcase('x', 'failure', file: spec) })
    junit('baseline', testcase('x', 'failure', file: 'spec/a_spec.rb'))
    junit('retry', *specs.first(3).map { |spec| testcase('x', file: spec) })
    File.write(File.join(@root, 'ignore'), "spec/b_spec.rb\n")

    options = ['--baseline-junit', File.join(@root, 'baseline'), '--ignore', File.join(@root, 'ignore')]
    expect { audit_with_retry(*options) }.to output(<<~TEXT).to_stderr
      [rails_tia] Prediction missed 2 failing specs, 1 of which passed on retry (4 failing specs: 0 predicted, 1 also failed at the baseline, 1 ignored):
        - spec/d_spec.rb
        - spec/c_spec.rb (passed on retry)
    TEXT
    expect(report).to include('missed_specs' => %w(spec/c_spec.rb spec/d_spec.rb), 'retry_passed_specs' => %w(spec/c_spec.rb),
                              'baseline_excluded_specs' => %w(spec/a_spec.rb), 'ignored_specs' => %w(spec/b_spec.rb))
  end

  describe '--fail-on' do
    before do
      junit('initial', testcase('x', 'failure'))
      junit('retry', testcase('x'))
    end

    it 'exits with status 1 for a failure that passed on retry by default' do
      expect { expect(audit_with_retry).to eq(1) }.to output.to_stderr
      expect { expect(audit_with_retry('--fail-on', 'missed')).to eq(1) }.to output.to_stderr
    end

    it 'succeeds with unresolved if every missed failure passed on retry, and still lists them' do
      expect { expect(audit_with_retry('--fail-on', 'unresolved')).to eq(0) }.to output(<<~TEXT).to_stderr
        [rails_tia] Prediction missed 1 failing specs, 1 of which passed on retry:
          - spec/a_spec.rb (passed on retry)
      TEXT
      expect(report).to include('missed_specs' => %w(spec/a_spec.rb), 'fail_on' => 'unresolved')
    end

    it 'fails with unresolved if the audit is invalid' do
      junit('retry', '<unclosed>', name: 'broken.xml')

      expect { expect(audit_with_retry('--fail-on', 'unresolved')).to eq(1) }.to output(/Cannot validate audit/).to_stderr
    end

    it 'requires --retry-junit for unresolved' do
      expect { expect(audit('--fail-on', 'unresolved')).to eq(1) }
        .to output("[rails_tia] --fail-on unresolved requires --retry-junit\n").to_stderr
    end
  end

  describe 'retry directories without results' do
    [nil, 'retry'].each do |existing|
      it "keeps every miss unresolved and says so (#{existing ? 'empty' : 'missing'} directory)" do
        junit('initial', testcase('x', 'failure'))
        FileUtils.mkdir_p(File.join(@root, existing)) if existing

        expect { expect(audit_with_retry('--fail-on', 'unresolved')).to eq(1) }.to output(
          a_string_starting_with("[rails_tia] No retry JUnit XML files found in #{File.join(@root, 'retry')}")
            .and(a_string_including("missed 1 failing specs, 0 of which passed on retry:\n  - spec/a_spec.rb\n")),
        ).to_stderr
        expect(report).to include('valid' => true, 'retry_passed_specs' => [], 'retry_junit_file_count' => 0)
      end
    end

    it 'accepts a run without missed failures, which needs no retry' do
      junit('initial', testcase('x', 'failure'))

      expect { expect(audit_with_retry(predicted: %w(spec/a_spec.rb))).to eq(0) }
        .to output("[rails_tia] No missed failures (all 1 failing specs were predicted)\n").to_stderr
    end
  end

  describe 'invalid retry results' do
    before { junit('initial', testcase('x', 'failure')) }

    def expect_invalid(message, *options)
      expect { expect(audit_with_retry(*options)).to eq(1) }
        .to output(/Cannot validate audit:\n  - #{message}/).to_stderr
      expect(report).to include('valid' => false, 'missed_specs' => nil, 'retry_passed_specs' => nil)
    end

    it 'cannot validate the audit if a retry file is malformed, even if another one shows a pass' do
      junit('retry', testcase('x'))
      junit('retry', '<unclosed>', name: 'broken.xml')

      expect_invalid('Retry JUnit: Could not read junit.xml')
    end

    it 'cannot validate the audit if a failing testcase of the retry has no file' do
      junit('retry', testcase('x'), '<testcase name="y"><failure/></testcase>')

      expect_invalid('Retry JUnit: .*no file attribute')
    end

    it 'rejects a retry directory inside the directory of the initial run' do
      junit('initial/retry', testcase('x'))
      File.symlink('initial/retry', File.join(@root, 'retry'))

      expect_invalid('The current run and retry include the same JUnit XML file')
    end

    it 'prints no missed failures if the directory of the initial run includes the retry' do
      junit('initial', testcase('x', 'failure'))
      junit('initial/retry', testcase('y', 'failure', file: 'spec/b_spec.rb'))

      expect { expect(audit('--retry-junit', File.join(@root, 'initial/retry'))).to eq(1) }.to output(<<~TEXT).to_stderr
        [rails_tia] Cannot validate audit:
          - The current run and retry include the same JUnit XML file
      TEXT
    end

    it 'rejects a retry that is the baseline run' do
      junit('retry', testcase('x'))

      expect_invalid('The baseline and retry include the same JUnit XML file', '--baseline-junit', File.join(@root, 'retry'))
    end
  end
end
