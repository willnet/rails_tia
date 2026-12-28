require 'open3'
require 'rbconfig'
require 'rails_tia/cli'

# parallel_tests numbers processes within each container, so a matrix repeats TEST_ENV_NUMBER.
# Downloading every container's fragments into one directory must not drop any of them.
RSpec.describe 'Fragments from parallel processes in several containers' do
  around do |example|
    Dir.mktmpdir do |root|
      @root = root
      FileUtils.mkdir_p(File.join(root, 'lib'))
      File.write(File.join(root, 'lib/value.rb'), "module Value\n  def self.call\n    42\n  end\nend\n")
      example.run
    end
  end

  def run_process(name, node:, process:, **overrides)
    File.write(File.join(@root, "spec/#{name}_spec.rb"), <<~RUBY)
      require_relative '../lib/value'
      RSpec.describe('#{name}') { it('works') { expect(Value.call).to eq(42) } }
    RUBY
    env = { 'CI_NODE_INDEX' => node, 'TEST_ENV_NUMBER' => process, 'RAILS_TIA_CONFIG' => nil,
            'CIRCLE_NODE_INDEX' => nil, 'CIRCLE_NODE_TOTAL' => nil,
            'RAILS_TIA_FRAGMENT_PATH' => nil, 'RAILS_TIA_REPORT_DIR' => nil, **overrides.transform_keys(&:to_s) }
    output, status = Open3.capture2e(env, RbConfig.ruby, '-I', File.expand_path('../../lib', __dir__),
                                     '-rrails_tia/boot', '-S', 'rspec', '--require', 'rails_tia/formatter',
                                     '--format', 'RailsTia::Formatter', "spec/#{name}_spec.rb", chdir: @root)
    expect(status).to be_success, output
  end

  def fragments = Dir.glob(File.join(@root, 'tmp/rails_tia/fragments/*.json.gz'))

  def merge(*options) = RailsTia::Cli.start(['map', 'merge', '--root', @root, *options])

  before { FileUtils.mkdir_p(File.join(@root, 'spec')) }

  it 'keeps a fragment from every process and merges the expected set' do
    [%w(a unit-0 1), %w(b unit-0 2), %w(c system-0 1), %w(d system-0 2)].each do |name, node, process|
      run_process(name, node: node, process: process == '1' ? '' : process)
    end

    expect(fragments.map { |path| File.basename(path) })
      .to contain_exactly(/\Amap-unit-0-1-\h{16}\.json\.gz\z/, /\Amap-unit-0-2-\h{16}\.json\.gz\z/,
                          /\Amap-system-0-1-\h{16}\.json\.gz\z/, /\Amap-system-0-2-\h{16}\.json\.gz\z/)
    expect { expect(merge('--expect-nodes', 'unit-0,system-0', '--expect-processes', '2')).to eq(0) }
      .to output(/Merged 4 fragments/).to_stderr
    map = RailsTia::Map.load(File.join(@root, 'tmp/rails_tia/map.json.gz'))
    expect(map.specs_for('lib/value.rb'))
      .to contain_exactly('spec/a_spec.rb', 'spec/b_spec.rb', 'spec/c_spec.rb', 'spec/d_spec.rb')
  end

  it 'merges the containers of a parallel CircleCI job by their index' do
    %w(a b).each_with_index do |name, index|
      run_process(name, node: nil, process: nil, CIRCLE_NODE_INDEX: index.to_s, CIRCLE_NODE_TOTAL: '2')
    end

    expect { expect(merge('--expect-nodes', '0,1')).to eq(0) }.to output(/Merged 2 fragments/).to_stderr
  end

  it 'merges the only container of a CircleCI job without naming its node' do
    run_process('a', node: nil, process: nil, CIRCLE_NODE_INDEX: '0', CIRCLE_NODE_TOTAL: '1')

    expect { expect(merge('--expect-processes', '1')).to eq(0) }.to output(/Merged 1 fragments/).to_stderr
  end

  it 'reports processes that share an identity instead of overwriting one of them' do
    run_process('a', node: nil, process: '2')
    run_process('b', node: nil, process: '2')

    expect(fragments.size).to eq(2)
    expect { expect(merge('--expect-processes', '2')).to eq(1) }
      .to output(/Duplicate map fragments from process 2/).to_stderr
  end
end
