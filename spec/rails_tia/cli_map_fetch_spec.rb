require 'rails_tia/cli'

RSpec.describe 'Spec selection after map fetch' do
  def write_map(path, time, source, run_id: nil)
    map = RailsTia::Map.new(generated_at: time, run_id: run_id)
    map.add('spec/a_spec.rb', [source])
    map.dump(path)
  end

  def select(root)
    RailsTia::Cli.start(['select', '--root', root, '--changed-files-from', File.join(root, 'changed.txt')])
  end

  around do |example|
    with_project(['spec/a_spec.rb']) do |root|
      @root = root
      # Verify fetch and select share the same configuration even with a custom map_path.
      File.write(File.join(root, '.rails_tia.yml'), "map:\n  path: cache/current.json.gz\n")
      File.write(File.join(root, 'changed.txt'), "lib/new.rb\n")
      @config = RailsTia::Configuration.load(root: root)
      example.run
    end
  end

  before do
    @adapter = instance_double(RailsTia::Ci::Base, map_download_dir: @config.map_fragment_dir)
    allow(RailsTia::Ci).to receive(:build).and_return(@adapter)
    allow_any_instance_of(RailsTia::Cli).to receive(:warn)
  end

  { 'missing' => nil, 'stale' => -10 * 86_400, 'fresh' => 0 }.each do |name, age|
    [[], ['--no-merge']].each do |options|
      it "selects a full run when map #{(['fetch'] + options).join(' ')} finds no fragments and the local map is #{name}" do
        write_map(@config.map_path, Time.now + age, 'lib/old.rb') if age
        allow(@adapter).to receive(:fetch_map_fragments).and_return([])

        expect(RailsTia::Cli.start(['map', 'fetch', '--root', @root, *options])).to eq(0)
        expect(File.exist?(@config.map_path)).to be(false)
        expect { expect(select(@root)).to eq(0) }.to output("spec\n").to_stdout
      end
    end
  end

  it 'replaces the local map with fetched fragments and uses the new dependencies for selection' do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with('RAILS_TIA_REPORT_DIR').and_return('history')
    write_map(@config.map_path, Time.now, 'lib/old.rb')
    fragment = File.join(@root, 'download/new.json.gz')
    write_map(fragment, Time.now, 'lib/new.rb', run_id: '1201')
    allow(@adapter).to receive(:fetch_map_fragments).and_return([fragment])

    expect(RailsTia::Cli.start(['map', 'fetch', '--root', @root])).to eq(0)
    map = RailsTia::Map.load(@config.map_path)
    expect(map.sources).to contain_exactly('lib/new.rb')
    expect { expect(select(@root)).to eq(0) }.to output("spec/a_spec.rb\n").to_stdout
    reports = File.join(@root, 'history')
    merged = JSON.parse(File.read(Dir.glob(File.join(reports, 'map_merge-*.json')).fetch(0)))
    selected = JSON.parse(File.read(Dir.glob(File.join(reports, 'select-*.json')).fetch(0)))
    expect(merged.fetch('map_id')).to eq(selected.fetch('map_id'))
    expect([merged, selected].map { |report| report.fetch('map_run_id') }).to eq(%w(1201 1201))
  end

  it 'preserves the local map and exits with a nonzero status when the adapter cannot fetch fragments' do
    write_map(@config.map_path, Time.now, 'lib/old.rb')
    original = File.binread(@config.map_path)
    allow(RailsTia::Ci).to receive(:build).and_return(RailsTia::Ci::Git.new(@config))
    diagnostic = nil
    allow_any_instance_of(RailsTia::Cli).to receive(:warn) { |_cli, message| diagnostic = message }

    expect(RailsTia::Cli.start(['map', 'fetch', '--root', @root])).to eq(1)
    expect(diagnostic).to include('does not support map fetching')
    expect(File.binread(@config.map_path)).to eq(original)
  end

  it 'exits with a nonzero status and empty stdout when select encounters a corrupt map' do
    FileUtils.mkdir_p(File.dirname(@config.map_path))
    File.binwrite(@config.map_path, "\x1f\x8b\x08\x00broken".b)
    diagnostic = nil
    allow_any_instance_of(RailsTia::Cli).to receive(:warn) { |_cli, message| diagnostic = message }

    expect { expect(select(@root)).to eq(1) }.to output('').to_stdout
    expect(diagnostic).to include('Invalid map file', @config.map_path)
  end

  it 'preserves the local map when a fetch succeeds with --no-merge' do
    write_map(@config.map_path, Time.now, 'lib/old.rb')
    original = File.binread(@config.map_path)
    fragment = File.join(@root, 'download/new.json.gz')
    write_map(fragment, Time.now, 'lib/new.rb')
    allow(@adapter).to receive(:fetch_map_fragments).and_return([fragment])

    expect(RailsTia::Cli.start(['map', 'fetch', '--root', @root, '--no-merge'])).to eq(0)
    expect(File.binread(@config.map_path)).to eq(original)
  end
end
