require 'rails_tia/constant_reads'

RSpec.describe RailsTia::ConstantReads do
  it 'resolves a bare inherited constant used by a method in another file' do
    Dir.mktmpdir do |root|
      app = File.join(root, 'app')
      Dir.mkdir(app)
      File.write(File.join(app, 'base.rb'), 'class Base; LIMIT = 10; end')
      File.write(File.join(app, 'child.rb'), "class Child < Base\n def limit\n LIMIT\n end\nend")
      index = described_class.new(RailsTia::Configuration.new({}, root: root))
      expect(index.sources('app/child.rb', [nil, nil, 1, nil, nil], nil)).to eq(['app/base.rb'])
    end
  end

  it 'reads definitions from the directories an app_dirs glob matches' do
    with_project(%w(packs/billing/app/models/limits.rb spec/limits_spec.rb)) do |root|
      File.write(File.join(root, 'packs/billing/app/models/limits.rb'), 'module Limits; MAX = 1; end')
      File.write(File.join(root, 'spec/limits_spec.rb'), "def read\n  Limits::MAX\nend")
      lines = [nil, 1, nil]

      default = described_class.new(RailsTia::Configuration.new({}, root: root))
      packs = described_class.new(RailsTia::Configuration.new({ 'rails' => { 'app_dirs' => ['packs/*/app'] } }, root: root))

      expect(default.sources('spec/limits_spec.rb', lines, nil)).to be_empty
      expect(packs.sources('spec/limits_spec.rb', lines, nil)).to eq(['packs/billing/app/models/limits.rb'])
    end
  end

  it 'finds reads in the support files and helpers of the root and of packs' do
    helpers = %w[spec/support/limit.rb spec/rails_helper.rb spec/spec_helper.rb test/support/limit.rb test/test_helper.rb]
    helpers += helpers.map { |path| "packs/billing/#{path}" }
    with_project(['app/limits.rb', 'packs/billing/spec/other/limit.rb', *helpers]) do |root|
      File.write(File.join(root, 'app/limits.rb'), 'module Limits; MAX = 1; end')
      (helpers + ['packs/billing/spec/other/limit.rb']).each { |path| File.write(File.join(root, path), "def read\n  Limits::MAX\nend") }

      index = described_class.new(RailsTia::Configuration.new({}, root: root))
      helpers.each { |path| expect(index.sources(path, [nil, 1, nil], nil)).to eq(['app/limits.rb']), path }
      expect(index.sources('packs/billing/spec/other/limit.rb', [nil, 1, nil], nil)).to be_empty
    end
  end

  it 'uses configured definition directories and distinguishes absolute and relative names in runnable tests' do
    Dir.mktmpdir do |root|
      sources = {
        'app/config.rb' => 'module Config; LIMIT = 1; end',
        'components/other.rb' => 'module Other; module Config; end; Config::LIMIT = 2; end',
        'vendor/bundle/config.rb' => 'Config::LIMIT = 3',
        'spec/read_spec.rb' => "def absolute\n ::Config::LIMIT\nend\nmodule Other; def relative\n Config::LIMIT\nend; end",
      }
      sources.each do |file, code|
        path = File.join(root, file)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, code)
      end
      config = RailsTia::Configuration.new({ 'rails' => { 'app_dirs' => ['components'] } }, root: root)
      index = described_class.new(config)
      absolute = [nil, 1, nil, nil, 0, nil]
      both = [nil, 1, nil, nil, 1, nil]
      expect(index.sources('spec/read_spec.rb', absolute, nil)).to eq(['app/config.rb'])
      expect(index.sources('spec/read_spec.rb', both, absolute)).to contain_exactly('components/other.rb')
    end
  end
end
