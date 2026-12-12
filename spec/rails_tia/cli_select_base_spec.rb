require 'json'
require 'open3'
require 'rails_tia/cli'

RSpec.describe 'Selecting from the changes since a base commit' do
  # Keep commits independent of the developer's signing and identity settings, as in git_spec.rb.
  def git(dir, *arguments)
    stdout, stderr, status = Open3.capture3('git', '-c', 'commit.gpgsign=false', '-c', 'user.name=Test',
                                            '-c', 'user.email=test@example.com', *arguments, chdir: dir)
    raise "git #{arguments.join(' ')} failed: #{stderr}" unless status.success?

    stdout.strip
  end

  def commit(dir, message, files = {}, remove: [])
    files.each do |path, body|
      FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
      File.write(File.join(dir, path), body)
    end
    remove.each { |path| git(dir, 'rm', '-q', path) }
    git(dir, 'add', '-A')
    git(dir, 'commit', '-q', '-m', message)
    git(dir, 'rev-parse', 'HEAD')
  end

  def with_env(vars)
    original = vars.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    vars.each { |key, value| ENV[key] = value }
    yield
  ensure
    original.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  # base: the previous full run. head: the full run under audit, with a modification, a deletion,
  # and a rename since base.
  around do |example|
    env = { 'GIT_CONFIG_GLOBAL' => File::NULL, 'GIT_CONFIG_NOSYSTEM' => '1', 'RAILS_TIA_CONFIG' => nil,
            'RAILS_TIA_FORCE_FULL_RUN' => nil, 'RAILS_TIA_DIFF_BASE' => nil, 'CI_COMMIT_SHA' => nil, 'GITHUB_SHA' => nil }
    with_env(env) do
      Dir.mktmpdir do |tmp|
        @tmp = tmp
        @origin = File.join(tmp, 'origin')
        FileUtils.mkdir_p(@origin)
        git(@origin, 'init', '-q', '-b', 'main')
        specs = %w(a b c d).to_h { |name| ["spec/#{name}_spec.rb", ''] }
        @base = commit(@origin, 'base', specs.merge('app/a.rb' => "a\n", 'app/b.rb' => "b\n", 'app/c.rb' => "c\n"))
        git(@origin, 'mv', 'app/c.rb', 'app/renamed.rb')
        @head = commit(@origin, 'head', { 'app/a.rb' => "a2\n" }, remove: ['app/b.rb'])
        example.run
      end
    end
  end

  def checkout(depth: 1)
    dir = File.join(@tmp, "clone-#{depth || 'full'}")
    git(@tmp, 'clone', '-q', *(depth ? ["--depth=#{depth}"] : []), "file://#{@origin}", dir)
    map = RailsTia::Map.new(generated_at: Time.now)
    %w(a b c d).each { |name| map.add("spec/#{name}_spec.rb", ["app/#{name}.rb"]) }
    map.dump(File.join(dir, 'tmp/rails_tia/map.json.gz'))
    dir
  end

  # Returns the exit status, standard output, standard error, and the selection report.
  def run_select(dir, *arguments)
    reports = Dir.mktmpdir('reports-', @tmp)
    out = StringIO.new
    err = StringIO.new
    original = [$stdout, $stderr]
    status = with_env('RAILS_TIA_REPORT_DIR' => reports) do
      $stdout = out
      $stderr = err
      RailsTia::Cli.start(['select', '--root', dir, *arguments])
    ensure
      $stdout, $stderr = original
    end
    report = Dir.glob(File.join(reports, 'select-*.json')).map { |path| JSON.parse(File.read(path)) }.first
    [status, out.string, err.string, report]
  end

  it 'fetches a full SHA missing from a shallow clone and selects specs for both sides of renames and deletions' do
    dir = checkout
    expect { git(dir, 'cat-file', '-e', "#{@base}^{commit}") }.to raise_error(/failed/)

    status, out, err, report = run_select(dir, '--base', @base)

    expect(status).to eq(0), err
    expect(out.lines(chomp: true)).to eq(%w(spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb))
    expect(report).to include(
      'full_run' => false, 'reason_code' => nil, 'changed_files_source' => 'base', 'base_sha' => @base,
      'changed_files' => contain_exactly('app/a.rb', 'app/b.rb', 'app/c.rb', 'app/renamed.rb'),
    )
    expect(git(dir, 'rev-parse', '--is-shallow-repository')).to eq('true')
  end

  it 'matches paths relative to a nested project and excludes changes outside it' do
    dir = checkout(depth: nil)
    root = File.join(dir, 'backend')
    commit(dir, 'Add backend', { 'backend/spec/a_spec.rb' => '', 'backend/app/a.rb' => 'a' })
    commit(dir, 'Update both projects', { 'backend/app/a.rb' => 'changed', 'app/b.rb' => 'outside' })
    FileUtils.cp_r(File.join(dir, 'tmp'), root)

    status, out, err, report = run_select(root, '--base', 'HEAD~1')

    expect(status).to eq(0), err
    expect(out).to eq("spec/a_spec.rb\n")
    expect(report.fetch('changed_files')).to eq(['app/a.rb'])
  end

  it 'selects as in a merge request without consulting the CI adapter' do
    dir = checkout
    File.write(File.join(dir, '.rails_tia.yml'), "ci:\n  adapter: gitlab\n")

    # The adapter alone would run the full suite outside a merge request pipeline.
    with_env('CI_PIPELINE_SOURCE' => 'push') do
      status, out, err, = run_select(dir, '--base', @base)
      expect(status).to eq(0), err
      expect(out.lines(chomp: true)).to eq(%w(spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb))
    end
  end

  it 'applies full-run rules and records the prediction for an audit against it' do
    dir = checkout
    File.write(File.join(dir, '.rails_tia.yml'), "full_run:\n  paths: [app/b.rb]\n")

    status, out, err, report = run_select(dir, '--base', @base)

    expect(status).to eq(0), err
    expect(out).to eq("spec\n")
    expect(report).to include('full_run' => true, 'reason_code' => 'path', 'base_sha' => @base)
    expect(report.fetch('prediction').fetch('specs')).to eq(%w(spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb))
  end

  it 'runs the full suite when forced and still records the prediction' do
    dir = checkout

    with_env('RAILS_TIA_FORCE_FULL_RUN' => '1') do
      status, out, err, report = run_select(dir, '--base', @base)
      expect(status).to eq(0), err
      expect(out).to eq("spec\n")
      expect(report).to include('full_run' => true, 'reason_code' => 'forced', 'forced' => true)
      expect(report.fetch('prediction').fetch('specs')).to eq(%w(spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb))
    end
  end

  it 'resolves a relative revision or an annotated tag to the full SHA of its commit' do
    dir = checkout(depth: nil)
    git(dir, 'tag', '-a', '-m', 'previous full run', 'last-full-run', @base)

    ['HEAD~1', 'last-full-run'].each do |revision|
      status, _, err, report = run_select(dir, '--base', revision)
      expect(status).to eq(0), err
      expect(report).to include('base_sha' => @base, 'changed_files_source' => 'base')
    end
  end

  it 'fails without a selection when the revision does not resolve to a commit' do
    dir = checkout

    # A shallow clone lacks HEAD~1. Only a full SHA is fetched.
    ['HEAD~1', 'no-such-ref', "#{@head}:app"].each do |revision|
      status, out, err, report = run_select(dir, '--base', revision)
      expect(status).to eq(1)
      expect(out).to eq('')
      expect(err).to include("Cannot resolve #{revision.inspect} to a commit")
      expect(report).to be_nil
    end
  end

  it 'fails when a full SHA cannot be fetched' do
    dir = checkout
    git(dir, 'remote', 'set-url', 'origin', File.join(@tmp, 'missing'))

    status, out, err, = run_select(dir, '--base', @base)

    expect(status).to eq(1)
    expect(out).to eq('')
    expect(err).to include('git fetch')
  end

  it 'rejects a revision that git could read as an option' do
    dir = checkout
    written = File.join(@tmp, 'written-by-git')

    status, out, err, = run_select(dir, '--base', "--output=#{written}")

    expect(status).to eq(1)
    expect(out).to eq('')
    expect(err).to include("must not start with '-'")
    expect(File.exist?(written)).to be(false)
  end

  it 'rejects --base combined with --changed-files-from' do
    dir = checkout
    File.write(File.join(dir, 'changes'), "app/a.rb\n")

    status, out, err, report = run_select(dir, '--base', @base, '--changed-files-from', File.join(dir, 'changes'))

    expect(status).to eq(1)
    expect(out).to eq('')
    expect(err).to include('cannot be used together')
    expect(report).to be_nil
  end

  it 'records where the changed files came from without --base' do
    dir = checkout(depth: nil)
    File.write(File.join(dir, '.rails_tia.yml'), "ci:\n  adapter: git\n")
    File.write(File.join(dir, 'changes'), "app/d.rb\n")

    with_env('RAILS_TIA_DIFF_BASE' => @base) do
      _, _, err, report = run_select(dir)
      expect(report).to include('changed_files_source' => 'ci', 'base_sha' => nil), err
    end
    _, _, err, report = run_select(dir, '--changed-files-from', File.join(dir, 'changes'))
    expect(report).to include('changed_files_source' => 'file', 'base_sha' => nil,
                              'selected_specs' => ['spec/d_spec.rb']), err
  end
end
