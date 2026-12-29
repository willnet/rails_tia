require 'rails_tia/cli'
require 'open3'
require 'zip'

RSpec.describe 'Completeness checks for GitLab map downloads' do
  around do |example|
    # CI_PIPELINE_SOURCE is unset, so examples outside merge request pipelines do not depend on where they run.
    values = { 'CI_PROJECT_ID' => '42', 'CI_PIPELINE_SOURCE' => nil }
    original = values.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    ENV.update(values)
    with_project(['spec/old_spec.rb', 'spec/new_spec.rb']) do |root|
      @root = root
      write_config
      RailsTia::Map.new(generated_at: Time.now).add('spec/old_spec.rb', ['lib/old.rb']).dump(@config.map_path)
      @original_map = File.binread(@config.map_path)
      example.run
    end
  ensure
    ENV.update(original)
  end

  before do
    @http = instance_double(RailsTia::Http)
    use_config
    pipelines(pipeline(100))
    allow_any_instance_of(RailsTia::Cli).to receive(:warn)
  end

  def write_config(extra = '')
    File.write(File.join(@root, '.rails_tia.yml'), "ci:\n  adapter: gitlab\n  gitlab:\n    map_job_name: map\n#{extra}")
    @config = RailsTia::Configuration.load(root: @root)
  end

  # Rebuild the adapter so it reads the current configuration.
  def use_config(extra = nil)
    write_config(extra) if extra
    @adapter = RailsTia::Ci::Gitlab.new(@config)
    allow(@adapter).to receive(:http).and_return(@http)
    allow(RailsTia::Ci).to receive(:build).and_return(@adapter)
  end

  def pipeline(id, status: 'success', sha: 'pipeline-sha', created_at: Time.now)
    { 'id' => id, 'status' => status, 'created_at' => created_at&.iso8601, 'sha' => sha }
  end

  def pipelines(*values)
    allow(@http).to receive(:get_json).with(a_string_including('/pipelines?')).and_return(values)
  end

  def job(id, name = 'map', status: 'success', artifacts: true, finished_at: Time.now)
    { 'id' => id, 'name' => name, 'status' => status, 'finished_at' => finished_at&.iso8601,
      'artifacts_file' => artifacts ? { 'filename' => 'artifacts.zip', 'size' => 1 } : nil }.compact
  end

  def map_json(index = 1, sha: 'pipeline-sha', time: Time.now)
    map = RailsTia::Map.new(generated_at: time, commit_sha: sha)
    map.add("spec/#{index}_spec.rb", ["lib/#{index}.rb"])
    JSON.generate(map.to_h)
  end

  def archive(entries)
    Zip::OutputStream.write_buffer do |zip|
      entries.each do |name, body|
        zip.put_next_entry("tmp/rails_tia/fragments/#{name}")
        zip.write(body)
      end
    end.string
  end

  def jobs(values = [job(1)], pipeline_id: 100)
    expect(@http).to receive(:get_json)
      .with(a_string_including("/pipelines/#{pipeline_id}/jobs?include_retried=false")).and_return(values)
  end

  def fetch
    RailsTia::Cli.start(['map', 'fetch', '--root', @root])
  end

  def fragment_files
    Dir.glob(File.join(@config.map_fragment_dir, '**', '*')).select { |path| File.file?(path) }
  end

  # Transport and API errors fail the fetch and keep the previous map.
  def expect_failure
    expect(fetch).to eq(1)
    expect(File.binread(@config.map_path)).to eq(@original_map)
    expect(fragment_files).to be_empty
  end

  # A candidate with unusable data is skipped. With no other candidate, the map is removed
  # so selection falls back to a full run.
  def expect_skipped(message = //)
    expect { expect(fetch).to eq(0) }
      .to output(a_string_including('Skipping map pipeline 100').and(a_string_matching(message))
        .and(a_string_including('No usable map in the 1 map-generation pipeline checked'))).to_stderr
    expect(File.exist?(@config.map_path)).to be(false)
    expect(fragment_files).to be_empty
  end

  it 'validates and merges all fragments from nine or more processes' do
    jobs
    entries = (1..10).to_h { |index| ["map-1-#{index}.json.gz", map_json(index)] }
    allow_download(@http, '/projects/42/jobs/1/artifacts', archive(entries))
    expect { expect(fetch).to eq(0) }.to output(/Map source pipeline: 100 /).to_stderr
    map = RailsTia::Map.load(@config.map_path)
    expect(map.specs.size).to eq(10)
    expect(map.specs_for('lib/10.rb')).to contain_exactly('spec/10_spec.rb')
    expect(map.sources).not_to include('lib/old.rb')
  end

  it 'replaces the map only after fetching artifacts from every node' do
    jobs([job(1, 'map 1/2'), job(2, 'map 2/2')])
    [1, 2].each do |index|
      allow_download(@http, "/projects/42/jobs/#{index}/artifacts", archive("map-#{index}.json.gz" => map_json(index)))
    end
    expect { expect(fetch).to eq(0) }.to output.to_stderr
    expect(RailsTia::Map.load(@config.map_path).specs).to contain_exactly('spec/1_spec.rb', 'spec/2_spec.rb')
  end

  it 'fails the fetch and preserves the existing map when downloading a node archive fails' do
    jobs([job(1, 'map 1/2'), job(2, 'map 2/2')])
    allow_download(@http, '/projects/42/jobs/1/artifacts', archive('map-1.json.gz' => map_json(1)))
    allow(@http).to receive(:download).with('/projects/42/jobs/2/artifacts', anything)
      .and_raise(RailsTia::Http::Error, 'GET failed: 503 Service Unavailable')
    expect_failure
  end

  [RailsTia::Http::NotFound, RailsTia::Http::Gone].each do |error|
    it "skips the pipeline when a node archive is missing (#{error})" do
      jobs([job(1, 'map 1/2'), job(2, 'map 2/2')])
      allow_download(@http, '/projects/42/jobs/1/artifacts', archive('map-1.json.gz' => map_json(1)))
      allow(@http).to receive(:download).with('/projects/42/jobs/2/artifacts', anything).and_raise(error, 'missing')
      expect_skipped(/Artifacts of map 2\/2 are not available/)
    end
  end

  [
    [],
    [{ 'id' => 1, 'name' => 'other-map', 'status' => 'success' }],
    [:node_one_of_two],
    [:node_one_of_two, :failed_node_two],
    [:node_one_of_two, :duplicate_node_one],
    [:named_variant],
  ].each_with_index do |values, index|
    it "skips mismatched jobs and missing, failed, or duplicate nodes (case #{index})" do
      built = values.map do |value|
        case value
        when :node_one_of_two then job(1, 'map 1/2')
        when :failed_node_two then job(2, 'map 2/2', status: 'failed')
        when :duplicate_node_one then job(2, 'map 1/2')
        when :named_variant then job(1, 'map ruby-3.3')
        else value
        end
      end
      jobs(built)
      expect(@http).not_to receive(:download)
      expect_skipped
    end
  end

  [
    -> { {} },
    -> { { 'map.json.gz' => 'broken JSON' } },
    -> { { 'map.json.gz' => JSON.generate(RailsTia::Map.new(generated_at: Time.now).to_h) } },
    -> { { 'map.json.gz' => map_json(1, sha: 'other-commit') } },
    -> { { 'map.json.gz' => map_json(1, time: Time.at(0)) } },
    -> { { 'map-1.json.gz' => map_json(1), 'map-2.json.gz' => 'broken JSON' } },
  ].each_with_index do |build_entries, index|
    it "skips empty, corrupt, stale, or wrong-commit fragments (case #{index})" do
      jobs
      entries = instance_exec(&build_entries)
      allow_download(@http, '/projects/42/jobs/1/artifacts', archive(entries))
      expect_skipped
    end
  end

  it 'skips the pipeline when the ZIP archive is corrupt' do
    jobs
    allow_download(@http, '/projects/42/jobs/1/artifacts', 'truncated ZIP')
    expect_skipped(/Invalid artifacts archive for map/)
  end

  it 'uses an older pipeline when the newest artifact ZIP is truncated' do
    pipelines(pipeline(105), pipeline(100))
    jobs([job(5)], pipeline_id: 105)
    jobs([job(1)], pipeline_id: 100)
    truncated = archive('map.json' => map_json(5)).byteslice(0...-1)
    allow_download(@http, '/projects/42/jobs/5/artifacts', truncated)
    allow_download(@http, '/projects/42/jobs/1/artifacts', archive('map.json' => map_json(1)))

    expect { expect(fetch).to eq(0) }.to output(/Skipping map pipeline 105 .*Invalid artifacts archive.*Map source pipeline: 100/m).to_stderr
    expect(RailsTia::Map.load(@config.map_path).specs).to contain_exactly('spec/1_spec.rb')
  end

  [
    { 'edges' => [[1]] },
    { 'edges' => [[-1]] },
    { 'edges' => [[nil]] },
    { 'edges' => [[0.0]] },
    { 'edges' => [0] },
    { 'edges' => [] },
    { 'edges' => nil },
    { 'sources' => ['lib/1.rb', 'lib/1.rb'], 'edges' => [[0], []] },
    { 'sources' => [nil] },
    { 'sources' => {} },
    { 'specs' => ['spec/1_spec.rb', 'spec/1_spec.rb'] },
    { 'specs' => [nil] },
    { 'specs' => {} },
  ].each do |invalid_graph|
    it "skips the invalid graph #{invalid_graph.inspect}" do
      jobs
      invalid = JSON.generate(JSON.parse(map_json).merge(invalid_graph))
      allow_download(@http, '/projects/42/jobs/1/artifacts', archive('map-1.json.gz' => map_json, 'map-2.json.gz' => invalid))
      expect_skipped(/Invalid map file/)
    end
  end

  describe 'fetching one merged map per node' do
    before { use_config("    map_artifact_path: tmp/rails_tia/node-map.json.gz\n") }

    def two_nodes
      jobs([job(1, 'map 1/2'), job(2, 'map 2/2')])
    end

    it 'requests only the configured file from each node and merges them' do
      two_nodes
      [1, 2].each do |index|
        allow_download(@http, "/projects/42/jobs/#{index}/artifacts/tmp/rails_tia/node-map.json.gz", map_json(index))
      end
      expect(@http).not_to receive(:download).with(%r{/artifacts\z}, anything)

      expect { expect(fetch).to eq(0) }.to output.to_stderr
      expect(RailsTia::Map.load(@config.map_path).specs).to contain_exactly('spec/1_spec.rb', 'spec/2_spec.rb')
    end

    it 'encodes each path segment and keeps the slashes' do
      use_config("    map_artifact_path: \"out dir/map #1.json.gz\"\n")
      jobs
      allow_download(@http, '/projects/42/jobs/1/artifacts/out%20dir/map%20%231.json.gz', map_json(1))

      expect { expect(fetch).to eq(0) }.to output.to_stderr
    end

    [RailsTia::Http::NotFound, RailsTia::Http::Gone].each do |error|
      it "skips the pipeline when one node lacks the file (#{error})" do
        two_nodes
        allow_download(@http, '/projects/42/jobs/1/artifacts/tmp/rails_tia/node-map.json.gz', map_json(1))
        allow(@http).to receive(:download).with('/projects/42/jobs/2/artifacts/tmp/rails_tia/node-map.json.gz', anything)
          .and_raise(error, 'missing')
        expect_skipped(/node-map.json.gz not found in artifacts of map 2\/2/)
      end
    end

    [
      [RailsTia::Http::Denied, 'GET denied: 403 Forbidden', /GET denied: 403 Forbidden\. If GitLab rejected CI_JOB_TOKEN/],
      [RailsTia::Http::Error, 'GET failed: 503 Service Unavailable', /GET failed: 503 Service Unavailable\z/],
    ].each do |error, detail, message|
      it "fails the fetch and preserves the existing map on #{detail}" do
        two_nodes
        allow_download(@http, '/projects/42/jobs/1/artifacts/tmp/rails_tia/node-map.json.gz', map_json(1))
        allow(@http).to receive(:download).with('/projects/42/jobs/2/artifacts/tmp/rails_tia/node-map.json.gz', anything)
          .and_raise(error, detail)
        diagnostic = nil
        allow_any_instance_of(RailsTia::Cli).to receive(:warn) { |_cli, text| diagnostic = text }
        expect_failure
        expect(diagnostic).to start_with('[rails_tia] Cannot fetch tmp/rails_tia/node-map.json.gz from artifacts of map 2/2: ')
        expect(diagnostic).to match(message)
      end
    end

    it 'skips a stale node map' do
      two_nodes
      allow_download(@http, '/projects/42/jobs/1/artifacts/tmp/rails_tia/node-map.json.gz', map_json(1))
      allow_download(@http, '/projects/42/jobs/2/artifacts/tmp/rails_tia/node-map.json.gz', map_json(2, time: Time.at(0)))
      expect_skipped(/stale/)
    end
  end

  describe 'choosing among candidate pipelines' do
    before { use_config("    map_artifact_path: tmp/rails_tia/node-map.json.gz\n") }

    def node_map(job_id, index = job_id)
      allow_download(@http, "/projects/42/jobs/#{job_id}/artifacts/tmp/rails_tia/node-map.json.gz", map_json(index))
    end

    it 'uses a canceled or failed pipeline whose map jobs all succeeded' do
      pipelines(pipeline(105, status: 'canceled'), pipeline(100))
      jobs([job(51)], pipeline_id: 105)
      node_map(51)

      expect { expect(fetch).to eq(0) }.to output(/Map source pipeline: 105 /).to_stderr
      expect(RailsTia::Map.load(@config.map_path).specs).to contain_exactly('spec/51_spec.rb')
    end

    it 'skips newer unusable pipelines and reports how many were skipped' do
      pipelines(pipeline(105, status: 'canceled'), pipeline(104, status: 'failed'), pipeline(103, status: 'canceled'))
      jobs([job(51, status: 'canceled')], pipeline_id: 105)
      jobs([job(41, artifacts: false)], pipeline_id: 104)
      jobs([job(31)], pipeline_id: 103)
      node_map(31)
      expect(@http).not_to receive(:download).with(%r{/jobs/(51|41)/}, anything)

      expect { expect(fetch).to eq(0) }.to output(
        a_string_including('Skipping map pipeline 105 (canceled): Not all map-generation jobs succeeded',
                           'Skipping map pipeline 104 (failed): Artifacts of map are not downloadable',
                           'Map source pipeline: 103', 'after skipping 2 pipelines'),
      ).to_stderr
      expect(RailsTia::Map.load(@config.map_path).specs).to contain_exactly('spec/31_spec.rb')
    end

    it 'skips a pipeline whose map job finished before the map age limit without downloading' do
      pipelines(pipeline(105), pipeline(104))
      jobs([job(51, finished_at: Time.now - (4 * 24 * 60 * 60))], pipeline_id: 105)
      jobs([job(41)], pipeline_id: 104)
      node_map(41)
      expect(@http).not_to receive(:download).with(%r{/jobs/51/}, anything)

      expect { expect(fetch).to eq(0) }.to output(/Skipping map pipeline 105 .*finished before the map age limit/).to_stderr
    end

    it 'tries an older pipeline after a newer one has a stale or wrong-commit map' do
      pipelines(pipeline(105), pipeline(104, sha: 'older-sha'))
      jobs([job(51)], pipeline_id: 105)
      jobs([job(41)], pipeline_id: 104)
      allow_download(@http, '/projects/42/jobs/51/artifacts/tmp/rails_tia/node-map.json.gz', map_json(51, sha: 'other'))
      allow_download(@http, '/projects/42/jobs/41/artifacts/tmp/rails_tia/node-map.json.gz', map_json(41, sha: 'older-sha'))

      expect { expect(fetch).to eq(0) }.to output(/does not match the source commit.*Map source pipeline: 104/m).to_stderr
    end

    it 'stops at the first transport error instead of trying older pipelines' do
      pipelines(pipeline(105), pipeline(104))
      jobs([job(51)], pipeline_id: 105)
      allow(@http).to receive(:download).and_raise(RailsTia::Http::Error, 'GET failed: Errno::ECONNRESET')
      expect(@http).not_to receive(:get_json).with(a_string_including('/pipelines/104/jobs'))

      expect_failure
    end

    it 'fails the fetch when listing jobs fails' do
      allow(@http).to receive(:get_json).with(a_string_including('/pipelines/100/jobs'))
        .and_raise(RailsTia::Http::Error, 'GET failed: 500 Internal Server Error')

      expect_failure
    end

    it 'checks at most map_pipeline_candidates pipelines' do
      use_config("    map_artifact_path: tmp/rails_tia/node-map.json.gz\n    map_pipeline_candidates: 2\n")
      expect(@http).to receive(:get_json).with(a_string_including('/pipelines?')) do |path|
        expect(path).to include('per_page=100')
        [pipeline(105), pipeline(104), pipeline(103)]
      end
      jobs([job(51, status: 'failed')], pipeline_id: 105)
      jobs([job(41, status: 'failed')], pipeline_id: 104)
      expect(@http).not_to receive(:get_json).with(a_string_including('/pipelines/103/jobs'))

      expect { expect(fetch).to eq(0) }
        .to output(/No usable map in the 2 map-generation pipelines checked/).to_stderr
      expect(File.exist?(@config.map_path)).to be(false)
    end

    it 'lists each configured source and merges the pipelines newest first' do
      use_config("    map_artifact_path: tmp/rails_tia/node-map.json.gz\n    map_pipeline_source: [push, schedule]\n")
      # Match the whole query so a status filter cannot creep back in.
      expect(@http).to receive(:get_json).with('/projects/42/pipelines?ref=master&source=push&per_page=100')
        .and_return([pipeline(104, status: 'canceled'), pipeline(102)])
      expect(@http).to receive(:get_json).with('/projects/42/pipelines?ref=master&source=schedule&per_page=100')
        .and_return([pipeline(105, status: 'failed'), pipeline(102)])
      jobs([job(51, status: 'failed')], pipeline_id: 105)
      jobs([job(41)], pipeline_id: 104)
      node_map(41)

      expect { expect(fetch).to eq(0) }.to output(/Skipping map pipeline 105.*Map source pipeline: 104/m).to_stderr
    end

    it 'counts a pipeline listed by two sources once' do
      use_config("    map_artifact_path: tmp/rails_tia/node-map.json.gz\n    map_pipeline_source: [push, schedule]\n" \
                 "    map_pipeline_candidates: 2\n")
      allow(@http).to receive(:get_json).with(a_string_including('source=push')).and_return([pipeline(105)])
      allow(@http).to receive(:get_json).with(a_string_including('source=schedule')).and_return([pipeline(105), pipeline(104)])
      expect(@http).to receive(:get_json).with(a_string_including('/pipelines/105/jobs')).once.and_return([job(51, status: 'failed')])
      jobs([job(41)], pipeline_id: 104)
      node_map(41)

      expect { expect(fetch).to eq(0) }.to output(/Map source pipeline: 104 .*after skipping 1 pipeline$/).to_stderr
    end

    it 'downloads a map when the job finish time cannot be parsed' do
      jobs([job(1).merge('finished_at' => 'not a time')])
      node_map(1)

      expect { expect(fetch).to eq(0) }.to output(/Map source pipeline: 100/).to_stderr
    end

    it 'fails the fetch when listing jobs returns 404' do
      allow(@http).to receive(:get_json).with(a_string_including('/pipelines/100/jobs'))
        .and_raise(RailsTia::Http::NotFound, 'GET failed: 404 Not Found')

      expect_failure
    end

    it 'publishes only the fragments of the pipeline it uses after a partial download' do
      pipelines(pipeline(105), pipeline(104))
      jobs([job(51, 'map 1/2'), job(52, 'map 2/2')], pipeline_id: 105)
      jobs([job(41)], pipeline_id: 104)
      node_map(51)
      allow(@http).to receive(:download).with('/projects/42/jobs/52/artifacts/tmp/rails_tia/node-map.json.gz', anything)
        .and_raise(RailsTia::Http::NotFound, 'missing')
      node_map(41)

      expect { expect(fetch).to eq(0) }.to output(/Skipping map pipeline 105.*Map source pipeline: 104/m).to_stderr
      expect(RailsTia::Map.load(@config.map_path).specs).to contain_exactly('spec/41_spec.rb')
      expect(fragment_files.map { |path| File.basename(path) }).to all(start_with('job_41_'))
    end

    it 'requires map_job_name before calling the API' do
      File.write(File.join(@root, '.rails_tia.yml'), "ci:\n  adapter: gitlab\n")
      @config = RailsTia::Configuration.load(root: @root)
      use_config
      expect(@http).not_to receive(:get_json)
      allow_any_instance_of(RailsTia::Cli).to receive(:warn).and_call_original

      expect { expect(fetch).to eq(1) }.to output(/ci.gitlab.map_job_name is required/).to_stderr
      expect(File.binread(@config.map_path)).to eq(@original_map)
    end

    it 'ignores pipelines older than the map age limit without listing their jobs' do
      pipelines(pipeline(105, created_at: Time.now - (4 * 86_400)))

      expect { expect(fetch).to eq(0) }.to output(/No map-generation pipeline found within map.max_age_days/).to_stderr
      expect(File.exist?(@config.map_path)).to be(false)
    end

    it 'tries a pipeline without a readable creation time' do
      pipelines(pipeline(105, created_at: nil))
      jobs([job(51)], pipeline_id: 105)
      node_map(51)

      expect { expect(fetch).to eq(0) }.to output(/Map source pipeline: 105/).to_stderr
    end

    describe 'in a merge request pipeline' do
      around do |example|
        original = RailsTia::Ci::Gitlab::DIFF_BASE_VARIABLES.to_h { |name| [name, ENV.fetch(name, nil)] }
        ENV.update(original.transform_values { nil })
        ENV['CI_PIPELINE_SOURCE'] = 'merge_request_event'
        git('init', '-q')
        set_base(commit_at(Time.now - 86_400))
        example.run
      ensure
        ENV.update(original)
      end

      def git(*arguments, env: {}, root: @root)
        output, status = Open3.capture2e({ 'GIT_CONFIG_GLOBAL' => File::NULL, 'GIT_CONFIG_NOSYSTEM' => '1' }.merge(env),
                                         'git', '-c', 'user.name=Test', '-c', 'user.email=test@example.com', *arguments,
                                         chdir: root)
        raise "git #{arguments.join(' ')} failed: #{output}" unless status.success?

        output.strip
      end

      def commit_at(time, root: @root)
        # An author date that differs from the committer date shows which of the two the order uses.
        dates = { 'GIT_COMMITTER_DATE' => time.iso8601, 'GIT_AUTHOR_DATE' => (time - (30 * 86_400)).iso8601 }
        git('commit', '-q', '--allow-empty', '-m', 'base', env: dates, root: root)
        @base_time = time
        git('rev-parse', 'HEAD', root: root)
      end

      def set_base(sha)
        @base = sha
        ENV['CI_MERGE_REQUEST_DIFF_BASE_SHA'] = sha
      end

      def pipeline_near_base(id, hours, sha: "sha-#{id}")
        pipeline(id, sha: sha, created_at: @base_time + (hours * 3600))
      end

      # Fail the map jobs of every pipeline and return the IDs in the order in which fetch lists their jobs.
      def tried_pipelines(output = //)
        tried = []
        allow(@http).to receive(:get_json).with(a_string_including('/jobs?')) do |path|
          tried << path[%r{/pipelines/(\d+)/jobs}, 1].to_i
          [job(1, status: 'failed')]
        end
        expect { expect(fetch).to eq(0) }.to output(output).to_stderr
        tried
      end

      it 'tries the maps of the base first, then the others by their distance from it, and the newest first in a tie' do
        pipelines(pipeline_near_base(109, 23), pipeline_near_base(108, 10, sha: @base), pipeline_near_base(107, 3),
                  pipeline_near_base(106, 2, sha: 'shared'), pipeline_near_base(105, 1, sha: @base),
                  pipeline_near_base(104, -1), pipeline_near_base(103, -2, sha: 'shared'), pipeline_near_base(102, -30))

        expect(tried_pipelines).to eq([108, 105, 104, 106, 103, 107, 109, 102])
      end

      it 'uses the nearest usable map and names its relation to the base' do
        pipelines(pipeline_near_base(109, 20, sha: 'far'), pipeline_near_base(108, 1, sha: 'near'),
                  pipeline_near_base(107, 0, sha: @base))
        jobs([job(71, status: 'canceled')], pipeline_id: 107)
        jobs([job(81)], pipeline_id: 108)
        allow_download(@http, '/projects/42/jobs/81/artifacts/tmp/rails_tia/node-map.json.gz', map_json(81, sha: 'near'))

        expect { expect(fetch).to eq(0) }.to output(
          /Map source pipeline: 108 \(.*, commit near, near the merge request base #{@base}\) after skipping 1 pipeline$/,
        ).to_stderr
        expect(RailsTia::Map.load(@config.map_path).commit_sha).to eq('near')
      end

      it 'names the base commit when its map is used' do
        pipelines(pipeline(105), pipeline_near_base(104, 1, sha: @base))
        jobs([job(41)], pipeline_id: 104)
        allow_download(@http, '/projects/42/jobs/41/artifacts/tmp/rails_tia/node-map.json.gz', map_json(41, sha: @base))

        expect { expect(fetch).to eq(0) }
          .to output(/Map source pipeline: 104 \(.*, commit #{@base}, the merge request base\)$/).to_stderr
      end

      it 'does not spend candidates on pipelines older than the map age limit' do
        set_base(commit_at(Time.now - (4 * 86_400)))
        use_config("    map_artifact_path: tmp/rails_tia/node-map.json.gz\n    map_pipeline_candidates: 2\n")
        pipelines(pipeline_near_base(109, 95), pipeline_near_base(108, 25), pipeline_near_base(107, 23),
                  pipeline_near_base(106, 1), pipeline_near_base(105, 0, sha: @base))

        expect(tried_pipelines).to eq([108, 109])
      end

      it 'applies map_pipeline_candidates after ordering the pipelines of all sources' do
        use_config("    map_pipeline_source: [push, schedule]\n    map_pipeline_candidates: 2\n")
        allow(@http).to receive(:get_json).with(a_string_including('source=push'))
          .and_return([pipeline_near_base(109, 20), pipeline_near_base(107, 9), pipeline_near_base(103, -1)])
        allow(@http).to receive(:get_json).with(a_string_including('source=schedule'))
          .and_return([pipeline_near_base(108, 10), pipeline_near_base(104, 2)])

        expect(tried_pipelines(/No usable map in the 2 map-generation pipelines checked/)).to eq([103, 104])
      end

      it 'keeps the newest first outside merge request pipelines without running Git' do
        ENV['CI_PIPELINE_SOURCE'] = 'push'
        pipelines(pipeline_near_base(107, 0, sha: @base), pipeline_near_base(109, 20), pipeline_near_base(108, 1))
        expect(Open3).not_to receive(:capture3)

        expect(tried_pipelines).to eq([109, 108, 107])
      end

      describe 'when the clone lacks the base' do
        before do
          # Git reads a directory named origin as the remote if none is configured.
          @origin = File.join(@root, 'upstream')
          FileUtils.mkdir_p(@origin)
          git('init', '-q', root: @origin)
          git('config', 'uploadpack.allowAnySHA1InWant', 'true', root: @origin)
          set_base(commit_at(Time.now - (2 * 86_400), root: @origin))
          pipelines(pipeline_near_base(109, 40), pipeline_near_base(108, 1), pipeline_near_base(107, 9, sha: @base),
                    pipeline_near_base(106, -3))
        end

        it 'fetches the base from origin to read its time' do
          git('remote', 'add', 'origin', @origin)

          expect(tried_pipelines).to eq([107, 108, 106, 109])
        end

        it 'warns and tries the newest maps after those of the base when Git cannot read the time' do
          warning = /Trying the newest map pipelines first after any of the base commit/
          expect(tried_pipelines(warning)).to eq([107, 109, 108, 106])

          FileUtils.rm_rf(File.join(@root, '.git'))
          expect(tried_pipelines(warning)).to eq([107, 109, 108, 106])

          allow(Open3).to receive(:capture3).and_raise(Errno::ENOENT, 'git')
          expect(tried_pipelines(warning)).to eq([107, 109, 108, 106])
        end
      end

      it 'does not need the base when no pipeline is listed' do
        ENV['CI_MERGE_REQUEST_DIFF_BASE_SHA'] = nil
        pipelines
        expect(Open3).not_to receive(:capture3)

        expect { expect(fetch).to eq(0) }.to output(/No map-generation pipeline found/).to_stderr
        expect(File.exist?(@config.map_path)).to be(false)
      end

      it 'fails and preserves the existing map when the pipeline does not identify the base' do
        ENV['CI_MERGE_REQUEST_DIFF_BASE_SHA'] = nil

        expect(@http).not_to receive(:download)
        expect_failure
      end

      it 'fails and preserves the existing map when listing one source fails' do
        use_config("    map_pipeline_source: [push, schedule]\n")
        allow(@http).to receive(:get_json).with(a_string_including('source=push')).and_return([pipeline(105, sha: @base)])
        allow(@http).to receive(:get_json).with(a_string_including('source=schedule'))
          .and_raise(RailsTia::Http::Error, 'GET failed: 500 Internal Server Error')

        expect_failure
      end

      it 'fails without trying the next candidate when the nearest one cannot be downloaded' do
        pipelines(pipeline_near_base(109, 20), pipeline_near_base(108, 1))
        jobs([job(81)], pipeline_id: 108)
        allow(@http).to receive(:download).and_raise(RailsTia::Http::Error, 'GET failed: Errno::ECONNRESET')
        expect(@http).not_to receive(:get_json).with(a_string_including('/pipelines/109/jobs'))

        expect_failure
      end
    end
  end
end
