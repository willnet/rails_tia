require 'open3'
require 'rbconfig'

RSpec.describe RailsTia::Map do
  describe 'reverse lookup' do
    it 'finds the specs that executed a source file' do
      map = described_class.new
      map.add('spec/a_spec.rb', %w(app/x.rb app/y.rb))
      map.add('spec/b_spec.rb', %w(app/y.rb))

      expect(map.specs_for('app/x.rb').to_a).to eq %w(spec/a_spec.rb)
      expect(map.specs_for('app/y.rb').to_a).to match_array %w(spec/a_spec.rb spec/b_spec.rb)
    end

    it 'returns an empty result for an unknown source file' do
      expect(described_class.new.specs_for('app/unknown.rb')).to be_empty
    end

    it 'includes specs with no dependencies in the spec list' do
      map = described_class.new
      map.add('spec/empty_spec.rb', [])

      expect(map.specs).to include 'spec/empty_spec.rb'
      expect(map).not_to be_empty
    end
  end

  describe 'serialization' do
    let(:map) do
      described_class.new(generated_at: Time.utc(2026, 9, 1, 3, 0, 0), commit_sha: 'abc123', run_id: '1201').tap do |m|
        m.add('spec/a_spec.rb', %w(app/x.rb app/y.rb))
        m.add('spec/b_spec.rb', %w(app/y.rb))
      end
    end

    it 'round-trips a gzip-compressed map' do
      Dir.mktmpdir do |dir|
        path = map.dump(File.join(dir, 'map.json.gz'))
        loaded = described_class.load(path)

        expect(loaded.specs_for('app/y.rb').to_a).to match_array %w(spec/a_spec.rb spec/b_spec.rb)
        expect(loaded.generated_at).to eq Time.utc(2026, 9, 1, 3, 0, 0)
        expect(loaded.commit_sha).to eq 'abc123'
        expect(loaded.run_id).to eq '1201'
      end
    end

    it 'reads a map without a run ID' do
      expect(described_class.new.load_hash(map.to_h.except('run_id')).run_id).to be_nil
    end

    it 'round-trips the worker of a fragment and omits it from maps without one' do
      expect(map.to_h).not_to have_key('worker')
      map.worker = described_class::Worker.new('unit-0', '2')

      loaded = described_class.new.load_hash(JSON.parse(JSON.generate(map.to_h)))

      expect(map.to_h.fetch('worker')).to eq('node' => 'unit-0', 'process' => '2')
      expect(loaded.worker).to eq described_class::Worker.new('unit-0', '2')
    end

    [{ 'process' => 1 }, { 'node' => 0, 'process' => '1' }, { 'node' => 'unit-0' }, 'unit-0'].each do |worker|
      it "rejects an invalid worker #{worker.inspect}" do
        expect { described_class.new.load_hash(map.to_h.merge('worker' => worker)) }
          .to raise_error(described_class::FormatError, /invalid worker/)
      end
    end

    it 'reads an uncompressed map' do
      Dir.mktmpdir do |dir|
        path = map.dump(File.join(dir, 'map.json'))
        expect(described_class.load(path).specs_for('app/x.rb').to_a).to eq %w(spec/a_spec.rb)
      end
    end

    it 'round-trips the failed specs and whether the collection was complete' do
      loaded = described_class.new.load_hash(JSON.parse(JSON.generate(map.to_h)))
      expect(loaded).to be_complete
      expect(loaded.failed_specs).to be_empty

      map.mark_failed(%w(spec/b_spec.rb)).mark_incomplete!
      loaded = described_class.new.load_hash(JSON.parse(JSON.generate(map.to_h)))
      expect(loaded).not_to be_complete
      expect(loaded.failed_specs).to contain_exactly('spec/b_spec.rb')
      expect(loaded.generated_at).to eq Time.utc(2026, 9, 1, 3, 0, 0)
    end

    it 'reads version 1, which marked a failed run with a stale generation time' do
      old = map.to_h.except('complete', 'failed_specs').merge('format_version' => 1)
      loaded = described_class.new.load_hash(old)
      expect(loaded).to be_complete
      expect(loaded.failed_specs).to be_empty
      expect(loaded.specs).to contain_exactly('spec/a_spec.rb', 'spec/b_spec.rb')

      failed = described_class.new.load_hash(old.merge('generated_at' => '1970-01-01T00:00:00Z'))
      expect(failed.stale?(max_age_days: 3)).to be true
    end

    [
      ['complete', nil], ['complete', 'true'],
      ['failed_specs', nil], ['failed_specs', 'spec/a_spec.rb'], ['failed_specs', ['spec/unknown_spec.rb']],
    ].each do |key, value|
      it "rejects #{key} with the value #{value.inspect}" do
        expect { described_class.new.load_hash(map.to_h.merge(key => value)) }
          .to raise_error(described_class::FormatError, /#{key}/)
      end
    end

    it 'rejects files with an unsupported format_version' do
      Dir.mktmpdir do |dir|
        path = File.join(dir, 'map.json')
        File.write(path, JSON.generate(map.to_h.merge('format_version' => 999)))

        expect { described_class.load(path) }.to raise_error(described_class::FormatError, /999/)
      end
    end

    {
      'malformed JSON' => '{"format_version":',
      'truncated gzip data' => "\x1f\x8b\x08\x00broken".b,
      'an invalid generated_at timestamp' => :invalid_time,
      'a non-string generated_at value' => :numeric_time,
      'a non-string run_id value' => :numeric_run_id,
    }.each do |name, content|
      it "raises a FormatError containing the path for #{name}" do
        Dir.mktmpdir do |dir|
          path = File.join(dir, 'map.json.gz')
          content = JSON.generate(map.to_h.merge('generated_at' => 'yesterday')) if content == :invalid_time
          content = JSON.generate(map.to_h.merge('generated_at' => 0)) if content == :numeric_time
          content = JSON.generate(map.to_h.merge('run_id' => 1201)) if content == :numeric_run_id
          File.binwrite(path, content)

          expect { described_class.load(path) }.to raise_error(described_class::FormatError, /#{Regexp.escape(path)}/)
        end
      end
    end
  end

  describe '#merge!' do
    it 'merges map fragments' do
      a = described_class.new.add('spec/a_spec.rb', %w(app/x.rb))
      b = described_class.new.add('spec/b_spec.rb', %w(app/x.rb app/z.rb))

      a.merge!(b)

      expect(a.specs).to match_array %w(spec/a_spec.rb spec/b_spec.rb)
      expect(a.specs_for('app/x.rb').to_a).to match_array %w(spec/a_spec.rb spec/b_spec.rb)
      expect(a.specs_for('app/z.rb').to_a).to eq %w(spec/b_spec.rb)
    end

    it 'uses the oldest generation time to avoid overstating map freshness' do
      old = described_class.new(generated_at: Time.utc(2026, 9, 1))
      recent = described_class.new(generated_at: Time.utc(2026, 9, 5))

      expect(recent.merge!(old).generated_at).to eq Time.utc(2026, 9, 1)
    end
  end

  describe 'merging fragments from one commit' do
    def fragment(dir, name, commit_sha: 'abc123', generated_at: Time.utc(2026, 9, 5), run_id: '1201')
      described_class.new(generated_at: generated_at, commit_sha: commit_sha, run_id: run_id)
        .add("spec/#{name}_spec.rb", ["app/#{name}.rb"]).dump(File.join(dir, "#{name}.json.gz"))
    end

    it 'keeps the commit and the oldest generation time' do
      Dir.mktmpdir do |dir|
        paths = [fragment(dir, 'a'), fragment(dir, 'b', generated_at: Time.utc(2026, 9, 1)), fragment(dir, 'c', commit_sha: nil)]

        merged = described_class.merge_files(paths)

        expect(merged.commit_sha).to eq 'abc123'
        expect(merged.generated_at).to eq Time.utc(2026, 9, 1)
        expect(merged.specs).to contain_exactly('spec/a_spec.rb', 'spec/b_spec.rb', 'spec/c_spec.rb')
      end
    end

    it 'records no worker in the merged map, even for a single fragment' do
      Dir.mktmpdir do |dir|
        path = described_class.new(worker: described_class::Worker.new('0', '1'))
          .add('spec/a_spec.rb', []).dump(File.join(dir, 'a.json.gz'))

        expect(described_class.merge_files([path]).worker).to be_nil
        expect(described_class.merge_files([path]).to_h).not_to have_key('worker')
      end
    end

    it 'keeps the run ID only when every fragment has the same one' do
      Dir.mktmpdir do |dir|
        same = [fragment(dir, 'a'), fragment(dir, 'b')]
        expect(described_class.merge_files(same).run_id).to eq '1201'
        expect(described_class.merge_files(same + [fragment(dir, 'c', run_id: '1202')]).run_id).to be_nil
        expect(described_class.merge_files(same + [fragment(dir, 'd', run_id: nil)]).run_id).to be_nil
        expect(described_class.merge_files([fragment(dir, 'e', run_id: nil)] + same).run_id).to be_nil
      end
    end

    it 'is incomplete when any fragment is incomplete' do
      Dir.mktmpdir do |dir|
        incomplete = described_class.new(commit_sha: 'abc123').add('spec/b_spec.rb', ['app/b.rb']).mark_incomplete!
          .dump(File.join(dir, 'b.json.gz'))
        paths = [fragment(dir, 'a'), incomplete]

        expect(described_class.merge_files([fragment(dir, 'a')])).to be_complete
        expect([paths, paths.reverse].map { |order| described_class.merge_files(order).complete? }).to eq [false, false]
      end
    end

    it 'keeps a spec as failed when another fragment has the same spec without a failure' do
      Dir.mktmpdir do |dir|
        failed = described_class.new(commit_sha: 'abc123').add('spec/a_spec.rb', []).mark_failed(['spec/a_spec.rb'])
          .dump(File.join(dir, 'failed.json.gz'))
        paths = [fragment(dir, 'a'), failed]

        [paths, paths.reverse].each do |order|
          merged = described_class.merge_files(order)
          expect(merged.failed_specs).to contain_exactly('spec/a_spec.rb')
          expect(merged.specs_for('app/a.rb')).to contain_exactly('spec/a_spec.rb')
        end
      end
    end

    it 'rejects fragments from different commits and names the fragment' do
      Dir.mktmpdir do |dir|
        other = fragment(dir, 'b', commit_sha: 'def456')

        expect { described_class.merge_files([fragment(dir, 'a'), other]) }
          .to raise_error(described_class::FormatError, /Cannot merge #{Regexp.escape(other)}: commit_sha mismatch: abc123 and def456/)
      end
    end

    [
      ['empty spec list', true, 'current', false, /Empty map fragment/],
      ['missing timestamp', false, 'current', true, /stale map fragment/],
      ['missing commit', true, nil, true, /does not match the source commit/],
      ['wrong commit', true, 'older', true, /does not match the source commit/],
    ].each do |problem, dated, sha, has_specs, error|
      it "preserves the previous GitLab node map when a fragment has a #{problem}" do
        require 'rails_tia/cli'
        Dir.mktmpdir do |root|
          dir = File.join(root, 'fragments')
          fragment(dir, 'a', commit_sha: 'current', generated_at: Time.now)
          invalid = described_class.new(generated_at: dated ? Time.now : nil, commit_sha: sha)
          invalid.add('spec/b_spec.rb', []) if has_specs
          invalid.dump(File.join(dir, 'b.json.gz'))
          output = File.join(root, 'node-map.json.gz')
          File.write(output, 'previous map')
          allow(ENV).to receive(:[]).and_call_original
          allow(ENV).to receive(:[]).with('CI_COMMIT_SHA').and_return('current')
          allow(ENV).to receive(:[]).with('RAILS_TIA_REPORT_DIR').and_return(File.join(root, 'reports'))

          expect { expect(RailsTia::Cli.start(['map', 'merge', '--root', root, '--fragments', dir, '--output', output])).to eq(1) }
            .to output(error).to_stderr
          expect(File.read(output)).to eq('previous map')
        end
      end
    end

    it 'makes map merge fail without writing a map' do
      require 'rails_tia/cli'
      Dir.mktmpdir do |root|
        dir = File.join(root, 'fragments')
        FileUtils.mkdir_p(dir)
        fragment(dir, 'a')
        fragment(dir, 'b', commit_sha: 'def456')
        output = File.join(root, 'map.json.gz')

        expect { expect(RailsTia::Cli.start(['map', 'merge', '--root', root, '--fragments', dir, '--output', output])).to eq(1) }
          .to output(/\[rails_tia\] Cannot merge .*commit_sha mismatch/).to_stderr
        expect(File.exist?(output)).to be(false)
      end
    end
  end

  describe '#stale?' do
    it 'treats the map as stale once its maximum age has passed' do
      map = described_class.new(generated_at: Time.utc(2026, 9, 1))

      expect(map.stale?(max_age_days: 3, now: Time.utc(2026, 9, 3))).to be false
      expect(map.stale?(max_age_days: 3, now: Time.utc(2026, 9, 5))).to be true
    end

    it 'treats the map as stale when its generation time is unknown' do
      expect(described_class.new.stale?(max_age_days: 3)).to be true
    end
  end

  describe described_class::Worker do
    {
      [nil, nil] => [nil, '1'],
      ['', ''] => [nil, '1'],
      ['unit-0', ''] => %w(unit-0 1),
      ['unit-0', '1'] => %w(unit-0 1),
      %w(3 2) => %w(3 2),
    }.each do |(node, process), expected|
      it "identifies CI_NODE_INDEX=#{node.inspect} TEST_ENV_NUMBER=#{process.inspect} as #{expected.inspect}" do
        worker = described_class.current('CI_NODE_INDEX' => node, 'TEST_ENV_NUMBER' => process)

        expect(worker.to_a).to eq expected
      end
    end

    {
      { 'CIRCLE_NODE_INDEX' => '0', 'CIRCLE_NODE_TOTAL' => '2' } => '0',
      { 'CIRCLE_NODE_INDEX' => '1', 'CIRCLE_NODE_TOTAL' => '2', 'CI_NODE_INDEX' => '' } => '1',
      { 'CIRCLE_NODE_INDEX' => '0', 'CIRCLE_NODE_TOTAL' => '1' } => nil,
      { 'CIRCLE_NODE_INDEX' => '1', 'CIRCLE_NODE_TOTAL' => '2', 'CI_NODE_INDEX' => 'unit-1' } => 'unit-1',
    }.each do |env, expected|
      it "identifies the node of a CircleCI container with #{env} as #{expected.inspect}" do
        expect(described_class.current(env).node).to eq expected
      end
    end

    it 'identifies the worker when only the map is loaded' do
      output, status = Open3.capture2e({ 'CI_NODE_INDEX' => 'unit-0', 'TEST_ENV_NUMBER' => '2' }, RbConfig.ruby,
                                       '-I', File.expand_path('../../lib', __dir__), '-r', 'rails_tia/map',
                                       '-e', 'puts RailsTia::Map::Worker.current.to_a')

      expect(status).to be_success, output
      expect(output.split).to eq %w(unit-0 2)
    end
  end
end
