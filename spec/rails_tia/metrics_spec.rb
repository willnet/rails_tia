RSpec.describe RailsTia::Metrics do
  SPECS = %w(spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb spec/d_spec.rb).freeze

  def config_for(root)
    RailsTia::Configuration.new({ 'spec_glob' => 'spec/**/*_spec.rb' }, root: root)
  end

  def result(specs:, full_run: false, reason: nil, sources: %w(app/x.rb), prediction: nil)
    RailsTia::Predictor::Result.new(full_run: full_run, reason: reason, specs: specs, sources: sources,
                                    prediction: prediction)
  end

  it '件数ベースの削減率を出す' do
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

  it 'junit.xmlがあれば実測時間で重み付けした削減率も出す' do
    with_project(SPECS) do |root|
      durations = { 'spec/a_spec.rb' => 1.0, 'spec/b_spec.rb' => 9.0, 'spec/c_spec.rb' => 0.0, 'spec/d_spec.rb' => 0.0 }
      report = instance_double(RailsTia::JunitReport, empty?: false, durations: durations)

      metrics = described_class.new(config: config_for(root), result: result(specs: %w(spec/a_spec.rb)), junit_report: report)

      # The spec count ratio is 1/4 = 25%, while the duration ratio is 1.0/10.0 = 10%.
      expect(metrics.to_h).to include('spec_ratio' => 0.25, 'time_ratio' => 0.1)
      expect(metrics.summary).to include 'Estimated runtime 10.0%'
    end
  end

  it '全実行のときは理由を残す' do
    with_project(SPECS) do |root|
      metrics = described_class.new(
        config: config_for(root),
        result: result(specs: SPECS, full_run: true, reason: 'Gemfile.lock が変更されたため'),
      )

      expect(metrics.to_h).to include('full_run' => true, 'reason' => 'Gemfile.lock が変更されたため',
                                      'selected_spec_count' => 4, 'total_spec_count' => 4)
      expect(metrics.summary).to include 'Gemfile.lock が変更されたため'
    end
  end

  it 'ファイルに書き出せる' do
    with_project(SPECS) do |root|
      config = config_for(root)
      path = described_class.new(config: config, result: result(specs: SPECS.first(2))).write

      expect(JSON.parse(File.read(path))).to include('selected_spec_count' => 2)
    end
  end

  describe '全実行のルールを無視した予測' do
    it '予測が無ければ nil を返す' do
      with_project(SPECS) do |root|
        metrics = described_class.new(config: config_for(root), result: result(specs: SPECS, full_run: true))

        expect(metrics.prediction).to be_nil
        expect(metrics.summary(prediction: metrics.prediction)).not_to include 'Prediction'
      end
    end

    it '件数と比率を返し、全実行の件数は変えない' do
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
