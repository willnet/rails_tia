require 'open3'
require 'rbconfig'

RSpec.describe 'Rails dependency tracking when specs load Rails' do
  def run_project(enabled, active_record: true, preload: false, describe_model: false)
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, 'app/models'))
      FileUtils.mkdir_p(File.join(root, 'spec'))
      File.write(File.join(root, '.rails_tia.yml'), "rails:\n  enabled: #{enabled}\n  active_record: #{active_record}\n  object_allocations: false\n")
      File.write(File.join(root, 'app/models/user.rb'), "class User < ActiveRecord::Base\nend\n")
      File.write(File.join(root, 'spec/a_spec.rb'), <<~RUBY)
        require 'rails'
        require 'active_record'
        ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: ':memory:')
        ActiveRecord::Schema.define { create_table(:users) { |t| t.string :name } }
        require_relative '../app/models/user'
        User.create!(name: 'test')
        RSpec.describe(#{describe_model ? 'User' : "'real Rails model'"}) do
          it('loads a record') { expect(User.first.name).to eq('test') }
        end
      RUBY
      lib = File.expand_path('../../lib', __dir__)
      env = { 'RAILS_TIA_CONFIG' => nil, 'RAILS_TIA_FRAGMENT_PATH' => nil }
      command = [RbConfig.ruby, '-I', lib, '-rbundler/setup', '-rrails_tia/boot']
      command += ['-rrails', '-ractive_record'] if preload
      output, status = Open3.capture2e(env, *command, '-S', 'rspec', '--require', 'rails_tia/formatter',
                                     '--format', 'RailsTia::Formatter', chdir: root)
      expect(status.success?).to be(true), output
      map = RailsTia::Map.merge_files(Dir.glob(File.join(root, 'tmp/rails_tia/fragments/*.json.gz')))
      yield map
    end
  end

  ['auto', true, false].each do |enabled|
    it "respects rails.enabled=#{enabled} when the spec requires Rails" do
      run_project(enabled) do |map|
        expected = enabled == false ? [] : ['spec/a_spec.rb']
        expect(map.specs_for('app/models/user.rb').to_a).to eq(expected)
      end
    end
  end

  it 'omits model dependencies when ActiveRecord tracking is disabled' do
    run_project('auto', active_record: false) do |map|
      expect(map.specs_for('app/models/user.rb')).to be_empty
    end
  end

  it 'records model dependencies when Rails is already loaded' do
    run_project('auto', preload: true) do |map|
      expect(map.specs_for('app/models/user.rb')).to contain_exactly('spec/a_spec.rb')
    end
  end

  it 'merges described class and ActiveRecord dependencies without duplicate edges' do
    run_project('auto', describe_model: true) do |map|
      expect(map.specs_for('app/models/user.rb')).to contain_exactly('spec/a_spec.rb')
      serialized = map.to_h
      index = serialized.fetch('sources').index('app/models/user.rb')
      expect(serialized.fetch('edges').fetch(index)).to eq([0])
    end
  end

  it 'defers subscription until start and subscribes only once across repeated calls' do
    require 'rails_tia/formatter'
    support = instance_double(RailsTia::RailsSupport, flush: [])
    config = RailsTia::Configuration.new({ 'rails' => { 'enabled' => true, 'action_view' => false } })
    allow(RailsTia).to receive(:config).and_return(config)
    allow(RailsTia::RailsSupport).to receive(:available?).and_return(true)
    allow(Coverage).to receive(:peek_result).and_return({})
    expect(RailsTia::RailsSupport).to receive(:new).once.and_return(support)
    expect(support).to receive(:subscribe).once.and_return(support)
    formatter = RailsTia::Formatter.new(nil)
    formatter.start(nil)
    formatter.start(nil)
  end
end
