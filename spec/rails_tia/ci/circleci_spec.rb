require 'open3'
require 'rails_tia/cli'

RSpec.describe RailsTia::Ci::Circleci do
  around do |example|
    values = {
      'CIRCLE_BRANCH' => 'topic',
      'CIRCLE_PULL_REQUEST' => 'https://github.example/example/app/pull/1',
      'RAILS_TIA_PULL_REQUEST_BASE' => nil,
      'RAILS_TIA_DIFF_BASE' => nil,
      'RAILS_TIA_FORCE_FULL_RUN' => nil,
      'RAILS_TIA_REPORT_DIR' => nil,
    }
    original = values.to_h { |name, _| [name, ENV.fetch(name, nil)] }
    ENV.update(values)
    with_project(%w(spec/source_spec.rb spec/base_spec.rb lib/source.rb lib/base.rb)) do |origin|
      @origin = origin
      Dir.mktmpdir do |clone|
        @root = clone
        build_repository
        example.run
      end
    end
  ensure
    ENV.update(original)
  end

  def git(*args, root: @root)
    output, status = Open3.capture2e('git', '-c', 'commit.gpgsign=false', '-c', 'user.name=Test',
                                    '-c', 'user.email=test@example.com', *args, chdir: root)
    raise output unless status.success?

    output.strip
  end

  def commit(files, message, root: @origin)
    files.each do |path, content|
      full = File.join(root, path)
      FileUtils.mkdir_p(File.dirname(full))
      content ? File.write(full, content) : File.delete(full)
    end
    git('add', '-A', root: root)
    git('commit', '-qm', message, root: root)
    git('rev-parse', 'HEAD', root: root)
  end

  # main: @map_commit - @base - @main, where topic branches off @base. The clone checks out topic, as CircleCI does.
  def build_repository
    git('init', '-qb', 'main', root: @origin)
    @map_commit = commit({}, 'Initial tree')
    @base = commit({ 'lib/base.rb' => '# changed on main' }, 'Change the base library')
    git('switch', '-qc', 'topic', root: @origin)
    git('mv', 'lib/source.rb', 'lib/renamed.rb', root: @origin)
    commit({}, "Rename source\n\nKeep the behavior.")
    git('switch', '-q', 'main', root: @origin)
    @main = commit({ 'lib/later.rb' => '# added after the pull request branched' }, 'Advance main')
    git('clone', '-q', '--branch', 'topic', "file://#{@origin}", @root)
    write_config
  end

  def write_config(base_branch: 'main', **full_run)
    File.write(File.join(@root, '.rails_tia.yml'), YAML.dump(
      'ci' => { 'adapter' => 'circleci', 'circleci' => { 'base_branch' => base_branch } },
      'full_run' => full_run.transform_keys(&:to_s),
    ))
  end

  def config = RailsTia::Configuration.load(root: @root)

  def adapter = described_class.new(config)

  def dump_map(sha)
    RailsTia::Map.new(generated_at: Time.now, commit_sha: sha)
      .add('spec/source_spec.rb', ['lib/source.rb']).add('spec/base_spec.rb', ['lib/base.rb'])
      .dump(config.map_path)
  end

  def select = RailsTia::Cli.start(['select', '--root', @root])

  def reason_code
    expect { expect(select).to eq(0) }.to output("spec\n").to_stdout
    JSON.parse(File.read(File.join(@root, 'tmp/rails_tia/metrics.json'))).fetch('reason_code')
  end

  it 'reads the changes of the pull request from where it branched off the base branch' do
    context = adapter.context

    expect(context).to have_attributes(base_sha: @base, merge_request: true, labels: [], title: nil)
    expect(context.changed_files).to contain_exactly('lib/source.rb', 'lib/renamed.rb')
    expect(context.commit_message).to start_with("Rename source\n\nKeep the behavior.")
  end

  it 'uses the merged commit as the base after the pull request merges the base branch' do
    git('merge', '-q', '--no-edit', 'origin/main')

    expect(adapter.context).to have_attributes(
      base_sha: @main, changed_files: contain_exactly('lib/source.rb', 'lib/renamed.rb'),
    )
  end

  describe 'selection with a map restored from the cache' do
    it 'selects only the specs that depend on the pull request with a map of the base' do
      dump_map(@base)

      expect { expect(select).to eq(0) }.to output("spec/source_spec.rb\n").to_stdout
    end

    it 'also selects the specs of files that changed on the base branch after an older map' do
      dump_map(@map_commit)

      expect { expect(select).to eq(0) }.to output("spec/base_spec.rb\nspec/source_spec.rb\n").to_stdout
    end

    it 'runs the full suite when the base branch added a file after an older map' do
      git('merge', '-q', '--no-edit', 'origin/main')
      dump_map(@base)

      expect(reason_code).to eq('added_since_map')
    end

    it 'selects the specs of a file that differs in a map newer than the base' do
      newer = commit({ 'lib/base.rb' => '# changed again', 'lib/later.rb' => nil }, 'Change the base library again')
      dump_map(newer)

      # The clone predates this commit, so select has to fetch it from origin.
      expect { expect(select).to eq(0) }.to output("spec/base_spec.rb\nspec/source_spec.rb\n").to_stdout
    end

    it 'fails without printing a selection when origin does not have the map commit' do
      dump_map('0' * 40)

      expect { expect { expect(select).to eq(1) }.to output(/Cannot compare map commit 0{40}.*fetch it from origin/).to_stderr }
        .not_to output.to_stdout
    end

    it 'runs the full suite when no cache was restored' do
      expect(reason_code).to eq('missing_map')
    end

    it 'runs the full suite for a token in the head commit message' do
      write_config(tokens: ['[full run]'])
      dump_map(@base)
      git('commit', '-q', '--allow-empty', '-m', 'Check everything [full run]')

      expect(reason_code).to eq('commit_message')
    end
  end

  describe 'pipelines that are not known to belong to a pull request into the base branch' do
    {
      'a branch without a pull request' => { 'CIRCLE_PULL_REQUEST' => nil },
      'a branch with an empty pull request URL' => { 'CIRCLE_PULL_REQUEST' => '' },
      'the base branch with a pull request into another branch' => { 'CIRCLE_BRANCH' => 'main' },
      'a tag' => { 'CIRCLE_BRANCH' => nil },
    }.each do |pipeline, env|
      it "runs the full suite for #{pipeline}" do
        dump_map(@base)
        ENV.update(env)

        expect(reason_code).to eq('not_merge_request')
        expect(adapter.context).to have_attributes(changed_files: [], base_sha: nil, commit_message: nil)
      end
    end
  end

  describe 'the target branch that the workflow passes' do
    # release was cut before main changed lib/base.rb, so the pull request brings that change into release as well.
    it 'runs the full suite when the pull request targets another branch' do
      git('push', '-q', 'origin', "#{@map_commit}:refs/heads/release")
      dump_map(@base)
      ENV['RAILS_TIA_PULL_REQUEST_BASE'] = 'release'

      expect { expect(reason_code).to eq('not_merge_request') }.to output(/targets release, not .*\(main\)/).to_stderr
    end

    ['main', '', '<nil>'].each do |target|
      it "selects specs when the target is #{target.inspect}" do
        dump_map(@base)
        ENV['RAILS_TIA_PULL_REQUEST_BASE'] = target

        expect { expect(select).to eq(0) }.to output("spec/source_spec.rb\n").to_stdout
      end
    end
  end

  describe 'the base branch setting' do
    it 'compares with the configured branch' do
      git('push', '-q', 'origin', "#{@map_commit}:refs/heads/develop")
      git('fetch', '-q')
      write_config(base_branch: 'develop')

      expect(adapter.context).to have_attributes(
        base_sha: @map_commit, changed_files: contain_exactly('lib/base.rb', 'lib/source.rb', 'lib/renamed.rb'),
      )
    end

    it 'defaults to main' do
      File.write(File.join(@root, '.rails_tia.yml'), "ci:\n  adapter: circleci\n")

      expect(adapter.context.base_sha).to eq(@base)
    end

    it 'fails without printing a selection when origin lacks the branch' do
      write_config(base_branch: 'missing')

      expect { expect { expect(select).to eq(1) }.to output(%r{origin/missing.*ci\.circleci\.base_branch}).to_stderr }
        .not_to output.to_stdout
    end

    it 'rejects an empty branch' do
      write_config(base_branch: nil)

      expect { adapter.context }.to raise_error(described_class::Error, /Set ci\.circleci\.base_branch/)
    end
  end

  it 'warns that it cannot apply full-run labels' do
    write_config(labels: ['run-all'])
    dump_map(@base)

    expect { expect { expect(select).to eq(0) }.to output(/full_run\.labels has no effect/).to_stderr }
      .to output("spec/source_spec.rb\n").to_stdout
  end

  it 'keeps the restored map and points to the cache when asked to fetch a map' do
    dump_map(@base)

    expect { expect(RailsTia::Cli.start(['map', 'fetch', '--root', @root])).to eq(1) }.to output(/restore_cache/).to_stderr
    expect(File).to exist(config.map_path)
  end
end
