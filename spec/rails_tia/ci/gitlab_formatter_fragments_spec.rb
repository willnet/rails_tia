require 'open3'
require 'rbconfig'
require 'zip'

RSpec.describe 'Fetching formatter fragments from GitLab' do
  cases = [
    ['3', '', nil], ['3', '2', nil], [nil, nil, nil], [nil, '2', nil],
    ['3', '', 'custom/output.json.gz'],
  ]

  cases.each do |node, process, custom_path|
    it "generates, fetches, and merges a fragment (node=#{node.inspect}, process=#{process.inspect}, custom=#{custom_path.inspect})" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p(File.join(root, 'lib'))
        FileUtils.mkdir_p(File.join(root, 'spec'))
        File.write(File.join(root, 'lib/value.rb'), "module Value\n  def self.call\n    42\n  end\nend\n")
        File.write(File.join(root, 'spec/a_spec.rb'), <<~RUBY)
          require_relative '../lib/value'
          RSpec.describe('value') { it('works') { expect(Value.call).to eq(42) } }
        RUBY
        lib = File.expand_path('../../../lib', __dir__)
        env = { 'CI_NODE_INDEX' => node, 'TEST_ENV_NUMBER' => process, 'RAILS_TIA_CONFIG' => nil,
                'RAILS_TIA_FRAGMENT_PATH' => custom_path && File.join(root, custom_path) }
        output, status = Open3.capture2e(env, RbConfig.ruby, '-I', lib, '-rrails_tia/boot', '-S', 'rspec',
                                       '--require', 'rails_tia/formatter', '--format', 'RailsTia::Formatter', chdir: root)
        expect(status.success?).to be(true), output
        paths = Dir.glob(File.join(root, '**/*.json.gz'))
        expect(paths.size).to eq(1)
        archive = Zip::OutputStream.write_buffer do |zip|
          paths.each do |path|
            zip.put_next_entry(path.delete_prefix("#{root}/"))
            zip.write(File.binread(path))
          end
        end.string
        config = RailsTia::Configuration.new({ 'ci' => { 'gitlab' => {
          'map_artifact_path' => custom_path || 'tmp/rails_tia/fragments' } } }, root: root)
        adapter = RailsTia::Ci::Gitlab.new(config)
        http = instance_double(RailsTia::Http)
        allow(adapter).to receive(:http).and_return(http)
        # A file path is fetched as a single file; a directory is fetched as the whole archive.
        if custom_path
          allow_download(http, "/projects/42/jobs/1/artifacts/#{custom_path}", File.binread(paths.first))
        else
          allow_download(http, '/projects/42/jobs/1/artifacts', archive)
        end
        original = ENV['CI_PROJECT_ID']
        begin
          ENV['CI_PROJECT_ID'] = '42'
          dest = File.join(root, 'download')
          FileUtils.mkdir_p(dest)
          saved = adapter.send(:download_fragments, { 'id' => 1, 'name' => 'map 3/3' }, dest)
          map = RailsTia::Map.merge_files(saved)
          expect(map.specs_for('lib/value.rb')).to contain_exactly('spec/a_spec.rb')
        ensure
          ENV['CI_PROJECT_ID'] = original
        end
      end
    end
  end
  # Configuration 1 in the README: each node merges its process fragments into one file at a fixed path.
  [false, true].each do |fail_one|
    it "fetches a per-node map merged from formatter fragments (failing example: #{fail_one})" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p(File.join(root, 'lib'))
        FileUtils.mkdir_p(File.join(root, 'spec'))
        File.write(File.join(root, 'lib/value.rb'), "module Value\n  def self.call\n    42\n  end\nend\n")
        File.write(File.join(root, 'spec/a_spec.rb'), <<~RUBY)
          require_relative '../lib/value'
          RSpec.describe('a') { it('works') { expect(Value.call).to eq(42) } }
        RUBY
        File.write(File.join(root, 'spec/b_spec.rb'), <<~RUBY)
          require_relative '../lib/value'
          RSpec.describe('b') { it('works') { expect(Value.call).to eq(#{fail_one ? 0 : 42}) } }
        RUBY
        File.write(File.join(root, '.rails_tia.yml'), <<~YAML)
          ci:
            adapter: gitlab
            gitlab:
              map_job_name: map
              map_artifact_path: tmp/rails_tia/node-map.json.gz
        YAML
        lib = File.expand_path('../../../lib', __dir__)
        # Two processes on node 3 write separate fragments for the same commit.
        [['', 'spec/a_spec.rb'], ['2', 'spec/b_spec.rb']].each do |process, spec|
          env = { 'CI_NODE_INDEX' => '3', 'TEST_ENV_NUMBER' => process, 'CI_COMMIT_SHA' => 'node-sha',
                  'RAILS_TIA_CONFIG' => nil, 'RAILS_TIA_FRAGMENT_PATH' => nil, 'RAILS_TIA_REPORT_DIR' => nil }
          Open3.capture2e(env, RbConfig.ruby, '-I', lib, '-rrails_tia/boot', '-S', 'rspec', '--require',
                          'rails_tia/formatter', '--format', 'RailsTia::Formatter', spec, chdir: root)
        end
        expect(Dir.glob(File.join(root, 'tmp/rails_tia/fragments/*.json*')).size).to eq(2)
        merge_env = { 'CI_COMMIT_SHA' => 'node-sha', 'RAILS_TIA_REPORT_DIR' => nil }
        merge_log, status = Open3.capture2e(merge_env, RbConfig.ruby, '-I', lib,
                                            File.expand_path('../../../exe/rails-tia', __dir__), 'map', 'merge',
                                            '--output', 'tmp/rails_tia/node-map.json.gz', chdir: root)
        if fail_one
          expect(status.exitstatus).to eq(1)
          expect(merge_log).to include('stale map fragment')
          expect(File.exist?(File.join(root, 'tmp/rails_tia/node-map.json.gz'))).to be(false)
          next
        end
        expect(status).to be_success, merge_log

        config = RailsTia::Configuration.load(root: root)
        adapter = RailsTia::Ci::Gitlab.new(config)
        http = instance_double(RailsTia::Http)
        allow(adapter).to receive(:http).and_return(http)
        allow(adapter).to receive(:project_id).and_return('42')
        allow(http).to receive(:get_json).with(a_string_including('/pipelines?'))
          .and_return([{ 'id' => 100, 'sha' => 'node-sha' }])
        allow(http).to receive(:get_json).with(a_string_including('/pipelines/100/jobs'))
          .and_return([{ 'id' => 7, 'name' => 'map', 'status' => 'success', 'artifacts_file' => { 'filename' => 'artifacts.zip' } }])
        allow_download(http, '/projects/42/jobs/7/artifacts/tmp/rails_tia/node-map.json.gz',
                       File.binread(File.join(root, 'tmp/rails_tia/node-map.json.gz')))
        dest = File.join(root, 'download')

        saved = nil
        expect { saved = adapter.fetch_map_fragments(dest) }.to output(/Map source pipeline: 100/).to_stderr
        map = RailsTia::Map.load(saved.fetch(0))
        expect(map.commit_sha).to eq('node-sha')
        expect(map.specs_for('lib/value.rb')).to contain_exactly('spec/a_spec.rb', 'spec/b_spec.rb')
      end
    end
  end

  ['tmp/rails_tia/fragments', 'tmp/rails_tia/fragments/**/*',
   'tmp/rails_tia/fragments/{map-3.json.gz,map-4.json}'].each do |pattern|
    it "fetches and merges only JSON fragments matching #{pattern}" do
      Dir.mktmpdir do |root|
        fragment = RailsTia::Map.new.add('spec/a_spec.rb', ['lib/a.rb']).to_h
        archive = Zip::OutputStream.write_buffer do |zip|
          %w(map-3.json.gz map-4.json map-3.json.gz.sha256 map-3.json.log report.xml).each do |name|
            zip.put_next_entry("tmp/rails_tia/fragments/#{name}")
            zip.write(name.end_with?('.json', '.json.gz') ? JSON.generate(fragment) : 'sidecar')
          end
        end.string
        config = RailsTia::Configuration.new({ 'ci' => { 'gitlab' => { 'map_artifact_path' => pattern } } }, root: root)
        adapter = RailsTia::Ci::Gitlab.new(config)
        allow(adapter).to receive(:project_id).and_return('42')
        http = instance_double(RailsTia::Http)
        allow(adapter).to receive(:http).and_return(http)
        allow_download(http, '/projects/42/jobs/1/artifacts', archive)
        saved = adapter.send(:download_fragments, { 'id' => 1, 'name' => 'map' }, root)
        expect(saved.map { |path| File.basename(path) }).to eq(%w(job_1_0_map-3.json.gz job_1_1_map-4.json))
        expect(RailsTia::Map.merge_files(saved).specs_for('lib/a.rb')).to contain_exactly('spec/a_spec.rb')
      end
    end
  end

end
