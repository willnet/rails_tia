RSpec.describe RailsTia::Predictor do
  # Create real files in a temporary directory because prediction checks file existence.
  PROJECT_FILES = %w(
    spec/models/user_spec.rb
    spec/models/v2/sell_case_spec.rb
    spec/jobs/import_job_spec.rb
    spec/requests/api/v2/users_request_spec.rb
    spec/requests/sell_cases_request_spec.rb
  ).freeze

  def build(root, map, overrides = {})
    config = RailsTia::Configuration.new({
      'full_run' => {
        'paths' => %w(Gemfile.lock config/**/*),
        'max_changed_files' => 100,
      },
      'static_mapping' => [
        { 'source' => 'app/(models|jobs)/(.+)\.rb', 'test' => 'spec/%s/%s_spec.rb' },
        { 'source' => 'app/views/([^/]+)/.+', 'test' => 'spec/requests/%s_request_spec.rb' },
      ],
    }.merge(overrides), root: root)
    described_class.new(config: config, map: map)
  end

  def context(changed_files, **attrs)
    RailsTia::Context.new(merge_request: true, changed_files: changed_files, **attrs)
  end

  def fresh_map(specs: PROJECT_FILES)
    specs.reduce(RailsTia::Map.new(generated_at: Time.now)) { |map, spec| map.add(spec, []) }
  end

  it 'selects specs by looking up changed sources in the coverage map' do
    with_project(PROJECT_FILES) do |root|
      map = fresh_map
        .add('spec/requests/api/v2/users_request_spec.rb', %w(app/models/user.rb))
        .add('spec/models/user_spec.rb', %w(app/models/user.rb))
        .add('spec/jobs/import_job_spec.rb', %w(app/jobs/import_job.rb))

      result = build(root, map).call(context(%w(app/models/user.rb)))

      expect(result).not_to be_full_run
      expect(result.specs).to eq %w(spec/models/user_spec.rb spec/requests/api/v2/users_request_spec.rb)
    end
  end

  it 'uses static mappings for new files missing from the map' do
    with_project(PROJECT_FILES) do |root|
      map = fresh_map.add('spec/models/user_spec.rb', %w(app/models/user.rb))

      result = build(root, map).call(context(%w(app/models/v2/sell_case.rb)))

      expect(result.specs).to eq %w(spec/models/v2/sell_case_spec.rb)
    end
  end

  it 'uses static mappings for views missing from coverage' do
    with_project(PROJECT_FILES) do |root|
      map = fresh_map.add('spec/models/user_spec.rb', %w(app/models/user.rb))

      result = build(root, map).call(context(%w(app/views/sell_cases/index.html.haml)))

      expect(result.specs).to eq %w(spec/requests/sell_cases_request_spec.rb)
    end
  end

  it 'always selects changed spec files' do
    with_project(PROJECT_FILES) do |root|
      map = fresh_map.add('spec/models/user_spec.rb', %w(app/models/user.rb))

      result = build(root, map).call(context(%w(spec/jobs/import_job_spec.rb)))

      expect(result.specs).to eq %w(spec/jobs/import_job_spec.rb)
    end
  end

  it 'combines specs from the coverage map, static mappings, and changed spec files' do
    with_project(PROJECT_FILES) do |root|
      map = fresh_map.add('spec/requests/api/v2/users_request_spec.rb', %w(app/models/user.rb))

      result = build(root, map).call(
        context(%w(app/models/user.rb app/jobs/import_job.rb spec/models/v2/sell_case_spec.rb)),
      )

      expect(result.specs).to eq %w(
        spec/jobs/import_job_spec.rb
        spec/models/user_spec.rb
        spec/models/v2/sell_case_spec.rb
        spec/requests/api/v2/users_request_spec.rb
      )
    end
  end

  it 'excludes deleted spec files so RSpec receives only existing paths' do
    with_project(PROJECT_FILES) do |root|
      # Use a path not covered by static mappings to test only candidates from the coverage map.
      map = fresh_map.add('spec/models/deleted_spec.rb', %w(app/lib/foo.rb))

      result = build(root, map).call(context(%w(app/lib/foo.rb)))

      expect(result.specs).to be_empty
    end
  end

  it 'checks shared candidates once and counts only existing matches for each changed path' do
    with_project(PROJECT_FILES) do |root|
      changed = %w(app/models/user.rb app/lib/shared.rb spec/models/user_spec.rb app/models/deleted.rb)
      present = 'spec/models/user_spec.rb'
      deleted = 'spec/models/deleted_spec.rb'
      map = fresh_map.add(present, changed.first(2)).add(deleted, changed)
      predictor = build(root, map)
      [present, deleted].each do |spec|
        expect(File).to receive(:exist?).with(File.join(root, spec)).once.and_call_original
      end
      result = predictor.call(context(changed), trace: true)

      expect(result.specs).to eq([present])
      expect(result.matches).to eq(
        changed[0] => { mapped_specs: 1, static_specs: 1, changed_spec: false },
        changed[1] => { mapped_specs: 1, static_specs: 0, changed_spec: false },
        changed[2] => { mapped_specs: 0, static_specs: 0, changed_spec: true },
        changed[3] => { mapped_specs: 0, static_specs: 0, changed_spec: false },
      )
    end
  end

  it 'returns an empty selection when no specs are affected so the job can exit early' do
    with_project(PROJECT_FILES) do |root|
      result = build(root, fresh_map.add('spec/models/user_spec.rb', %w(app/models/user.rb)))
        .call(context(%w(README.md)))

      expect(result).not_to be_full_run
      expect(result.specs).to be_empty
    end
  end

  describe 'specs that failed when the map was generated' do
    def map_with_failures
      fresh_map.add('spec/models/user_spec.rb', %w(app/models/user.rb))
        .mark_failed(%w(spec/models/user_spec.rb spec/jobs/import_job_spec.rb spec/deleted_spec.rb))
    end

    it 'selects those that still exist for every change and reports those that nothing else selects' do
      with_project(PROJECT_FILES) do |root|
        unrelated = build(root, map_with_failures).call(context(%w(README.md)))
        related = build(root, map_with_failures).call(context(%w(app/models/user.rb)))

        failed = %w(spec/jobs/import_job_spec.rb spec/models/user_spec.rb)
        expect(unrelated).not_to be_full_run
        expect(unrelated.specs).to eq failed
        expect(unrelated.added_failed_specs).to eq failed
        expect(unrelated.unmatched_files).to eq %w(README.md)
        expect(related.specs).to eq failed
        expect(related.added_failed_specs).to eq %w(spec/jobs/import_job_spec.rb)
      end
    end

    it 'includes them in the prediction for a full run' do
      with_project(PROJECT_FILES) do |root|
        forced = build(root, map_with_failures).call(context(%w(README.md), force_full_run: true))

        expect(forced.prediction).to eq %w(spec/jobs/import_job_spec.rb spec/models/user_spec.rb)
        expect(forced.added_failed_specs).to eq forced.prediction
      end
    end
  end

  describe 'specs missing from the map' do
    def partial_map
      fresh_map(specs: %w(spec/models/user_spec.rb spec/requests/api/v2/users_request_spec.rb))
        .add('spec/models/user_spec.rb', %w(app/models/user.rb))
    end

    it 'selects them for every change and reports those that nothing else selects' do
      with_project(PROJECT_FILES) do |root|
        unrelated = build(root, partial_map).call(context(%w(README.md)))
        related = build(root, partial_map).call(
          context(%w(app/models/user.rb app/jobs/import_job.rb spec/models/v2/sell_case_spec.rb)),
        )

        missing = %w(spec/jobs/import_job_spec.rb spec/models/v2/sell_case_spec.rb spec/requests/sell_cases_request_spec.rb)
        expect(unrelated).not_to be_full_run
        expect(unrelated.specs).to eq missing
        expect(unrelated.added_unmapped_specs).to eq missing
        expect(unrelated.unmatched_files).to eq %w(README.md)
        expect(related.specs).to eq (missing + %w(spec/models/user_spec.rb)).sort
        expect(related.added_unmapped_specs).to eq %w(spec/requests/sell_cases_request_spec.rb)
      end
    end

    it 'includes them in the prediction for a full run' do
      with_project(PROJECT_FILES) do |root|
        predictor = build(root, partial_map)
        selective = predictor.call(context(%w(app/models/user.rb)))
        forced = predictor.call(context(%w(app/models/user.rb), force_full_run: true))

        expect(forced.prediction).to eq selective.specs
        expect(forced.added_unmapped_specs).to eq selective.added_unmapped_specs
      end
    end

    it 'leaves them to the other rules when select_unmapped_specs is false' do
      with_project(PROJECT_FILES) do |root|
        predictor = build(root, partial_map, 'select_unmapped_specs' => false)

        result = predictor.call(context(%w(app/models/user.rb app/jobs/import_job.rb)))
        expect(result.specs).to eq %w(spec/jobs/import_job_spec.rb spec/models/user_spec.rb)
        expect(result.added_unmapped_specs).to be_empty
        expect(predictor.call(context(%w(README.md))).specs).to be_empty
      end
    end
  end

  describe 'changed files without specs' do
    it 'selects every shared glob match and reports missing targets with or without tracing' do
      with_project(PROJECT_FILES) do |root|
        changed = %w(app/a.js app/b.js lib/old.rb)
        missing = 'spec/deleted_spec.rb'
        map = fresh_map.add(missing, changed)
        rules = [{ 'source' => 'app/.+', 'test_glob' => 'spec/models/**/*_spec.rb' }]
        predictor = build(root, map, 'static_mapping' => rules)
        expected = %w(spec/models/user_spec.rb spec/models/v2/sell_case_spec.rb)

        (expected + [missing]).each do |spec|
          expect(File).to receive(:exist?).with(File.join(root, spec)).twice.and_call_original
        end
        plain = predictor.call(context(changed))
        traced = predictor.call(context(changed), trace: true)

        expect(plain.matches).to be_nil
        expect(plain.specs).to eq(expected)
        expect(plain.unmatched_files).to eq %w(lib/old.rb)
        expect(traced.specs).to eq(plain.specs)
        expect(traced.unmatched_files).to eq(plain.unmatched_files)
        expect(traced.matches.transform_values { |counts| counts[:static_specs] })
          .to eq('app/a.js' => 2, 'app/b.js' => 2, 'lib/old.rb' => 0)
      end
    end

    it 'lists changed files for which the prediction found no spec' do
      with_project(PROJECT_FILES) do |root|
        map = fresh_map.add('spec/models/user_spec.rb', %w(app/models/user.rb))
          .add('spec/lib/removed_spec.rb', %w(lib/legacy.rb))
        changed = %w(
          app/models/user.rb app/models/v2/sell_case.rb app/models/new_thing.rb app/views/users/index.html.erb
          lib/legacy.rb lib/tasks/cleanup.rake lib/tasks/cleanup.rake spec/jobs/import_job_spec.rb
          spec/models/removed_spec.rb
        )

        result = build(root, map).call(context(changed))

        # The map and the static mappings point these files only at specs that do not exist.
        expect(result.unmatched_files).to eq %w(
          app/models/new_thing.rb app/views/users/index.html.erb lib/legacy.rb lib/tasks/cleanup.rake
        )
      end
    end

    it 'leaves paths matching unrelated_paths out of the list without changing the selection or full-run rules' do
      with_project(PROJECT_FILES) do |root|
        map = fresh_map.add('spec/models/user_spec.rb', %w(app/models/user.rb))
        changed = %w(README.md docs/setup.md app/README.md app/models/user.rb lib/tasks/cleanup.rake)

        plain = build(root, map).call(context(changed))
        filtered = build(root, map, 'unrelated_paths' => %w(**/*.md)).call(context(changed))

        expect(plain.unmatched_files).to eq %w(README.md app/README.md docs/setup.md lib/tasks/cleanup.rake)
        expect(filtered.unmatched_files).to eq %w(lib/tasks/cleanup.rake)
        expect(filtered.specs).to eq plain.specs

        unrelated = { 'unrelated_paths' => %w(config/**/* **/*.md) }
        expect(build(root, map, unrelated).call(context(%w(config/routes.rb))).reason_code).to eq 'path'
        limited = unrelated.merge('full_run' => { 'max_changed_files' => 1 })
        expect(build(root, map, limited).call(context(%w(README.md docs/setup.md))).reason_code).to eq 'changed_file_limit'
      end
    end

    it 'lists them for a full run with a prediction, leaving out full-run paths' do
      with_project(PROJECT_FILES) do |root|
        map = fresh_map.add('spec/models/user_spec.rb', %w(app/models/user.rb))
        predictor = build(root, map)

        expect(predictor.call(context(%w(Gemfile.lock lib/a.rb app/models/user.rb))).unmatched_files).to eq %w(lib/a.rb)
        expect(predictor.call(context(%w(lib/a.rb), force_full_run: true)).unmatched_files).to eq %w(lib/a.rb)
      end
    end
  end

  describe 'changes between the map and the base' do
    it 'selects their specs and reports only the merge request files as unmatched' do
      with_project(PROJECT_FILES) do |root|
        map = fresh_map.add('spec/models/user_spec.rb', %w(app/models/user.rb))
          .add('spec/jobs/import_job_spec.rb', %w(app/jobs/import_job.rb))
        changes = context(%w(app/jobs/import_job.rb lib/own.rb), changed_files_since_map: %w(app/models/user.rb lib/base.rb))

        result = build(root, map).call(changes, trace: true)

        expect(result).not_to be_full_run
        expect(result.specs).to eq %w(spec/jobs/import_job_spec.rb spec/models/user_spec.rb)
        expect(result.sources).to eq %w(app/jobs/import_job.rb lib/own.rb)
        expect(result.sources_since_map).to eq %w(app/models/user.rb lib/base.rb)
        expect(result.unmatched_files).to eq %w(lib/own.rb)
        expect(result.matches.keys).to match_array(result.sources + result.sources_since_map)
      end
    end

    it 'keeps the prediction for a full run that only they trigger' do
      with_project(PROJECT_FILES) do |root|
        map = fresh_map.add('spec/models/user_spec.rb', %w(app/models/user.rb))
        predictor = build(root, map)

        inherited = predictor.call(context(%w(app/models/user.rb), changed_files_since_map: %w(Gemfile.lock)))
        own = predictor.call(context(%w(Gemfile.lock)))

        expect(inherited).to be_full_run
        expect(inherited).to have_attributes(reason_code: 'path', own_reason_code: nil,
                                             prediction: %w(spec/models/user_spec.rb))
        expect(own).to have_attributes(reason_code: 'path', own_reason_code: 'path')
      end
    end

    it 'records no prediction for a full run whose comparison with the map failed' do
      with_project(PROJECT_FILES) do |root|
        map = fresh_map.add('spec/models/user_spec.rb', %w(app/models/user.rb))
        failed = context(%w(app/models/user.rb), force_full_run: true, map_comparison_error: 'fetch failed')

        result = nil
        expect { result = build(root, map).call(failed, trace: true) }
          .to output("[rails_tia] Cannot compute the prediction for a full run: fetch failed\n").to_stderr

        expect(result).to be_full_run
        expect(result).to have_attributes(prediction: nil, matches: nil, unmatched_files: nil,
                                          prediction_error: 'fetch failed')
      end
    end
  end

  describe 'when a full run is required' do
    it 'returns the reason and the list of all specs' do
      with_project(PROJECT_FILES) do |root|
        map = fresh_map.add('spec/models/user_spec.rb', %w(app/models/user.rb))

        result = build(root, map).call(context(%w(Gemfile.lock)))

        expect(result).to be_full_run
        expect(result.reason).to match(/Full-run path changed/)
        expect(result.specs).to match_array PROJECT_FILES
      end
    end

    it 'also returns a prediction without full-run rules when the map is usable' do
      with_project(PROJECT_FILES) do |root|
        map = fresh_map.add('spec/models/user_spec.rb', %w(app/models/user.rb))

        result = build(root, map).call(context(%w(config/locales/ja.yml app/models/user.rb)), trace: true)

        expect(result).to be_full_run
        expect(result.reason_code).to eq 'path'
        expect(result).not_to be_forced
        expect(result.specs).to match_array PROJECT_FILES
        expect(result.prediction).to eq %w(spec/models/user_spec.rb)
        expect(result.matches.fetch('app/models/user.rb')).to include(mapped_specs: 1)
        expect(result.prediction_error).to be_nil
      end
    end

    it 'returns the same prediction as a selective run when a full run is forced' do
      with_project(PROJECT_FILES) do |root|
        map = fresh_map.add('spec/models/user_spec.rb', %w(app/models/user.rb))
        predictor = build(root, map)

        selective = predictor.call(context(%w(app/models/user.rb)))
        forced = predictor.call(context(%w(app/models/user.rb), force_full_run: true))

        expect(forced).to be_full_run
        expect(forced).to be_forced
        expect(forced.reason_code).to eq 'forced'
        expect(forced.prediction).to eq selective.specs
        expect(selective.prediction).to eq selective.specs
      end
    end

    it 'omits the prediction outside merge requests or when the map is missing, incomplete, or stale' do
      with_project(PROJECT_FILES) do |root|
        stale = RailsTia::Map.new(generated_at: Time.now - (30 * 24 * 60 * 60))
          .add('spec/models/user_spec.rb', %w(app/models/user.rb))
        changed = %w(app/models/user.rb)

        results = {
          'not_merge_request' => build(root, fresh_map.add('spec/models/user_spec.rb', changed))
            .call(context(changed, merge_request: false)),
          'missing_map' => build(root, fresh_map(specs: [])).call(context(changed)),
          'incomplete_map' => build(root, fresh_map.mark_incomplete!).call(context(changed, force_full_run: true)),
          'stale_map' => build(root, stale).call(context(changed, force_full_run: true)),
        }

        results.each do |reason_code, result|
          expect(result.reason_code).to eq reason_code
          expect(result.prediction).to be_nil
          expect(result.matches).to be_nil
          expect(result.unmatched_files).to be_nil
          expect(result.added_unmapped_specs).to be_nil
          expect(result.added_failed_specs).to be_nil
        end
      end
    end

    it 'records prediction errors and proceeds with the full run' do
      with_project(PROJECT_FILES) do |root|
        map = fresh_map.add('spec/models/user_spec.rb', %w(app/models/user.rb))
        predictor = build(root, map, 'static_mapping' => [{ 'source' => '(', 'test' => 'spec/models/user_spec.rb' }])

        result = nil
        expect { result = predictor.call(context(%w(app/models/user.rb), force_full_run: true)) }
          .to output(/Cannot compute the prediction for a full run/).to_stderr
        expect(result).to be_full_run
        expect(result.specs).to match_array PROJECT_FILES
        expect(result.prediction).to be_nil
        expect(result.unmatched_files).to be_nil
        expect(result.prediction_error).to start_with('RegexpError:')

        expect { predictor.call(context(%w(app/models/user.rb))) }.to raise_error(RegexpError)
      end
    end

    it 'requests a full run when the map is stale' do
      with_project(PROJECT_FILES) do |root|
        stale = RailsTia::Map.new(generated_at: Time.now - (30 * 24 * 60 * 60))
          .add('spec/models/user_spec.rb', %w(app/models/user.rb))

        result = build(root, stale).call(context(%w(app/models/user.rb)))

        expect(result).to be_full_run
        expect(result.reason).to match(/stale/)
      end
    end
  end
end
