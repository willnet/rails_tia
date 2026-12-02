require 'zip'

RSpec.describe RailsTia::Ci::Gitlab do
  subject(:adapter) { described_class.new(config) }

  let(:config) { RailsTia::Configuration.new({}) }
  let(:http) { instance_double(RailsTia::Http) }

  before { allow(adapter).to receive(:http).and_return(http) }

  # Stub the environment only within each test rather than modifying ENV.
  def with_env(vars)
    original = vars.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    vars.each { |key, value| ENV[key] = value }
    yield
  ensure
    original.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  describe '#merge_request?' do
    it 'returns true only for merge request pipelines' do
      with_env('CI_PIPELINE_SOURCE' => 'merge_request_event') { expect(adapter).to be_merge_request }
      with_env('CI_PIPELINE_SOURCE' => 'push') { expect(adapter).not_to be_merge_request }
      with_env('CI_PIPELINE_SOURCE' => nil) { expect(adapter).not_to be_merge_request }
    end
  end

  describe '#labels' do
    it 'reads comma-separated labels supplied by GitLab without an API call' do
      with_env('CI_MERGE_REQUEST_LABELS' => 'bug, pipeline:run-all-rspec ,') do
        expect(adapter.labels).to eq %w(bug pipeline:run-all-rspec)
      end
    end

    it 'returns an empty list when no labels are set' do
      with_env('CI_MERGE_REQUEST_LABELS' => nil) { expect(adapter.labels).to eq [] }
    end
  end

  describe '#changed_files' do
    let(:diffs) do
      [
        { 'new_path' => 'app/models/user.rb', 'old_path' => 'app/models/user.rb' },
        { 'new_path' => 'app/models/new.rb', 'old_path' => 'app/models/new.rb', 'new_file' => true },
        { 'new_path' => 'app/models/after.rb', 'old_path' => 'app/models/before.rb', 'renamed_file' => true },
        { 'new_path' => 'app/models/gone.rb', 'old_path' => 'app/models/gone.rb', 'deleted_file' => true },
      ]
    end

    it 'fetches the merge request diff through the API to support shallow clones' do
      with_env('CI_PROJECT_ID' => '42', 'CI_MERGE_REQUEST_IID' => '7') do
        expect(http).to receive(:get_json)
          .with(a_string_including('/projects/42/merge_requests/7/diffs'))
          .and_return(diffs)

        expect(adapter.changed_files).to contain_exactly(
          'app/models/user.rb',
          'app/models/new.rb',
          'app/models/after.rb',
          'app/models/before.rb',
          'app/models/gone.rb',
        )
      end
    end

    it 'includes dependencies of the old path when a file is renamed' do
      with_env('CI_PROJECT_ID' => '42', 'CI_MERGE_REQUEST_IID' => '7') do
        allow(http).to receive(:get_json).and_return([diffs[2]])

        expect(adapter.changed_files).to include 'app/models/before.rb'
      end
    end

    it 'skips the API request when the merge request IID is missing' do
      with_env('CI_MERGE_REQUEST_IID' => nil) do
        expect(http).not_to receive(:get_json)
        expect(adapter.changed_files).to eq []
      end
    end
  end

  describe 'fetching map fragments' do
    let(:pipeline) { { 'id' => 100, 'created_at' => '2026-09-08T00:00:00Z' } }

    before do
      allow(config).to receive(:gitlab_options).and_return(
        'map_ref' => 'master',
        'map_pipeline_source' => 'schedule',
        'map_pipeline_candidates' => 10,
        'map_job_name' => 'rails_tia_map',
        'map_artifact_path' => 'tmp/rails_tia/fragments',
      )
    end

    it 'fetches fragments from the matching job artifact archive' do
      with_env('CI_PROJECT_ID' => '42') do
        allow(http).to receive(:get_json)
          .with(a_string_including('/pipelines?ref=master')).and_return([pipeline])
        allow(http).to receive(:get_json)
          .with(a_string_including('/pipelines/100/jobs')).and_return(
            [
              { 'id' => 1, 'name' => 'rails_tia_map', 'status' => 'success', 'artifacts_file' => { 'filename' => 'artifacts.zip' } },
              { 'id' => 2, 'name' => 'rails_rubocop' },
            ],
            [],
          )

        archive = Zip::OutputStream.write_buffer do |zip|
          %w(map-3-1.json.gz map-3-2.json.gz).each do |name|
            zip.put_next_entry("tmp/rails_tia/fragments/#{name}")
            map = RailsTia::Map.new(generated_at: Time.now).add("spec/#{name}_spec.rb", ['lib/a.rb'])
            zip.write(JSON.generate(map.to_h))
          end
          zip.put_next_entry('other/report.xml')
          zip.write('<testsuite/>')
        end.string
        allow_download(http, '/projects/42/jobs/1/artifacts', archive)

        Dir.mktmpdir do |dir|
          saved = adapter.fetch_map_fragments(dir)

          expect(saved.map { |path| File.basename(path) })
            .to eq %w(job_1_0_map-3-1.json.gz job_1_1_map-3-2.json.gz)
          # Do not request artifacts for unrelated jobs.
          expect(http).not_to have_received(:download).with(a_string_including('/jobs/2/'), anything)
        end
      end
    end

    it 'encodes map_ref as a query parameter' do
      allow(config).to receive(:gitlab_options).and_return(
        config.gitlab_options.merge('map_ref' => 'release/1.0+hotfix#2'),
      )
      with_env('CI_PROJECT_ID' => '42') do
        expect(http).to receive(:get_json)
          .with(a_string_including('/pipelines?ref=release%2F1.0%2Bhotfix%232&')).and_return([])

        Dir.mktmpdir do |dir|
          expect { adapter.fetch_map_fragments(dir) }.to output.to_stderr
        end
      end
    end

    it 'returns an empty list when no map pipeline exists so selection falls back to a full run' do
      with_env('CI_PROJECT_ID' => '42') do
        allow(http).to receive(:get_json).with(a_string_including('/pipelines?')).and_return([])

        Dir.mktmpdir do |dir|
          expect { @saved = adapter.fetch_map_fragments(dir) }
            .to output(/No map-generation pipeline found/).to_stderr
          expect(@saved).to eq []
        end
      end
    end
  end
end
