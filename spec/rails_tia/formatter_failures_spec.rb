require 'open3'
require 'rbconfig'

RSpec.describe 'Maps from runs with failures' do
  # Run spec/a_spec.rb with the given code, then spec/b_spec.rb.
  def run_formatter(code, *options, files: {})
    Dir.mktmpdir do |root|
      files = {
        **files,
        'lib/early.rb' => "module Early\n  def self.call\n    42\n  end\nend\n",
        'lib/late.rb' => "module Late\n  def self.call\n    42\n  end\nend\n",
        'spec/a_spec.rb' => "require_relative '../lib/early'\n#{code}\n",
        'spec/b_spec.rb' => "require_relative '../lib/late'\nRSpec.describe('B') { it('passes') { Late.call } }\n",
      }
      files.each do |path, body|
        FileUtils.mkdir_p(File.join(root, File.dirname(path)))
        File.write(File.join(root, path), body)
      end
      env = { 'RAILS_TIA_CONFIG' => nil, 'RAILS_TIA_FRAGMENT_PATH' => nil, 'RAILS_TIA_REPORT_DIR' => nil }
      output, = Open3.capture2e(env, RbConfig.ruby, '-I', File.expand_path('../../lib', __dir__), '-rrails_tia/boot', '-S',
                                'rspec', '--require', 'rails_tia/formatter', '--format', 'RailsTia::Formatter',
                                '--order', 'defined', *options, chdir: root)
      yield RailsTia::Map.merge_files(Dir.glob(File.join(root, 'tmp/rails_tia/fragments/*.json.gz'))), output
    end
  end

  it 'records the spec that ran the failing examples and keeps the dependencies of the others' do
    shared = { 'spec/support/shared.rb' => "RSpec.shared_examples('shared') { it('fails') { Early.call; raise 'failure' } }" }
    code = <<~RUBY
      require_relative 'support/shared'
      RSpec.describe('A') { include_examples 'shared'; it('fails too') { raise 'failure' } }
    RUBY
    run_formatter(code, files: shared) do |map, output|
      expect(output).to include('Tests failed in 1 spec, which every selection with this map will include: spec/a_spec.rb')
      expect(map).to be_complete
      expect(map.failed_specs).to contain_exactly('spec/a_spec.rb')
      expect(map.specs_for('lib/early.rb')).to contain_exactly('spec/a_spec.rb')
      expect(map.specs_for('lib/late.rb')).to contain_exactly('spec/b_spec.rb')
    end
  end

  {
    'an ordinary hook fails' => "RSpec.describe('A') { before { raise 'failure' }; it('runs') { } }",
    'before(:context) skips its group' => "RSpec.describe('A') { before(:context) { skip 'reason' }; it('runs') { } }",
    # Queue runners such as ci-queue and knapsack_pro do not announce the number of examples that a worker runs.
    'fewer examples run than RSpec announced' =>
      "RSpec.world.define_singleton_method(:example_count) { |*| 100 }; RSpec.describe('A') { it('runs') { } }",
  }.each do |situation, code|
    it "saves a complete map when #{situation}" do
      run_formatter(code) { |map, output| expect(map).to be_complete, output }
    end
  end

  {
    'RSpec stops at a failure' => ["RSpec.describe('A') { it('fails') { raise 'failure' } }", '--fail-fast'],
    'before(:context) fails for a single example' =>
      ["RSpec.describe('A') { before(:context) { raise 'failure' }; it('runs') { } }"],
    'before(:suite) fails' =>
      ["RSpec.configure { |c| c.before(:suite) { raise 'failure' } }; RSpec.describe('A') { it('runs') { } }"],
    'after(:suite) fails' =>
      ["RSpec.configure { |c| c.after(:suite) { raise 'failure' } }; RSpec.describe('A') { it('runs') { } }"],
    'a spec file fails to load' => ["raise 'failure'"],
    'an interrupt leaves examples out' =>
      ["RSpec.describe('A') { it('stops') { Process.kill(:INT, Process.pid); sleep 0.1 } }"],
    'a termination signal ends the process' =>
      ["RSpec.describe('A') { it('stops') { Process.kill(:TERM, Process.pid); sleep 1 } }"],
    'a hook exits after the last example' =>
      ["RSpec.configure { |c| c.after(:suite) { exit 0 } }; RSpec.describe('A') { it('runs') { } }"],
  }.each do |situation, (code, *options)|
    it "saves an incomplete map when #{situation}" do
      run_formatter(code, *options) do |map, output|
        expect(map).not_to be_complete, output
        expect(output).to include('saving the generated map as incomplete')
      end
    end
  end
end
