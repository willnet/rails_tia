RSpec.describe RailsTia::Metrics do
  SPECS = %w(spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb spec/d_spec.rb).freeze

  def config_for(root)
    RailsTia::Configuration.new({ 'spec_glob' => 'spec/**/*_spec.rb' }, root: root)
  end

  def result(specs:, full_run: false, reason: nil, sources: %w(app/x.rb), **attributes)
    RailsTia::Predictor::Result.new(full_run: full_run, reason: reason, specs: specs, sources: sources,
                                    **attributes)
  end

  it 'reports the fraction of spec files selected' do
    with_project(SPECS) do |root|
      metrics = described_class.new(config: config_for(root), result: result(specs: SPECS.first(1)))

      expect(metrics.to_h).to include(
        'full_run' => false,
        'selected_spec_count' => 1,
        'total_spec_count' => 4,
        'spec_ratio' => 0.25,
      )
    end
  end

  it 'reports the fraction of measured runtime selected when JUnit timings are available' do
    with_project(SPECS) do |root|
      durations = { 'spec/a_spec.rb' => 1.0, 'spec/b_spec.rb' => 9.0, 'spec/c_spec.rb' => 0.0, 'spec/d_spec.rb' => 0.0 }
      report = instance_double(RailsTia::JunitReport, empty?: false, durations: durations)

      metrics = described_class.new(config: config_for(root), result: result(specs: %w(spec/a_spec.rb)), junit_report: report)

      # The spec count ratio is 1/4 = 25%, while the duration ratio is 1.0/10.0 = 10%.
      expect(metrics.to_h).to include('spec_ratio' => 0.25, 'time_ratio' => 0.1)
      expect(metrics.summary).to include 'Estimated runtime 10.0%'
    end
  end

  it 'records the reason for a full run' do
    with_project(SPECS) do |root|
      metrics = described_class.new(
        config: config_for(root),
        result: result(specs: SPECS, full_run: true, reason: 'Gemfile.lock changed'),
      )

      expect(metrics.to_h).to include('full_run' => true, 'reason' => 'Gemfile.lock changed',
                                      'selected_spec_count' => 4, 'total_spec_count' => 4)
      expect(metrics.summary).to include 'Gemfile.lock changed'
    end
  end

  it 'records the reason code and the map used for the selection' do
    with_project(SPECS) do |root|
      map = RailsTia::Map.new(generated_at: Time.new(2026, 9, 1, 12, 0, 0, '+09:00'), commit_sha: 'abc123', run_id: '1201')
      full_run = RailsTia::Predictor::Result.new(full_run: true, reason: 'Full-run label', reason_code: 'label',
                                                 specs: SPECS, sources: %w(app/x.rb))

      metrics = described_class.new(config: config_for(root), result: full_run, map: map, map_id: 'f00d')

      expect(metrics.to_h).to include('reason_code' => 'label', 'map_id' => 'f00d', 'map_commit_sha' => 'abc123',
                                      'map_generated_at' => '2026-09-01T03:00:00Z', 'map_run_id' => '1201')
    end
  end

  it 'records null map fields without a map' do
    with_project(SPECS) do |root|
      metrics = described_class.new(config: config_for(root), result: result(specs: SPECS.first(1)), map: RailsTia::Map.new)

      expect(metrics.to_h).to include('reason_code' => nil, 'map_id' => nil, 'map_commit_sha' => nil,
                                      'map_generated_at' => nil, 'map_run_id' => nil)
    end
  end

  it 'counts changed files without specs and names the first five on standard error' do
    with_project(SPECS) do |root|
      files = (1..7).map { |i| "lib/#{i}.rb" }
      metrics = described_class.new(config: config_for(root), result: result(specs: [], unmatched_files: files))

      expect(metrics.to_h).to include('unmatched_file_count' => 7)
      expect(metrics.summary.lines.last).to eq(
        '[rails_tia] No specs found for 7 changed files: lib/1.rb, lib/2.rb, lib/3.rb, lib/4.rb, lib/5.rb and 2 more',
      )
      single = described_class.new(config: config_for(root), result: result(specs: [], unmatched_files: %w(lib/1.rb)))
      expect(single.summary.lines.last).to eq('[rails_tia] No specs found for 1 changed file: lib/1.rb')
    end
  end

  it 'adds no summary line and a null count when every changed file has specs or there is no prediction' do
    with_project(SPECS) do |root|
      [[], nil].each do |files|
        metrics = described_class.new(config: config_for(root), result: result(specs: SPECS.first(1), unmatched_files: files))

        expect(metrics.to_h).to include('unmatched_file_count' => files&.size)
        expect(metrics.summary.lines.size).to eq(1)
      end
    end
  end

  {
    added_unmapped_specs: ['added_unmapped_spec_count', 'missing from the map'],
    added_failed_specs: ['added_failed_spec_count', 'that failed when the map was generated'],
  }.each do |field, (count, description)|
    it "counts specs selected only as ones #{description} and names them for a selection" do
      with_project(SPECS) do |root|
        config = config_for(root)
        added = { field => SPECS.last(2) }
        selection = described_class.new(config: config, result: result(specs: SPECS.last(3), **added))
        full_run = described_class.new(config: config, result: result(specs: SPECS, full_run: true, **added))
        unavailable = described_class.new(config: config, result: result(specs: SPECS, full_run: true))

        expect(selection.to_h).to include(count => 2)
        expect(selection.summary.lines.last)
          .to eq("[rails_tia] Selected 2 specs #{description}: spec/c_spec.rb, spec/d_spec.rb")
        expect(full_run.to_h).to include(count => 2)
        expect(full_run.summary).not_to include(description)
        expect(unavailable.to_h).to include(count => nil)
      end
    end
  end

  it 'lists discovered specs missing from the map, leaving out changed specs' do
    with_project(SPECS) do |root|
      map = RailsTia::Map.new(generated_at: Time.now).add('spec/a_spec.rb', %w(app/x.rb)).add('spec/b_spec.rb', [])
      changed = result(specs: %w(spec/a_spec.rb spec/d_spec.rb), sources: %w(app/x.rb spec/d_spec.rb))

      metrics = described_class.new(config: config_for(root), result: changed, map: map)

      expect(metrics.unmapped_specs).to eq %w(spec/c_spec.rb)
      expect(metrics.to_h).to include('unmapped_spec_count' => 1)
    end
  end

  it 'counts the changes since the map apart from those of the merge request' do
    with_project(SPECS) do |root|
      map = RailsTia::Map.new(generated_at: Time.now).add('spec/a_spec.rb', %w(app/x.rb)).add('spec/b_spec.rb', [])
      attributes = { specs: SPECS, full_run: true, reason_code: 'path', own_reason_code: nil }
      compared = described_class.new(config: config_for(root), map: map, result: result(
        **attributes, sources_since_map: %w(Gemfile.lock spec/c_spec.rb),
      ))
      not_compared = described_class.new(config: config_for(root), map: map, result: result(**attributes))

      expect(compared.to_h).to include('reason_code' => 'path', 'own_reason_code' => nil,
                                       'changed_file_count' => 1, 'changed_file_since_map_count' => 2)
      expect(compared.unmapped_specs).to eq %w(spec/d_spec.rb)
      expect(not_compared.to_h).to include('changed_file_count' => 1, 'changed_file_since_map_count' => nil)
    end
  end

  it 'lists missing specs for a full run, including one caused by a stale map' do
    with_project(SPECS) do |root|
      stale = RailsTia::Map.new(generated_at: Time.now - (30 * 86_400)).add('spec/a_spec.rb', %w(app/x.rb))
      full_run = RailsTia::Predictor::Result.new(full_run: true, reason: 'Coverage map is stale', reason_code: 'stale_map',
                                                 specs: SPECS, sources: %w(app/x.rb))

      metrics = described_class.new(config: config_for(root), result: full_run, map: stale)

      expect(metrics.unmapped_specs).to eq %w(spec/b_spec.rb spec/c_spec.rb spec/d_spec.rb)
    end
  end

  it 'leaves the missing specs null without a map' do
    with_project(SPECS) do |root|
      [nil, RailsTia::Map.new(generated_at: Time.now)].each do |map|
        metrics = described_class.new(config: config_for(root), result: result(specs: SPECS), map: map)

        expect(metrics.unmapped_specs).to be_nil
        expect(metrics.to_h).to include('unmapped_spec_count' => nil)
      end
    end
  end

  it 'writes metrics to a file' do
    with_project(SPECS) do |root|
      config = config_for(root)
      path = described_class.new(config: config, result: result(specs: SPECS.first(2))).write

      expect(JSON.parse(File.read(path))).to include('selected_spec_count' => 2)
    end
  end

  describe 'predictions without full-run rules' do
    it 'returns nil when no prediction is available' do
      with_project(SPECS) do |root|
        metrics = described_class.new(config: config_for(root), result: result(specs: SPECS, full_run: true))

        expect(metrics.prediction).to be_nil
        expect(metrics.summary(prediction: metrics.prediction)).not_to include 'Prediction'
      end
    end

    it 'reports predicted counts and ratios while preserving the full-run totals' do
      with_project(SPECS) do |root|
        durations = { 'spec/a_spec.rb' => 1.0, 'spec/b_spec.rb' => 9.0, 'spec/c_spec.rb' => 0.0, 'spec/d_spec.rb' => 0.0 }
        report = instance_double(RailsTia::JunitReport, empty?: false, durations: durations)
        metrics = described_class.new(
          config: config_for(root), junit_report: report,
          result: result(specs: SPECS, full_run: true, reason: 'Full-run path changed', prediction: %w(spec/a_spec.rb)),
        )

        expect(metrics.prediction).to eq(
          'specs' => %w(spec/a_spec.rb), 'spec_count' => 1, 'spec_ratio' => 0.25, 'time_ratio' => 0.1,
        )
        expect(metrics.to_h).to include('selected_spec_count' => 4, 'spec_ratio' => 1.0, 'time_ratio' => 1.0)
        expect(metrics.to_h).not_to have_key('prediction')
        expect(metrics.summary(prediction: metrics.prediction))
          .to include('Full run: Full-run path changed', 'Prediction without full-run rules: 1 / 4 (25.0%)')
      end
    end
  end
end
