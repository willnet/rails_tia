RSpec.describe RailsTia::Audit do
  # Minimal double representing a full-suite run. Pass the failing spec files, or a hash from each
  # failing spec file to the names of its failing testcases.
  def report(failures, errors: [])
    failures = failures.to_h { |spec| [spec, ['example']] } if failures.is_a?(Array)
    testcases = failures.transform_values { |names| names.to_set { |name| ['classname', name] } }
    instance_double(RailsTia::JunitReport, failed_files: Set.new(testcases.keys), failed_testcases: testcases,
                                           validation_errors: errors, errors_outside_testcases: [],
                                           file_ids: Set.new)
  end

  it 'reports no missed failures when the prediction includes every failing spec' do
    result = described_class.new(
      junit_report: report(%w(spec/models/user_spec.rb)),
      predicted_specs: %w(spec/models/user_spec.rb spec/jobs/import_job_spec.rb),
    ).call

    expect(result).to be_ok
    expect(result.missed_specs).to be_empty
    expect(result.summary).to eq '[rails_tia] No missed failures (all 1 failing specs were predicted)'
  end

  it 'reports failing specs omitted from the prediction' do
    result = described_class.new(
      junit_report: report(%w(spec/models/user_spec.rb spec/requests/users_request_spec.rb)),
      predicted_specs: %w(spec/models/user_spec.rb),
    ).call

    expect(result).not_to be_ok
    expect(result.missed_specs.to_a).to eq %w(spec/requests/users_request_spec.rb)
    expect(result.summary).to eq "[rails_tia] Prediction missed 1 failing specs:\n  - spec/requests/users_request_spec.rb"
    expect(result.baseline_excluded_specs).to be_nil
    expect(result.ignored_specs).to be_nil
  end

  it 'reports no missed failures when all specs pass' do
    result = described_class.new(junit_report: report([]), predicted_specs: []).call

    expect(result).to be_ok
  end

  it 'reports that the audit cannot be validated when the input is invalid' do
    result = described_class.new(
      junit_report: report([]), predicted_specs: [], input_errors: ['Selection report has no prediction'],
    ).call

    expect(result).not_to be_ok
    expect(result.summary).to include('Cannot validate audit', 'Selection report has no prediction')
  end

  describe 'excluding failures from the baseline' do
    it 'excludes an unpredicted spec whose failing testcases all failed at the baseline' do
      result = described_class.new(
        junit_report: report({ 'spec/a_spec.rb' => %w(x), 'spec/b_spec.rb' => %w(y) }),
        predicted_specs: [],
        baseline_report: report({ 'spec/a_spec.rb' => %w(x z) }),
      ).call

      expect(result.missed_specs.to_a).to eq %w(spec/b_spec.rb)
      expect(result.baseline_excluded_specs.to_a).to eq %w(spec/a_spec.rb)
      expect(result.ignored_specs).to be_nil
    end

    it 'reports a spec with a new failing testcase even though the file failed at the baseline' do
      result = described_class.new(
        junit_report: report({ 'spec/a_spec.rb' => %w(x y) }),
        predicted_specs: [],
        baseline_report: report({ 'spec/a_spec.rb' => %w(x) }),
      ).call

      expect(result.missed_specs.to_a).to eq %w(spec/a_spec.rb)
      expect(result.baseline_excluded_specs).to be_empty
    end

    it 'reports a failing testcase without a name, which cannot be matched' do
      [nil, ''].each do |name|
        result = described_class.new(
          junit_report: report({ 'spec/a_spec.rb' => [name] }),
          predicted_specs: [],
          baseline_report: report({ 'spec/a_spec.rb' => [name] }),
        ).call

        expect(result.missed_specs.to_a).to eq %w(spec/a_spec.rb)
      end
    end

    it 'lists only unpredicted failures as excluded' do
      result = described_class.new(
        junit_report: report(%w(spec/a_spec.rb)),
        predicted_specs: %w(spec/a_spec.rb),
        baseline_report: report(%w(spec/a_spec.rb)),
      ).call

      expect(result).to be_ok
      expect(result.baseline_excluded_specs).to be_empty
    end

    it 'cannot validate the audit when the baseline JUnit is invalid' do
      result = described_class.new(
        junit_report: report(%w(spec/a_spec.rb)),
        predicted_specs: [],
        baseline_report: report([], errors: ['No JUnit XML files found']),
      ).call

      expect(result).not_to be_ok
      expect(result.validation_errors).to eq ['Baseline JUnit: No JUnit XML files found']
      expect(result.summary).to include('Cannot validate audit', 'Baseline JUnit: No JUnit XML files found')
    end
  end

  describe 'ignoring specs' do
    it 'excludes unpredicted failures matching a path or a glob' do
      result = described_class.new(
        junit_report: report(%w(spec/system/checkout_spec.rb spec/system/admin/users_spec.rb spec/models/user_spec.rb)),
        predicted_specs: [],
        ignore_patterns: %w(spec/system/checkout_spec.rb spec/system/admin/**/*_spec.rb),
      ).call

      expect(result.missed_specs.to_a).to eq %w(spec/models/user_spec.rb)
      expect(result.ignored_specs).to contain_exactly('spec/system/checkout_spec.rb', 'spec/system/admin/users_spec.rb')
      expect(result.baseline_excluded_specs).to be_nil
    end

    it 'does not let a wildcard cross directories' do
      result = described_class.new(
        junit_report: report(%w(spec/system/admin/users_spec.rb)), predicted_specs: [], ignore_patterns: %w(spec/system/*_spec.rb),
      ).call

      expect(result.missed_specs.to_a).to eq %w(spec/system/admin/users_spec.rb)
    end

    it 'lists a spec excluded by the baseline only once' do
      result = described_class.new(
        junit_report: report(%w(spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb spec/d_spec.rb)),
        predicted_specs: %w(spec/d_spec.rb),
        baseline_report: report(%w(spec/a_spec.rb)),
        ignore_patterns: %w(spec/a_spec.rb spec/b_spec.rb),
      ).call

      expect(result.baseline_excluded_specs.to_a).to eq %w(spec/a_spec.rb)
      expect(result.ignored_specs.to_a).to eq %w(spec/b_spec.rb)
      expect(result.missed_specs.to_a).to eq %w(spec/c_spec.rb)
      expect(result.summary).to start_with(
        '[rails_tia] Prediction missed 1 failing specs ' \
        "(4 failing specs: 1 predicted, 1 also failed at the baseline, 1 ignored):\n  - spec/c_spec.rb",
      )
    end

    it 'shows only the exclusions in use in the summary' do
      result = described_class.new(
        junit_report: report(%w(spec/a_spec.rb spec/b_spec.rb)), predicted_specs: %w(spec/a_spec.rb),
        ignore_patterns: %w(spec/b_spec.rb),
      ).call

      expect(result.summary).to eq '[rails_tia] No missed failures (2 failing specs: 1 predicted, 1 ignored)'
    end

    it 'excludes nothing from a full run, which misses no failures' do
      result = described_class.new(
        junit_report: report(%w(spec/a_spec.rb)), predicted_specs: [], full_run: true,
        baseline_report: report(%w(spec/a_spec.rb)), ignore_patterns: %w(spec/a_spec.rb),
      ).call

      expect(result).to be_ok
      expect(result.baseline_excluded_specs).to be_empty
      expect(result.ignored_specs).to be_empty
      expect(result.summary).to eq(
        '[rails_tia] No missed failures (1 failing specs: 1 predicted, 0 also failed at the baseline, 0 ignored)',
      )
    end
  end
end
