RSpec.describe RailsTia::Fallback do
  subject(:fallback) { described_class.new(config: config, map: map) }

  let(:config) do
    RailsTia::Configuration.new({
      'map' => { 'max_age_days' => 3 },
      'full_run' => {
        'paths' => %w(Gemfile.lock config/**/* db/**/* spec/support/**/* .gitlab/ci/**/*),
        'exclude_paths' => %w(config/locales/**/*),
        'max_changed_files' => 5,
        'labels' => %w(pipeline:run-all-rspec),
        'tokens' => ['[run-all-rspec]'],
      },
    })
  end

  let(:map) { RailsTia::Map.new(generated_at: Time.now).add('spec/a_spec.rb', %w(app/x.rb)) }

  def context(**attrs)
    RailsTia::Context.new(merge_request: true, changed_files: %w(app/x.rb), **attrs)
  end

  it 'allows selective runs in a regular merge request' do
    expect(fallback.reason(context)).to be_nil
  end

  it 'requests a full run outside merge request pipelines' do
    expect(fallback.decision(context(merge_request: false))).to match(['not_merge_request', /Not a merge request pipeline/])
  end

  it 'requests a full run when the map is missing or empty' do
    [nil, RailsTia::Map.new(generated_at: Time.now)].each do |map|
      expect(described_class.new(config: config, map: map).decision(context)).to match(['missing_map', /No coverage map available/])
    end
  end

  it 'requests a full run when the map is incomplete, whatever its age' do
    [Time.now, Time.now - (10 * 24 * 60 * 60)].each do |time|
      incomplete = RailsTia::Map.new(generated_at: time).add('spec/a_spec.rb', %w(app/x.rb)).mark_incomplete!

      expect(described_class.new(config: config, map: incomplete).decision(context))
        .to match(['incomplete_map', /Coverage map is incomplete/])
    end
  end

  it 'reports a run that failed before any test as an incomplete map, not a missing one' do
    empty = RailsTia::Map.new(generated_at: Time.now).mark_incomplete!

    expect(described_class.new(config: config, map: empty).decision(context)).to match(['incomplete_map', /Coverage map is incomplete/])
  end

  it 'requests a full run when the map is stale' do
    stale = RailsTia::Map.new(generated_at: Time.now - (10 * 24 * 60 * 60)).add('spec/a_spec.rb', %w(app/x.rb))

    expect(described_class.new(config: config, map: stale).decision(context)).to match(['stale_map', /Coverage map is stale/])
  end

  it 'requests a full run when the merge request has the full-run label' do
    expect(fallback.decision(context(labels: %w(bug pipeline:run-all-rspec)))).to match(['label', /Full-run label/])
  end

  it 'requests a full run when the commit message contains the full-run marker' do
    expect(fallback.decision(context(commit_message: 'fix: handle missing input [run-all-rspec]'))).to match(['commit_message', /commit message/])
  end

  it 'requests a full run when the merge request title contains the full-run marker' do
    expect(fallback.decision(context(title: 'Draft: upgrade Rails [run-all-rspec]')))
      .to match(['title', 'Full-run token found in title: [run-all-rspec]'])
  end

  it 'checks the title after labels and before the commit message' do
    both = { title: 'Upgrade [run-all-rspec]', commit_message: 'wip [run-all-rspec]' }

    expect(fallback.decision(context(**both)).first).to eq('title')
    expect(fallback.decision(context(**both, labels: %w(pipeline:run-all-rspec))).first).to eq('label')
    expect(fallback.decision(context(title: 'Upgrade Rails', commit_message: 'wip [run-all-rspec]')).first).to eq('commit_message')
  end

  it 'requests a full run when the changed file count exceeds the threshold' do
    many = (1..6).map { |i| "app/#{i}.rb" }

    expect(fallback.decision(context(changed_files: many))).to match(['changed_file_limit', /Too many changed files/])
  end

  describe 'paths that trigger a full run' do
    {
      'Gemfile.lock' => 'coverage does not capture gem dependency changes',
      'config/initializers/foo.rb' => 'coverage excludes configuration files',
      'db/migrate/20260101_add_foo.rb' => 'coverage does not capture migrations',
      'spec/support/helper.rb' => 'every spec loads this helper',
      '.gitlab/ci/test_stage_rails.yml' => 'this file defines the CI pipeline',
    }.each do |path, why|
      it "requests a full run when #{path} changes because #{why}" do
        expect(fallback.decision(context(changed_files: [path]))).to match(['path', /Full-run path changed/])
      end
    end

    it 'matches both top-level and nested paths with the same rule' do
      expect(fallback.reason(context(changed_files: %w(config/routes.rb)))).to match(/Full-run path/)
      expect(fallback.reason(context(changed_files: %w(config/routes/api.rb)))).to match(/Full-run path/)
    end

    it 'does not request a full run for a path matched by an exclusion' do
      expect(fallback.reason(context(changed_files: %w(config/locales/ja.yml config/locales/admin/en.yml)))).to be_nil
    end

    it 'applies the other rules to changes that only touch excluded paths' do
      locales = (1..6).map { |i| "config/locales/#{i}.yml" }

      expect(fallback.decision(context(changed_files: locales)).first).to eq('changed_file_limit')
      expect(fallback.decision(context(changed_files: locales.first(1), labels: %w(pipeline:run-all-rspec))).first)
        .to eq('label')
      expect(fallback.decision(context(changed_files: locales.first(1), title: 'Fix [run-all-rspec]')).first).to eq('title')
    end

    it 'reports only the changed paths that the exclusions leave' do
      changed = %w(config/locales/ja.yml config/routes.rb)

      expect(fallback.decision(context(changed_files: changed))).to eq(['path', 'Full-run path changed: config/routes.rb'])
    end

    it 'abbreviates the reason when many files match' do
      # Raise the limit for this test so the changed-file count check does not trigger first.
      loose = RailsTia::Configuration.new({
        'full_run' => { 'paths' => %w(config/**/*), 'max_changed_files' => 100 },
      })
      changed = (1..8).map { |i| "config/#{i}.rb" }

      reason = described_class.new(config: loose, map: map).reason(context(changed_files: changed))

      expect(reason).to match(/and 3 more/)
    end
  end

  describe 'changes between the map and the base' do
    it 'applies the full-run paths to them and names them apart from the changes of the merge request' do
      inherited = context(changed_files_since_map: %w(Gemfile.lock))
      both = context(changed_files: %w(config/routes.rb), changed_files_since_map: %w(Gemfile.lock))

      expect(fallback.decision(inherited))
        .to eq(['path', 'Full-run path changed between the map commit and the base commit: Gemfile.lock'])
      expect(fallback.decision(both)).to eq(['path', 'Full-run path changed: config/routes.rb'])
    end

    it 'counts them toward the changed file limit' do
      own = (1..4).map { |i| "app/#{i}.rb" }

      expect(fallback.decision(context(changed_files: own, changed_files_since_map: %w(app/5.rb)))).to be_nil
      expect(fallback.decision(context(changed_files: own, changed_files_since_map: %w(app/5.rb app/6.rb)))).to eq(
        ['changed_file_limit', 'Too many changed files (6 > 5, including 2 between the map commit and the base commit)'],
      )
    end

    it 'requests a full run for an added file that is neither a spec nor unrelated, after the other rules' do
      loose = RailsTia::Configuration.new({ 'full_run' => { 'paths' => %w(Gemfile.lock) }, 'unrelated_paths' => %w(**/*.md) })
      fallback = described_class.new(config: loose, map: map)
      added = ->(*paths, **attrs) { context(changed_files_since_map: paths, added_files_since_map: paths, **attrs) }

      expect(fallback.decision(added.call('app/y.rb', 'docs/y.md', 'spec/y_spec.rb')))
        .to eq(['added_since_map', 'File added between the map commit and the base commit: app/y.rb'])
      expect(fallback.decision(added.call('docs/y.md', 'spec/y_spec.rb'))).to be_nil
      expect(fallback.decision(added.call('app/y.rb', 'Gemfile.lock')).first).to eq('path')
      expect(fallback.decision(added.call('app/y.rb', force_full_run: true)).first).to eq('added_since_map')
      expect(fallback.own_reason_code(added.call('app/y.rb'))).to be_nil
    end

    it 'finds no rule of its own for a merge request that runs every spec only because of them' do
      inherited = context(changed_files_since_map: %w(Gemfile.lock))

      expect(fallback.own_reason_code(inherited)).to be_nil
      expect(fallback.own_reason_code(context(changed_files: %w(db/schema.rb), changed_files_since_map: %w(Gemfile.lock))))
        .to eq('path')
      expect(fallback.own_reason_code(context(changed_files_since_map: %w(Gemfile.lock), force_full_run: true))).to be_nil
      expect(fallback.own_reason_code(context(changed_files: %w(db/schema.rb), force_full_run: true))).to eq('path')
      expect(inherited.changed_files_since_map).to eq(%w(Gemfile.lock))
    end
  end

  describe 'forcing a full run' do
    it 'returns the forced reason when no other rule matches' do
      expect(fallback.decision(context(force_full_run: true))).to match(['forced', /RAILS_TIA_FORCE_FULL_RUN/])
    end

    it 'prefers the reason from a matching rule' do
      expect(fallback.decision(context(force_full_run: true, labels: %w(pipeline:run-all-rspec))).first).to eq('label')
      expect(fallback.decision(context(force_full_run: true, changed_files: %w(Gemfile.lock))).first).to eq('path')
      expect(fallback.decision(context(force_full_run: true, merge_request: false)).first).to eq('not_merge_request')
    end

    it 'parses the environment variable value' do
      expect(described_class.forced_by_env?({})).to be(false)
      ['', '0', 'false', 'FALSE', ' 0 '].each do |value|
        expect(described_class.forced_by_env?('RAILS_TIA_FORCE_FULL_RUN' => value)).to be(false)
      end
      ['1', 'true', 'TRUE', ' true '].each do |value|
        expect(described_class.forced_by_env?('RAILS_TIA_FORCE_FULL_RUN' => value)).to be(true)
      end
    end

    it 'raises an error for unrecognized values' do
      %w(on yes 2).each do |value|
        expect { described_class.forced_by_env?('RAILS_TIA_FORCE_FULL_RUN' => value) }
          .to raise_error(described_class::InvalidForceValue, /must be 1, true, 0, or false/)
      end
    end
  end
end
