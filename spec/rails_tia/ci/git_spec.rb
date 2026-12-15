require 'open3'
require 'rbconfig'
require 'rails_tia/cli'

RSpec.describe RailsTia::Ci::Git do
  def git(root, *args)
    output, status = Open3.capture2e('git', '-c', 'commit.gpgsign=false', '-c', 'user.name=Test',
                                   '-c', 'user.email=test@example.com', *args, chdir: root)
    raise output unless status.success?
    output
  end

  around do |example|
    original = ENV['RAILS_TIA_DIFF_BASE']
    ENV['RAILS_TIA_DIFF_BASE'] = 'base'
    example.run
  ensure
    ENV['RAILS_TIA_DIFF_BASE'] = original
  end

  def with_repository
    with_project(['spec/a_spec.rb', 'lib/a.rb']) do |root|
      git(root, 'init', '-q')
      git(root, 'add', '.')
      git(root, 'commit', '-qm', 'Initial files')
      git(root, 'branch', 'base')
      config = RailsTia::Configuration.new({}, root: root)
      map = RailsTia::Map.new(generated_at: Time.now)
      map.add('spec/a_spec.rb', ['lib/a.rb'])
      map.dump(config.map_path)
      File.write(File.join(root, '.rails_tia.yml'), "ci:\n  adapter: git\n")
      yield root, config, map
    end
  end

  it 'returns an empty selection when the diff succeeds and contains no changes' do
    with_repository do |_root, config, map|
      context = described_class.new(config).context
      expect(context.changed_files).to eq([])
      expect(context.title).to be_nil
      result = RailsTia::Predictor.new(config: config, map: map).call(context)
      expect(result).not_to be_full_run
      expect(result.specs).to eq([])
    end
  end

  ['missing', 'unrelated'].each do |base|
    it "reports the git error and exits the CLI with a nonzero status when the diff base is #{base}" do
      with_repository do |root, config, _map|
        if base == 'unrelated'
          git(root, 'checkout', '--orphan', 'unrelated')
          git(root, 'commit', '-qm', 'Unrelated root')
          git(root, 'checkout', 'base')
        end
        ENV['RAILS_TIA_DIFF_BASE'] = base
        expect { described_class.new(config).context }
          .to raise_error(described_class::CommandError, /git diff.*#{base}/)

        cli = File.expand_path('../../../exe/rails-tia', __dir__)
        lib = File.expand_path('../../../lib', __dir__)
        stdout, stderr, status = Open3.capture3(RbConfig.ruby, '-I', lib, cli, 'select', '--root', root)
        expect(status.exitstatus).to eq(1)
        expect(stdout).to eq('')
        expect(stderr).to include('git diff', base, 'Command failed')
        expect(stderr).not_to match(/\tfrom /)
      end
    end
  end
  [false, true].each do |modify|
    it "selects specs affected by either path of a rename (content modified: #{modify})" do
      with_repository do |root, config, map|
        File.write(File.join(root, 'lib/a.rb'), (1..20).map { |n| "# line #{n}\n" }.join)
        git(root, 'add', 'lib/a.rb')
        git(root, 'commit', '-qm', 'Source with rename similarity')
        git(root, 'branch', '-f', 'base')
        git(root, 'mv', 'lib/a.rb', 'lib/new.rb')
        File.open(File.join(root, 'lib/new.rb'), 'a') { |f| f.puts('# changed') } if modify
        git(root, 'commit', '-am', 'Rename source')
        context = described_class.new(config).context
        expect(context.changed_files).to contain_exactly('lib/a.rb', 'lib/new.rb')
        result = RailsTia::Predictor.new(config: config, map: map).call(context)
        expect(result).not_to be_full_run
        expect(result.specs).to eq(['spec/a_spec.rb'])
      end
    end
  end

  it 'preserves added, deleted, and modified paths, including those containing whitespace' do
    with_repository do |root, config, _map|
      paths = ["lib/ space.rb ", "lib/line\nbreak.rb", "lib/tab\tname.rb"]
      paths.each { |path| File.write(File.join(root, path), '# new') }
      File.write(File.join(root, 'lib/a.rb'), '# modified')
      File.delete(File.join(root, 'spec/a_spec.rb'))
      git(root, 'add', '-A', '--', 'lib', 'spec')
      git(root, 'commit', '-qm', 'Mixed changes')
      expect(described_class.new(config).changed_files)
        .to contain_exactly(*paths, 'lib/a.rb', 'spec/a_spec.rb')
    end
  end

end
