require 'rails_tia/cli'
require 'zip'

RSpec.describe 'Completeness checks for GitLab map downloads' do
  around do |example|
    original = ENV['CI_PROJECT_ID']
    ENV['CI_PROJECT_ID'] = '42'
    with_project(['spec/old_spec.rb', 'spec/new_spec.rb']) do |root|
      @root = root
      File.write(File.join(root, '.rails_tia.yml'), "ci:\n  adapter: gitlab\n  gitlab:\n    map_job_name: map\n")
      @config = RailsTia::Configuration.load(root: root)
      RailsTia::Map.new(generated_at: Time.now).add('spec/old_spec.rb', ['lib/old.rb']).dump(@config.map_path)
      @original_map = File.binread(@config.map_path)
      example.run
    end
  ensure
    ENV['CI_PROJECT_ID'] = original
  end

  before do
    @pipeline = { 'id' => 100, 'created_at' => Time.now.iso8601, 'sha' => 'pipeline-sha' }
    @http = instance_double(RailsTia::Http)
    @adapter = RailsTia::Ci::Gitlab.new(@config)
    allow(@adapter).to receive(:http).and_return(@http)
    allow(RailsTia::Ci).to receive(:build).and_return(@adapter)
    allow(@http).to receive(:get_json).with(a_string_including('/pipelines?')).and_return([@pipeline])
    allow_any_instance_of(RailsTia::Cli).to receive(:warn)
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

  def jobs(values = [{ 'id' => 1, 'name' => 'map', 'status' => 'success' }])
    expect(@http).to receive(:get_json)
      .with(a_string_including('/pipelines/100/jobs?include_retried=false')).and_return(values)
  end

  def fetch
    RailsTia::Cli.start(['map', 'fetch', '--root', @root])
  end

  def expect_failure
    expect(fetch).to eq(1)
    expect(File.binread(@config.map_path)).to eq(@original_map)
    expect(Dir.glob(File.join(@config.map_fragment_dir, '**', '*')).select { |path| File.file?(path) }).to be_empty
  end

  it 'validates and merges all fragments from nine or more processes' do
    jobs
    entries = (1..10).to_h { |index| ["map-1-#{index}.json.gz", map_json(index)] }
    allow_download(@http, '/projects/42/jobs/1/artifacts', archive(entries))
    expect(fetch).to eq(0)
    map = RailsTia::Map.load(@config.map_path)
    expect(map.specs.size).to eq(10)
    expect(map.specs_for('lib/10.rb')).to contain_exactly('spec/10_spec.rb')
    expect(map.sources).not_to include('lib/old.rb')
  end

  it 'replaces the map only after fetching artifacts from every node' do
    jobs([{ 'id' => 1, 'name' => 'map 1/2', 'status' => 'success' },
          { 'id' => 2, 'name' => 'map 2/2', 'status' => 'success' }])
    [1, 2].each do |index|
      allow_download(@http, "/projects/42/jobs/#{index}/artifacts", archive("map-#{index}.json.gz" => map_json(index)))
    end
    expect(fetch).to eq(0)
    expect(RailsTia::Map.load(@config.map_path).specs).to contain_exactly('spec/1_spec.rb', 'spec/2_spec.rb')
  end

  [RailsTia::Http::Error, RailsTia::Http::NotFound].each do |error|
    it "fails the fetch and preserves the existing map when one node raises #{error}" do
      jobs([{ 'id' => 1, 'name' => 'map 1/2', 'status' => 'success' },
            { 'id' => 2, 'name' => 'map 2/2', 'status' => 'success' }])
      allow_download(@http, '/projects/42/jobs/1/artifacts', archive('map-1.json.gz' => map_json(1)))
      allow(@http).to receive(:download).with('/projects/42/jobs/2/artifacts', anything).and_raise(error, 'timeout or missing')
      expect_failure
    end
  end

  [
    [],
    [{ 'id' => 1, 'name' => 'other-map', 'status' => 'success' }],
    [{ 'id' => 1, 'name' => 'map 1/2', 'status' => 'success' }],
    [{ 'id' => 1, 'name' => 'map 1/2', 'status' => 'success' }, { 'id' => 2, 'name' => 'map 2/2', 'status' => 'failed' }],
    [{ 'id' => 1, 'name' => 'map 1/2', 'status' => 'success' }, { 'id' => 2, 'name' => 'map 1/2', 'status' => 'success' }],
    [{ 'id' => 1, 'name' => 'map ruby-3.3', 'status' => 'success' }],
  ].each_with_index do |values, index|
    it "rejects mismatched jobs and missing, failed, or duplicate nodes (case #{index})" do
      jobs(values)
      expect(@http).not_to receive(:download)
      expect_failure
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
    it "rejects empty, corrupt, stale, or wrong-commit fragments (case #{index})" do
      jobs
      entries = instance_exec(&build_entries)
      allow_download(@http, '/projects/42/jobs/1/artifacts', archive(entries))
      expect_failure
    end
  end

  describe 'fetching one merged map per node' do
    def use_node_map(path = 'tmp/rails_tia/node-map.json.gz')
      File.write(File.join(@root, '.rails_tia.yml'),
                 "ci:\n  adapter: gitlab\n  gitlab:\n    map_job_name: map\n    map_artifact_path: #{path.inspect}\n")
      @adapter = RailsTia::Ci::Gitlab.new(RailsTia::Configuration.load(root: @root))
      allow(@adapter).to receive(:http).and_return(@http)
      allow(RailsTia::Ci).to receive(:build).and_return(@adapter)
    end

    def two_nodes
      jobs([{ 'id' => 1, 'name' => 'map 1/2', 'status' => 'success' },
            { 'id' => 2, 'name' => 'map 2/2', 'status' => 'success' }])
    end

    it 'requests only the configured file from each node and merges them' do
      use_node_map
      two_nodes
      [1, 2].each do |index|
        allow_download(@http, "/projects/42/jobs/#{index}/artifacts/tmp/rails_tia/node-map.json.gz", map_json(index))
      end
      expect(@http).not_to receive(:download).with(%r{/artifacts\z}, anything)

      expect(fetch).to eq(0)
      expect(RailsTia::Map.load(@config.map_path).specs).to contain_exactly('spec/1_spec.rb', 'spec/2_spec.rb')
    end

    it 'encodes each path segment and keeps the slashes' do
      use_node_map('out dir/map #1.json.gz')
      jobs
      allow_download(@http, '/projects/42/jobs/1/artifacts/out%20dir/map%20%231.json.gz', map_json(1))

      expect(fetch).to eq(0)
    end

    [
      [RailsTia::Http::NotFound, /node-map.json.gz not found in artifacts of map 2\/2/],
      [RailsTia::Http::Gone, /Cannot fetch tmp\/rails_tia\/node-map.json.gz from artifacts of map 2\/2/],
      [RailsTia::Http::Error, /Cannot fetch tmp\/rails_tia\/node-map.json.gz from artifacts of map 2\/2/],
    ].each do |error, message|
      it "fails the fetch and preserves the existing map when one node raises #{error}" do
        use_node_map
        two_nodes
        allow_download(@http, '/projects/42/jobs/1/artifacts/tmp/rails_tia/node-map.json.gz', map_json(1))
        allow(@http).to receive(:download).with('/projects/42/jobs/2/artifacts/tmp/rails_tia/node-map.json.gz', anything)
          .and_raise(error, 'missing')
        allow_any_instance_of(RailsTia::Cli).to receive(:warn).and_call_original
        expect { expect_failure }.to output(message).to_stderr
      end
    end

    it 'rejects a stale node map' do
      use_node_map
      two_nodes
      allow_download(@http, '/projects/42/jobs/1/artifacts/tmp/rails_tia/node-map.json.gz', map_json(1))
      allow_download(@http, '/projects/42/jobs/2/artifacts/tmp/rails_tia/node-map.json.gz', map_json(2, time: Time.at(0)))
      expect_failure
    end
  end

  it 'preserves the existing map when the ZIP archive is corrupt' do
    jobs
    allow_download(@http, '/projects/42/jobs/1/artifacts', 'truncated ZIP')
    expect_failure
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
    it "rejects the invalid graph #{invalid_graph.inspect} and preserves the existing map" do
      jobs
      invalid = JSON.generate(JSON.parse(map_json).merge(invalid_graph))
      allow_download(@http, '/projects/42/jobs/1/artifacts', archive('map-1.json.gz' => map_json, 'map-2.json.gz' => invalid))
      expect_failure
    end
  end

end
