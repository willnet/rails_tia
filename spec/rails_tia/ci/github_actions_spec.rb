require 'open3'
require 'socket'
require 'rails_tia/cli'

RSpec.describe RailsTia::Ci::GithubActions do
  let(:cli) { RailsTia::Cli }
  let(:http) { instance_double(RailsTia::Http) }
  let(:actions_path) { '/repos/example/app/actions' }
  let(:server_url) { 'https://github.example' }

  around do |example|
    values = {
      'GITHUB_EVENT_NAME' => 'pull_request',
      'GITHUB_REF' => 'refs/pull/1/merge',
      'GITHUB_BASE_REF' => 'main',
      'GITHUB_REPOSITORY' => 'example/app',
      'GITHUB_API_URL' => 'https://api.github.example',
      'GITHUB_SERVER_URL' => server_url,
      'GITHUB_TOKEN' => 'test-token',
    }
    original = ENV.to_h.slice(*values.keys, 'GITHUB_EVENT_PATH', 'GITHUB_SHA')
    ENV.update(values)
    with_project(%w(spec/source_spec.rb spec/base_spec.rb lib/source.rb lib/base.rb)) do |root|
      @root = root
      build_repository
      write_config
      example.run
    end
  ensure
    (values.keys + %w(GITHUB_EVENT_PATH GITHUB_SHA)).each { |key| ENV[key] = original[key] }
  end

  def git(*args, root: @root)
    output, status = Open3.capture2e('git', '-c', 'commit.gpgsign=false', '-c', 'user.name=Test',
                                    '-c', 'user.email=test@example.com', *args, chdir: root)
    raise output unless status.success?

    output.strip
  end

  def build_repository(top: @root)
    git('init', '-qb', 'main', root: top)
    git('add', '.', root: top)
    git('commit', '-qm', 'Initial tree')
    @ancestor = git('rev-parse', 'HEAD')
    git('switch', '-qc', 'topic')
    git('mv', 'lib/source.rb', 'lib/renamed.rb')
    git('commit', '-qm', 'Rename source')
    @head = git('rev-parse', 'HEAD')
    git('switch', '-q', 'main')
    File.write(File.join(@root, 'lib/base.rb'), '# changed on main')
    git('commit', '-qam', 'Advance main')
    @base = git('rev-parse', 'HEAD')
    git('merge', '--no-ff', '-qm', 'GitHub merge commit', 'topic')
    ENV['GITHUB_SHA'] = git('rev-parse', 'HEAD')
    ENV['GITHUB_EVENT_PATH'] = File.join(@root, 'event.json')
    write_event
  end

  # Check out what GitHub merges for a pull request from the branch, leaving the base commit as it is.
  def merge_pull_request(branch)
    git('switch', '-q', '--detach', @base)
    git('merge', '--no-ff', '-qm', 'GitHub merge commit', branch)
    ENV['GITHUB_SHA'] = git('rev-parse', 'HEAD')
  end

  def write_event(labels: [], title: 'Rename the source file')
    File.write(ENV.fetch('GITHUB_EVENT_PATH'), JSON.generate(pull_request: {
      title: title, head: { sha: @head }, base: { sha: @base }, labels: labels.map { |name| { name: name } },
    }))
  end

  def write_config(event: 'push', workflow: 'rspec.yml', tokens: [], paths: [], max_changed_files: 300, unrelated_paths: [])
    File.write(File.join(@root, '.rails_tia.yml'), <<~YAML)
      ci:
        adapter: github_actions
        github_actions:
          map_workflow: #{workflow.to_json}
          map_event: #{event.to_json}
      full_run:
        labels: [run-all]
        tokens: #{tokens.to_json}
        paths: #{paths.to_json}
        max_changed_files: #{max_changed_files}
      unrelated_paths: #{unrelated_paths.to_json}
    YAML
  end

  def config
    RailsTia::Configuration.load(root: @root)
  end

  def run(sha = @base, id: 101, minutes_after_base: 0, **attributes)
    { 'id' => id, 'head_sha' => sha, 'created_at' => (Time.now.utc + (minutes_after_base * 60)).iso8601,
      **attributes.transform_keys(&:to_s) }
  end

  def artifact(id: 202, run_id: 101, created_at: Time.now, expired: false)
    { 'id' => id, 'name' => 'rails-tia-map', 'expired' => expired, 'created_at' => created_at&.utc&.iso8601,
      'workflow_run' => { 'id' => run_id } }
  end

  # Expect one request for the runs and, unless artifacts is nil, one for the artifacts of the repository.
  def allow_maps(runs, artifacts = nil, event: 'push')
    allow(RailsTia::Http).to receive(:new).with(
      base_url: 'https://api.github.example',
      headers: { 'Accept' => 'application/vnd.github+json', 'Authorization' => 'Bearer test-token' },
    ).and_return(http)
    expect(http).to receive(:get_json).once
      .with("#{actions_path}/workflows/rspec.yml/runs?branch=main&event=#{event}&per_page=100")
      .and_return('workflow_runs' => runs)
    return if artifacts.nil?

    expect(http).to receive(:get_json).once.with("#{actions_path}/artifacts?name=rails-tia-map&per_page=100")
      .and_return('artifacts' => artifacts)
  end

  # Fail the download of artifact 202 of run 101 and answer the request that checks whether it still exists.
  def expect_missing_download(run_artifacts)
    expect(http).to receive(:get).with("#{actions_path}/artifacts/202/zip")
      .and_raise(RailsTia::Http::NotFound, 'artifact returned 404')
    expect(http).to receive(:get_json).once.with("#{actions_path}/runs/101/artifacts?name=rails-tia-map&per_page=100")
      .and_return('artifacts' => run_artifacts)
  end

  def expect_download(id = 202, body = archive)
    expect(http).to receive(:get).with("#{actions_path}/artifacts/#{id}/zip").ordered.and_return(body)
  end

  def archive(sha: @base, time: Time.now, empty: false)
    map = RailsTia::Map.new(generated_at: time, commit_sha: sha)
    unless empty
      map.add('spec/source_spec.rb', ['lib/source.rb'])
      map.add('spec/base_spec.rb', ['lib/base.rb'])
    end
    yield map if block_given?
    Zip::OutputStream.write_buffer do |zip|
      zip.put_next_entry('map.json.gz')
      zip.write(Zlib.gzip(JSON.generate(map.to_h)))
    end.string
  end

  def fetch(*args)
    cli.start(['map', 'fetch', '--root', @root, *args])
  end

  def select
    cli.start(['select', '--root', @root])
  end

  def dump_map(sha, time: Time.now)
    RailsTia::Map.new(generated_at: time, commit_sha: sha)
      .add('spec/source_spec.rb', ['lib/source.rb']).add('spec/base_spec.rb', ['lib/base.rb'])
      .dump(config.map_path)
  end

  def select_report
    reports = Dir.mktmpdir('reports-', @root)
    original = ENV.fetch('RAILS_TIA_REPORT_DIR', nil)
    ENV['RAILS_TIA_REPORT_DIR'] = reports
    expect(select).to eq(0)
    JSON.parse(File.read(Dir.glob(File.join(reports, 'select-*.json')).fetch(0)))
  ensure
    ENV['RAILS_TIA_REPORT_DIR'] = original
  end

  it 'uses the merge checkout first parent and the head commit message in a shallow clone' do
    Dir.mktmpdir do |clone|
      git('clone', '-q', '--depth=2', "file://#{@root}", clone)
      write_event(labels: ['run-all'])
      adapter = described_class.new(RailsTia::Configuration.new({}, root: clone))
      context = adapter.context
      expect(context.changed_files).to contain_exactly('lib/source.rb', 'lib/renamed.rb')
      expect(context.labels).to eq(['run-all'])
      expect(context.title).to eq('Rename the source file')
      expect(context.commit_message).to eq("Rename source\n\n")
    end
  end

  it 'downloads the merged map from the matching push and selects only the PR-dependent spec' do
    allow_maps([run], [artifact])
    expect_download

    expect { expect(fetch).to eq(0) }
      .to output(/Map source run: 101 \(commit #{@base}, the pull request base\)/).to_stderr
    expect(RailsTia::Map.load(config.map_path).commit_sha).to eq(@base)
    expect { expect(select).to eq(0) }.to output("spec/source_spec.rb\n").to_stdout
  end

  it 'uses the common ancestor for an explicit head checkout' do
    git('switch', '-q', 'topic')
    allow_maps([run(@ancestor)], [artifact])
    expect_download(202, archive(sha: @ancestor))

    expect(fetch).to eq(0)
    expect(RailsTia::Map.load(config.map_path).commit_sha).to eq(@ancestor)
    expect { expect(select).to eq(0) }.to output("spec/source_spec.rb\n").to_stdout
  end

  describe 'a map from another commit than the PR base' do
    it 'also selects the specs of files that changed on the base branch after an older map' do
      dump_map(@ancestor)

      report = nil
      expect { report = select_report }.to output("spec/base_spec.rb\nspec/source_spec.rb\n").to_stdout
      expect(report).to include(
        'full_run' => false, 'own_reason_code' => nil, 'changed_files_source' => 'ci',
        'map_commit_sha' => @ancestor, 'base_sha' => @base,
        'changed_files' => contain_exactly('lib/source.rb', 'lib/renamed.rb'), 'changed_file_count' => 2,
        'changed_files_since_map' => ['lib/base.rb'], 'changed_file_since_map_count' => 1,
      )
    end

    it 'records an empty list for a map of the base commit and null for a map without a commit' do
      { @base => [], nil => nil }.each do |sha, since_map|
        dump_map(sha)
        report = nil
        expect { report = select_report }.to output("spec/source_spec.rb\n").to_stdout
        expect(report).to include('base_sha' => @base, 'changed_files_since_map' => since_map)
      end
    end

    it 'selects the same specs when the map is newer than the base' do
      git('switch', '-qc', 'later', @base)
      File.write(File.join(@root, 'lib/base.rb'), '# changed again')
      git('commit', '-qam', 'Advance main again')
      newer = git('rev-parse', 'HEAD')
      git('checkout', '-q', ENV.fetch('GITHUB_SHA'))
      dump_map(newer)

      expect { expect(select).to eq(0) }.to output("spec/base_spec.rb\nspec/source_spec.rb\n").to_stdout
    end

    it 'selects the specs of a file that the PR changes back to its content in the map' do
      git('switch', '-qc', 'revert', @base)
      git('checkout', '-q', @ancestor, '--', 'lib/base.rb')
      git('commit', '-qm', 'Restore the base file')
      merge_pull_request('revert')
      dump_map(@ancestor)

      expect(git('diff', '--name-only', @ancestor, 'HEAD')).to be_empty
      expect { expect(select).to eq(0) }.to output("spec/base_spec.rb\n").to_stdout
    end

    it 'counts a file that both the base branch and the PR changed as a change of the PR' do
      git('switch', '-qc', 'both', @base)
      File.write(File.join(@root, 'lib/base.rb'), '# changed in the PR')
      git('commit', '-qam', 'Change the base file too')
      merge_pull_request('both')
      dump_map(@ancestor)

      report = nil
      expect { report = select_report }.to output("spec/base_spec.rb\n").to_stdout
      expect(report).to include('changed_files' => ['lib/base.rb'], 'changed_files_since_map' => [])
    end

    it 'runs the full suite when only the base branch changed a full-run path' do
      write_config(paths: ['lib/base.rb'])
      dump_map(@ancestor)

      report = nil
      expect { report = select_report }.to output("spec\n").to_stdout.and output(
        /Full-run path changed between the map commit and the base commit: lib\/base\.rb/,
      ).to_stderr
      expect(report).to include('reason_code' => 'path', 'own_reason_code' => nil)
    end

    it 'still runs the full suite without a prediction when a rule matches and the map commit is unavailable' do
      dump_map('f' * 40)
      { 'label' => { labels: ['run-all'] }, 'forced' => {} }.each do |reason_code, event|
        write_event(**event)
        ENV['RAILS_TIA_FORCE_FULL_RUN'] = '1' if reason_code == 'forced'
        report = nil
        expect { report = select_report }.to output("spec\n").to_stdout
          .and output(/Cannot compute the prediction for a full run: .*Cannot compare map commit f{40}/).to_stderr
        expect(report).to include('reason_code' => reason_code, 'changed_files_since_map' => nil, 'prediction' => nil,
                                  'prediction_error' => a_string_including('Cannot compare map commit'))
      end
    ensure
      ENV.delete('RAILS_TIA_FORCE_FULL_RUN')
    end

    it 'fetches the map commit missing from a shallow clone' do
      Dir.mktmpdir do |clone|
        git('clone', '-q', '--depth=2', "file://#{@root}", clone)
        expect { git('cat-file', '-e', "#{@ancestor}^{commit}", root: clone) }.to raise_error(RuntimeError)
        adapter = described_class.new(RailsTia::Configuration.new({}, root: clone))

        expect(adapter.changed_files_since_map(@ancestor)).to eq(['lib/base.rb'])
        expect(adapter.context.changed_files).to contain_exactly('lib/source.rb', 'lib/renamed.rb')
        expect(git('rev-parse', '--is-shallow-repository', root: clone)).to eq('true')
      end
    end

    it 'fails without printing a selection when the map commit is unavailable or invalid' do
      { 'f' * 40 => /Cannot compare map commit f{40}.*run map fetch in the same checkout/, "--output=#{@root}/x" => /full commit SHA/ }
        .each do |sha, message|
          dump_map(sha)
          expect { expect { expect(select).to eq(1) }.to output('').to_stdout }.to output(message).to_stderr
        end
      expect(File.exist?(File.join(@root, 'x'))).to be(false)
    end

    it 'runs the full suite without reading the commit of an unusable map' do
      dump_map('f' * 40, time: Time.at(0))
      report = nil
      expect { report = select_report }.to output("spec\n").to_stdout.and output(/Coverage map is stale/).to_stderr
      expect(report).to include('changed_files_since_map' => nil, 'prediction_error' => nil)

      dump_map('f' * 40)
      ENV['GITHUB_EVENT_NAME'] = 'push'
      expect { expect(select).to eq(0) }.to output("spec\n").to_stdout.and output(/Not a merge request/).to_stderr
    end
  end

  describe 'files added on the base branch after the map' do
    # Commit on the base branch and check out what GitHub merges for a pull request from the block's branch.
    def add_to_base(*paths, branch: 'topic')
      git('switch', '-qC', 'advanced', @base)
      paths.each do |path|
        FileUtils.mkdir_p(File.dirname(File.join(@root, path)))
        File.write(File.join(@root, path), "# #{path}")
        git('add', path)
      end
      git('commit', '-qm', 'Add files')
      dump_map(@base)
      @base = git('rev-parse', 'HEAD')
      if block_given?
        git('switch', '-qC', branch = 'pr')
        yield
        git('commit', '-qam', 'Change the added file')
      end
      merge_pull_request(branch)
    end

    it 'runs the full suite because the map cannot tell which specs use them' do
      add_to_base('lib/plugins/two.rb')

      report = nil
      expect { report = select_report }.to output("spec\n").to_stdout
        .and output(/File added between the map commit and the base commit: lib\/plugins\/two\.rb \(2 specs\)/).to_stderr
      expect(report).to include(
        'reason_code' => 'added_since_map', 'own_reason_code' => nil,
        'changed_files_since_map' => ['lib/plugins/two.rb'], 'added_files_since_map' => ['lib/plugins/two.rb'],
        'prediction' => include('specs' => ['spec/source_spec.rb']),
      )
    end

    it 'also runs the full suite when the PR changes or removes the added file' do
      { 'changes' => -> { File.write(File.join(@root, 'lib/two.rb'), '# changed') },
        'removes' => -> { File.delete(File.join(@root, 'lib/two.rb')) } }.each_value do |change|
        base = @base
        add_to_base('lib/two.rb', &change)

        report = nil
        expect { report = select_report }.to output("spec\n").to_stdout
        expect(report).to include('reason_code' => 'added_since_map', 'changed_files' => ['lib/two.rb'],
                                  'changed_files_since_map' => [], 'added_files_since_map' => ['lib/two.rb'])
        @base = base
      end
    end

    it 'keeps selecting specs when only specs and unrelated files were added' do
      write_config(unrelated_paths: ['docs/**/*'])
      add_to_base('spec/new_spec.rb', 'docs/plugins.md')

      report = nil
      expect { report = select_report }.to output("spec/new_spec.rb\nspec/source_spec.rb\n").to_stdout
      expect(report).to include('full_run' => false, 'reason_code' => nil,
                                'added_files_since_map' => contain_exactly('spec/new_spec.rb', 'docs/plugins.md'))
    end

    it 'keeps selecting specs for files that only the PR adds' do
      git('switch', '-qc', 'pr', @base)
      File.write(File.join(@root, 'lib/two.rb'), '# added in the PR')
      git('add', 'lib/two.rb')
      git('commit', '-qm', 'Add a file')
      merge_pull_request('pr')

      { @base => '', @ancestor => "spec/base_spec.rb\n" }.each do |sha, selected|
        dump_map(sha)
        report = nil
        expect { report = select_report }.to output(selected).to_stdout
        expect(report).to include('full_run' => false, 'added_files_since_map' => [])
      end
    end
  end

  describe 'an application in a subdirectory of the repository' do
    let(:workflow) { '.github/workflows/rspec.yml' }

    around do |example|
      files = %w(spec/source_spec.rb spec/base_spec.rb lib/source.rb lib/base.rb)
      with_project(files.map { |path| "backend/#{path}" } + [workflow, 'lib/base.rb', 'compose.yml']) do |top|
        @top = top
        @root = File.join(top, 'backend')
        build_repository(top: top)
        write_config(paths: ['.github/workflows/**/*'])
        example.run
      end
    end

    # Commit on a branch that starts from the base, with paths from the top of the repository.
    def commit_change(branch, *paths)
      git('switch', '-qC', branch, @base)
      paths.each { |path| File.write(File.join(@top, path), 'changed in the subdirectory specs') }
      git('commit', '-qam', "Change #{paths.join(', ')}")
      git('rev-parse', 'HEAD')
    end

    it 'matches the map by project paths and keeps repository paths for other files' do
      dump_map(@base)
      expect { expect(select).to eq(0) }.to output("spec/source_spec.rb\n").to_stdout

      commit_change('pr', 'backend/lib/base.rb', 'compose.yml')
      merge_pull_request('pr')
      report = nil
      expect { report = select_report }.to output("spec/base_spec.rb\n").to_stdout
        .and output(/No specs found for 1 changed file: compose\.yml/).to_stderr
      expect(report.fetch('changed_files')).to contain_exactly('lib/base.rb', 'compose.yml')
    end

    it 'applies full-run paths to files outside the project whatever diff.relative says' do
      git('config', 'diff.relative', 'true')
      commit_change('pr', workflow)
      merge_pull_request('pr')
      dump_map(@base)

      expect { expect(select).to eq(0) }.to output("spec\n").to_stdout
        .and output(/Full-run path changed: \.github\/workflows\/rspec\.yml/).to_stderr
    end

    it 'applies full-run paths to files outside the project that only the base branch changed' do
      dump_map(@base)
      @base = commit_change('base', workflow)
      merge_pull_request('topic')

      report = nil
      expect { report = select_report }.to output("spec\n").to_stdout
      expect(report).to include('reason_code' => 'path', 'own_reason_code' => nil, 'changed_files_since_map' => [workflow])
    end

    it 'runs the full suite for a file added outside the project on the base branch unless it is unrelated' do
      dump_map(@base)
      git('switch', '-qc', 'advanced', @base)
      FileUtils.mkdir_p(File.join(@top, 'frontend'))
      File.write(File.join(@top, 'frontend/app.js'), '')
      git('add', '../frontend')
      git('commit', '-qm', 'Add a frontend file')
      @base = git('rev-parse', 'HEAD')
      merge_pull_request('topic')

      expect { expect(select).to eq(0) }.to output("spec\n").to_stdout
        .and output(/File added between the map commit and the base commit: frontend\/app\.js/).to_stderr

      write_config(unrelated_paths: ['frontend/**/*'])
      expect { expect(select).to eq(0) }.to output("spec/source_spec.rb\n").to_stdout
    end

    it 'counts a project file and an outside file with the same path separately' do
      write_config(max_changed_files: 1)
      dump_map(@base)
      commit_change('pr', 'backend/lib/base.rb', 'lib/base.rb')
      merge_pull_request('pr')
      expect { expect(select).to eq(0) }.to output("spec\n").to_stdout
        .and output(/Too many changed files \(2 > 1\)/).to_stderr

      write_config
      dump_map(@ancestor)
      commit_change('pr', 'lib/base.rb')
      merge_pull_request('pr')
      report = nil
      expect { report = select_report }.to output("spec/base_spec.rb\n").to_stdout
      expect(report).to include('changed_files' => ['lib/base.rb'], 'changed_files_since_map' => ['lib/base.rb'])
    end
  end

  describe 'fetching a map from a nearby commit' do
    # A commit that only a push to the base branch after the PR base contains.
    def commit_after_base
      git('switch', '-qC', 'later', @base)
      File.write(File.join(@root, 'lib/base.rb'), '# changed again')
      git('commit', '-qam', 'Advance main again')
      sha = git('rev-parse', 'HEAD')
      git('checkout', '-q', ENV.fetch('GITHUB_SHA'))
      sha
    end

    it 'uses a map of another commit and also selects the specs of the files changed since then' do
      allow_maps([run(id: 103, status: 'in_progress'), run(@ancestor, status: 'completed', conclusion: 'failure')], [artifact])
      expect_download(202, archive(sha: @ancestor))

      expect { expect(fetch).to eq(0) }
        .to output(/Map source run: 101 \(commit #{@ancestor}, near the pull request base #{@base}\)/).to_stderr
      expect { expect(select).to eq(0) }.to output("spec/base_spec.rb\nspec/source_spec.rb\n").to_stdout
    end

    it 'tries the maps of the base first, newest first, and then the others by their distance from it' do
      later = commit_after_base
      allow_maps(
        [run(later, id: 3, minutes_after_base: 5), run(id: 2, minutes_after_base: 60),
         run(@ancestor, id: 1, minutes_after_base: -10)],
        [artifact(id: 31, run_id: 3), artifact(id: 22, run_id: 2, created_at: Time.now - 60), artifact(id: 21, run_id: 2),
         artifact(id: 11, run_id: 1)],
      )
      [21, 22, 31].each { |id| expect_download(id, archive(sha: id == 31 ? later : @base, time: Time.at(0))) }
      expect_download(11, archive(sha: @ancestor))

      expect { expect(fetch).to eq(0) }.to output(
        /Skipping map artifact 21 of run 2: the map is incomplete or stale.*artifact 22 of run 2.*artifact 31 of run 3.*Map source run: 1 /m,
      ).to_stderr
      expect(RailsTia::Map.load(config.map_path).commit_sha).to eq(@ancestor)
    end

    it 'uses a map of a commit after the base' do
      later = commit_after_base
      allow_maps([run(later)], [artifact])
      expect_download(202, archive(sha: later))

      expect(fetch).to eq(0)
      expect { expect(select).to eq(0) }.to output("spec/base_spec.rb\nspec/source_spec.rb\n").to_stdout
    end

    it 'tries an artifact without a creation time after the others and relies on the time in its map' do
      allow_maps([run], [artifact(id: 203, created_at: nil), artifact(created_at: Time.now - 3600)])
      expect_download(202, archive(time: Time.at(0)))
      expect_download(203)

      expect { expect(fetch).to eq(0) }.to output(/Skipping map artifact 202 .*Map source run: 101/m).to_stderr
      expect(RailsTia::Map.load(config.map_path).commit_sha).to eq(@base)
    end

    it 'gives up after ten unusable maps' do
      dump_map(@base)
      allow_maps([run], Array.new(11) { |index| artifact(id: index + 1, created_at: Time.now - (index * 60)) })
      1.upto(10) { |id| expect_download(id, archive(time: Time.at(0))) }

      expect { expect(fetch).to eq(0) }.to output(/No usable "rails-tia-map" artifact/).to_stderr
      expect(File.exist?(config.map_path)).to be(false)
    end

    it 'fails without trying another map when the response lacks the data to choose one' do
      dump_map(@base)
      allow_maps([run.merge('head_sha' => '--all')])

      expect { expect(fetch).to eq(1) }.to output(/unexpected workflow_runs/).to_stderr
      expect(File.exist?(config.map_path)).to be(true)
    end

    describe 'in a shallow clone' do
      around do |example|
        Dir.mktmpdir do |tmp|
          @origin = @root
          @tmp = tmp
          @root = File.join(tmp, 'clone')
          git('clone', '-q', '--depth=2', "file://#{@origin}", @root, root: tmp)
          write_config
          example.run
        end
      end

      def with_env(values)
        original = values.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
        ENV.update(values)
        yield
      ensure
        ENV.update(original)
      end

      # Answer one Git request with an empty response and return the lines of the request.
      def answer_git_request(status, *headers)
        server = TCPServer.new('127.0.0.1', 0)
        lines = []
        thread = Thread.new do
          client = server.accept
          while (line = client.gets&.chomp) && !line.empty?
            lines << line
          end
          client.write(["HTTP/1.1 #{status}", *headers, 'Content-Length: 0', 'Connection: close', '', ''].join("\r\n"))
          client.close
        end
        yield "http://127.0.0.1:#{server.addr[1]}"
        lines
      ensure
        thread&.kill
        server&.close
      end

      it 'fetches the map commit from the repository of the workflow so that select can compare it without origin' do
        FileUtils.mkdir_p(File.join(@tmp, 'example'))
        File.symlink(@origin, File.join(@tmp, 'example/app.git'))
        git('remote', 'set-url', 'origin', 'file:///nonexistent')
        allow_maps([run(@ancestor)], [artifact])
        expect_download(202, archive(sha: @ancestor))

        with_env('GITHUB_SERVER_URL' => "file://#{@tmp}") { expect(fetch).to eq(0) }
        expect(git('rev-parse', '--is-shallow-repository')).to eq('true')
        expect { expect(select).to eq(0) }.to output("spec/base_spec.rb\nspec/source_spec.rb\n").to_stdout
      end

      it 'sends the token once without exposing it, and keeps the existing map when Git cannot fetch the commit' do
        dump_map(@base)
        encoded = ['x-access-token:test-token'].pack('m0')
        allow_maps([run(@ancestor)], [artifact])
        expect_download(202, archive(sha: @ancestor))
        arguments = []
        allow(Open3).to receive(:capture3).and_wrap_original do |original, *args, **options|
          arguments.concat(args.grep(String))
          original.call(*args, **options)
        end

        errors = nil
        request = answer_git_request('403 Forbidden') do |url|
          git('config', "http.#{url}/.extraheader", 'AUTHORIZATION: basic saved')
          with_env('GITHUB_SERVER_URL' => url, 'GIT_CONFIG_COUNT' => '1',
                   'GIT_CONFIG_KEY_0' => 'http.userAgent', 'GIT_CONFIG_VALUE_0' => 'configured-agent') do
            expect { expect(fetch).to eq(1) }.to output(satisfy { |text| errors = text }).to_stderr
          end
        end

        expect(request.first).to start_with('GET /example/app.git/info/refs')
        expect(request.grep(/\Aauthorization:/i)).to eq(["Authorization: Basic #{encoded}"])
        expect(request).to include('User-Agent: configured-agent')
        expect(errors).to match(/Cannot fetch map commit #{@ancestor}.*contents: read.*403/)
        expect(arguments).to include('fetch')
        [errors, arguments.join(' '), File.read(File.join(@root, '.git/config'))].each do |text|
          expect(text).not_to include('test-token')
          expect(text).not_to include(encoded)
        end
        expect(RailsTia::Map.load(config.map_path).commit_sha).to eq(@base)
      end

      it 'does not contact the host that a Git redirect leads to, and keeps the existing map' do
        dump_map(@base)
        allow_maps([run(@ancestor)], [artifact])
        expect_download(202, archive(sha: @ancestor))

        redirected = answer_git_request('403 Forbidden') do |target|
          location = "Location: #{target}/example/app.git/info/refs?service=git-upload-pack"
          answer_git_request('302 Found', location) do |url|
            with_env('GITHUB_SERVER_URL' => url) do
              expect { expect(fetch).to eq(1) }.to output(/Cannot fetch map commit #{@ancestor}/).to_stderr
            end
          end
        end

        expect(redirected).to be_empty
        expect(RailsTia::Map.load(config.map_path).commit_sha).to eq(@base)
      end
    end
  end

  it 'keeps a downloaded map out of subsequent local map generation in the same workspace' do
    allow_maps([run], [artifact])
    expect_download
    expect(fetch).to eq(0)
    expect(File.file?(File.join(config.map_fragment_dir, 'github-actions', 'github-actions-202.json.gz'))).to be(true)

    fragment = RailsTia::Map.new(generated_at: Time.now, commit_sha: @head)
    fragment.add('spec/base_spec.rb', ['lib/base.rb']).dump(File.join(config.map_fragment_dir, 'map-1.json.gz'))
    expect(cli.start(['map', 'merge', '--root', @root])).to eq(0)
    map = RailsTia::Map.load(config.map_path)
    expect(map.commit_sha).to eq(@head)
    expect(map.specs).to contain_exactly('spec/base_spec.rb')
  end

  it 'uses scheduled runs when configured' do
    write_config(event: 'schedule')
    allow_maps([run], [artifact], event: 'schedule')
    expect_download

    expect(fetch).to eq(0)
    expect { expect(select).to eq(0) }.to output("spec/source_spec.rb\n").to_stdout
  end

  it 'rejects an invalid workflow or event before contacting GitHub' do
    expect(RailsTia::Http).not_to receive(:new)

    write_config(workflow: '.github/workflows/rspec.yml')
    expect { expect(fetch).to eq(1) }.to output(/map_workflow/).to_stderr

    write_config(event: 'pull_request')
    expect { expect(fetch).to eq(1) }.to output(/map_event/).to_stderr
  end

  it 'uses the PR label, title, and head commit message to force the full suite with a fresh map' do
    RailsTia::Map.new(generated_at: Time.now, commit_sha: @base)
      .add('spec/source_spec.rb', ['lib/source.rb']).add('spec/base_spec.rb', ['lib/base.rb']).dump(config.map_path)
    write_event(labels: ['run-all'])
    expect { expect(select).to eq(0) }.to output("spec\n").to_stdout

    write_event
    expect { expect(select).to eq(0) }.to output("spec/source_spec.rb\n").to_stdout

    write_config(tokens: ['Rename source'])
    expect { expect(select).to eq(0) }.to output("spec\n").to_stdout

    write_config(tokens: ['[run all]'])
    write_event(title: 'Rename the source file [run all]')
    expect { expect(select).to eq(0) }.to output("spec\n").to_stdout.and output(/Full-run token found in title/).to_stderr
  end

  it 'rejects a pull request title that is not a string' do
    write_event(title: 42)
    expect { described_class.new(config).title }.to raise_error(described_class::Error, /Invalid title/)
  end

  it 'reads no title from an event without one' do
    File.write(ENV.fetch('GITHUB_EVENT_PATH'), JSON.generate(pull_request: { head: { sha: @head }, base: { sha: @base } }))
    expect(described_class.new(config).title).to be_nil
  end

  it 'keeps the Git adapter available for users who have not opted into GitHub Actions' do
    allow(RailsTia::Ci::Gitlab).to receive(:available?).and_return(false)
    expect(RailsTia::Ci.build(RailsTia::Configuration.new({})).class).to eq(RailsTia::Ci::Git)
  end

  it 'runs the full suite outside pull requests' do
    ENV['GITHUB_EVENT_NAME'] = 'push'
    expect(RailsTia::Http).not_to receive(:new)
    expect(fetch).to eq(0)
    expect { expect(select).to eq(0) }.to output("spec\n").to_stdout
  end

  it 'explains the depth required to check out the PR merge commit' do
    Dir.mktmpdir do |clone|
      git('clone', '-q', '--depth=1', "file://#{@root}", clone)
      adapter = described_class.new(RailsTia::Configuration.new({}, root: clone))
      expect { adapter.context }.to raise_error(described_class::Error, /fetch-depth: 2/)
    end
  end

  it 'reports an unexpected checkout as a failure without printing a selection' do
    git('checkout', '-q', '--detach', @base)
    expect do
      expect { expect(select).to eq(1) }.to output('').to_stdout
    end.to output(/Check out the GitHub pull request/).to_stderr
  end

  %i(no_run no_artifact other_run expired old incomplete load_error stale gone removed_during_download expired_during_download).each do |condition|
    it "clears the existing map and runs the full suite when the only map is #{condition}" do
      dump_map(@base)
      artifacts = case condition
                  when :no_run then nil
                  when :no_artifact then []
                  # A run that the list leaves out belongs to a fork, another workflow, or another event.
                  when :other_run then [artifact(run_id: 999), artifact(id: 203).merge('workflow_run' => nil)]
                  when :expired then [artifact(expired: true)]
                  when :old then [artifact(created_at: Time.now - (4 * 86_400))]
                  else [artifact]
                  end
      allow_maps(condition == :no_run ? [] : [run], artifacts)
      download = receive(:get).with("#{actions_path}/artifacts/202/zip")
      case condition
      when :incomplete then expect(http).to download.and_return(archive(&:mark_incomplete!))
      # RSpec runs no examples if a spec file fails to load.
      when :load_error then expect(http).to download.and_return(archive(empty: true, &:mark_incomplete!))
      when :stale then expect(http).to download.and_return(archive(time: Time.at(0)))
      when :gone then expect(http).to download.and_raise(RailsTia::Http::Gone, 'artifact returned 410')
      when :removed_during_download then expect_missing_download([artifact(id: 203)])
      when :expired_during_download then expect_missing_download([artifact(expired: true)])
      end

      expect { expect(fetch).to eq(0) }
        .to output(/No usable "rails-tia-map" artifact in the latest push runs of rspec\.yml on main/).to_stderr
      expect(File.exist?(config.map_path)).to be(false)
      expect { expect(select).to eq(0) }.to output("spec\n").to_stdout
    end
  end

  it 'preserves the existing map when the downloaded map names a different source commit' do
    RailsTia::Map.new(generated_at: Time.now, commit_sha: @base).add('spec/base_spec.rb', ['lib/base.rb']).dump(config.map_path)
    original_map = File.binread(config.map_path)
    allow_maps([run, run(@ancestor, id: 102)], [artifact, artifact(id: 201, run_id: 102)])
    expect_download(202, archive(sha: @head))

    expect { expect(fetch).to eq(1) }.to output(/unexpected source commit/).to_stderr
    expect(File.binread(config.map_path)).to eq(original_map)
  end

  {
    'an incomplete map of a different source commit' => -> { archive(sha: @head, &:mark_incomplete!) },
    'an incomplete map without a generation time' => -> { archive(time: nil, &:mark_incomplete!) },
    'a complete map without specs' => -> { archive(empty: true) },
  }.each do |description, body|
    it "preserves the existing map when the artifact contains #{description}" do
      dump_map(@base)
      original_map = File.binread(config.map_path)
      allow_maps([run], [artifact])
      expect_download(202, instance_exec(&body))

      expect { expect(fetch).to eq(1) }.to output(/Invalid map or unexpected source commit/).to_stderr
      expect(File.binread(config.map_path)).to eq(original_map)
    end
  end

  it 'preserves the map when a download returns 404 and its run still lists the artifact' do
    RailsTia::Map.new(generated_at: Time.now).add('spec/base_spec.rb', ['lib/base.rb']).dump(config.map_path)
    allow_maps([run], [artifact])
    expect_missing_download([artifact(id: 203), artifact])

    expect { expect(fetch).to eq(1) }.to output(/404/).to_stderr
    expect(File.exist?(config.map_path)).to be(true)
  end
end
