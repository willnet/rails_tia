require 'rails_tia/cli'
require 'open3'
require 'zip'

RSpec.describe RailsTia::Ci::Gitlab do
  subject(:adapter) { described_class.new(config) }

  let(:config) { RailsTia::Configuration.new({}) }
  let(:http) { instance_double(RailsTia::Http) }

  before { allow(adapter).to receive(:http).and_return(http) }

  # Stub the environment only within each test rather than modifying ENV.
  def with_env(vars)
    original = vars.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    vars.each { |key, value| ENV[key] = value }
    yield
  ensure
    original.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  describe '#merge_request?' do
    it 'returns true only for merge request pipelines' do
      with_env('CI_PIPELINE_SOURCE' => 'merge_request_event') { expect(adapter).to be_merge_request }
      with_env('CI_PIPELINE_SOURCE' => 'push') { expect(adapter).not_to be_merge_request }
      with_env('CI_PIPELINE_SOURCE' => nil) { expect(adapter).not_to be_merge_request }
    end
  end

  describe '#labels' do
    it 'reads comma-separated labels supplied by GitLab without an API call' do
      with_env('CI_MERGE_REQUEST_LABELS' => 'bug, pipeline:run-all-rspec ,') do
        expect(adapter.labels).to eq %w(bug pipeline:run-all-rspec)
      end
    end

    it 'returns an empty list when no labels are set' do
      with_env('CI_MERGE_REQUEST_LABELS' => nil) { expect(adapter.labels).to eq [] }
    end
  end

  describe '#title' do
    it 'reads the merge request title into the context' do
      with_env('CI_PIPELINE_SOURCE' => 'push', 'CI_MERGE_REQUEST_TITLE' => 'Upgrade Rails [run all]') do
        expect(adapter.context.title).to eq('Upgrade Rails [run all]')
      end
      with_env('CI_PIPELINE_SOURCE' => 'push', 'CI_MERGE_REQUEST_TITLE' => nil) { expect(adapter.context.title).to be_nil }
    end
  end

  describe '#changed_files' do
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

    # base: the merge request's diff base. other: a change merged into the target by another merge request.
    # source: the merge request's own commit. merged: the merged results commit (first parent: other).
    around do |example|
      # Ignore the developer's global and system Git settings (hooks, signing, merge checks).
      with_env('GIT_CONFIG_GLOBAL' => File::NULL, 'GIT_CONFIG_NOSYSTEM' => '1') do
        Dir.mktmpdir { |tmp| build_repositories(tmp, example) }
      end
    end

    def build_repositories(tmp, example)
      @origin = File.join(tmp, 'origin')
      FileUtils.mkdir_p(@origin)
      git(@origin, 'init', '-q', '-b', 'main')
      # Gitaly serves any reachable commit by SHA; plain git needs this setting to do the same.
      git(@origin, 'config', 'uploadpack.allowAnySHA1InWant', 'true')
      @base = commit(@origin, 'base', { 'app/a.rb' => "a\n", 'app/b.rb' => "b\n", 'app/c.rb' => "c\n", 'app/x.rb' => "x\n" })
      @other = commit(@origin, 'other merge request', { 'app/x.rb' => "x2\n" })
      git(@origin, 'checkout', '-q', '-b', 'feature', @base)
      git(@origin, 'mv', 'app/c.rb', 'app/renamed.rb')
      @source = commit(@origin, 'feature', { 'app/a.rb' => "a2\n" }, remove: ['app/b.rb'])
      git(@origin, 'checkout', '-q', 'main')
      git(@origin, 'merge', '-q', '--no-ff', '-m', 'merge', 'feature')
      @merged = git(@origin, 'rev-parse', 'HEAD')
      @tmp = tmp
      example.run
    end

    def checkout(sha, depth: 1, branch: nil)
      dir = File.join(@tmp, "clone-#{sha[0, 7]}-#{depth || 'full'}")
      refs = branch ? ['--single-branch', '--branch', branch] : ['--no-single-branch']
      git(@tmp, 'clone', '-q', *(depth ? ["--depth=#{depth}"] : []), *refs, "file://#{@origin}", dir)
      git(dir, 'fetch', '-q', *(depth ? ["--depth=#{depth}"] : []), 'origin', sha)
      git(dir, 'checkout', '-q', sha)
      dir
    end

    def changed_files_in(dir, env)
      adapter = described_class.new(RailsTia::Configuration.new({}, root: dir))
      with_env({ 'CI_PIPELINE_SOURCE' => 'merge_request_event', 'CI_MERGE_REQUEST_PIPELINE_BASE_SHA' => nil,
                 'CI_MERGE_REQUEST_TARGET_BRANCH_SHA' => nil, 'CI_MERGE_REQUEST_DIFF_BASE_SHA' => nil }.merge(env)) do
        adapter.changed_files
      end
    end

    it 'fetches the diff base into a shallow clone and lists both sides of renames and deletions' do
      dir = checkout(@source)
      expect { git(dir, 'cat-file', '-e', "#{@base}^{commit}") }.to raise_error(/failed/)

      files = changed_files_in(dir, 'CI_COMMIT_SHA' => @source, 'CI_MERGE_REQUEST_DIFF_BASE_SHA' => @base)

      expect(files).to contain_exactly('app/a.rb', 'app/b.rb', 'app/c.rb', 'app/renamed.rb')
      expect(git(dir, 'rev-parse', '--is-shallow-repository')).to eq('true')
    end

    it 'compares a merged results commit with the target branch commit, not the diff base' do
      dir = checkout(@merged)
      env = { 'CI_COMMIT_SHA' => @merged, 'CI_MERGE_REQUEST_DIFF_BASE_SHA' => @base }

      expect(changed_files_in(dir, env.merge('CI_MERGE_REQUEST_TARGET_BRANCH_SHA' => @other)))
        .to contain_exactly('app/a.rb', 'app/b.rb', 'app/c.rb', 'app/renamed.rb')
      expect(changed_files_in(dir, env.merge('CI_MERGE_REQUEST_PIPELINE_BASE_SHA' => @other,
                                             'CI_MERGE_REQUEST_TARGET_BRANCH_SHA' => @base)))
        .to contain_exactly('app/a.rb', 'app/b.rb', 'app/c.rb', 'app/renamed.rb')
      # Without a target branch SHA, the diff base also covers the other merge request's change.
      expect(changed_files_in(dir, env)).to include('app/x.rb', 'app/a.rb')
    end

    it 'keeps a complete clone complete and needs no fetch when the base is present' do
      dir = checkout(@source, depth: nil)
      git(dir, 'remote', 'set-url', 'origin', File.join(@tmp, 'missing'))

      expect(changed_files_in(dir, 'CI_COMMIT_SHA' => @source, 'CI_MERGE_REQUEST_DIFF_BASE_SHA' => @base))
        .to include('app/a.rb')
      expect(git(dir, 'rev-parse', '--is-shallow-repository')).to eq('false')
    end

    it 'fetches a missing base into a complete clone without making it shallow' do
      dir = checkout(@source, depth: nil, branch: 'feature')
      expect { git(dir, 'cat-file', '-e', "#{@other}^{commit}") }.to raise_error(/failed/)

      expect(changed_files_in(dir, 'CI_COMMIT_SHA' => @source, 'CI_MERGE_REQUEST_TARGET_BRANCH_SHA' => @other))
        .to include('app/x.rb', 'app/a.rb')
      expect(git(dir, 'rev-parse', '--is-shallow-repository')).to eq('false')
    end

    it 'compares with the checked-out HEAD when CI_COMMIT_SHA is unset' do
      dir = checkout(@source)

      expect(changed_files_in(dir, 'CI_COMMIT_SHA' => nil, 'CI_MERGE_REQUEST_DIFF_BASE_SHA' => @base))
        .to contain_exactly('app/a.rb', 'app/b.rb', 'app/c.rb', 'app/renamed.rb')
    end

    it 'selects in a merge request pipeline without a job token or an API call' do
      dir = checkout(@source)
      File.write(File.join(dir, '.rails_tia.yml'), "ci:\n  adapter: gitlab\n")
      expect(Net::HTTP).not_to receive(:start)
      env = { 'CI_API_V4_URL' => 'https://gitlab.example.test/api/v4', 'CI_PROJECT_ID' => '42', 'CI_JOB_TOKEN' => nil,
              'CI_PIPELINE_SOURCE' => 'merge_request_event', 'CI_COMMIT_SHA' => @source,
              'CI_MERGE_REQUEST_DIFF_BASE_SHA' => @base, 'RAILS_TIA_REPORT_DIR' => nil }

      with_env(env) do
        expect { expect(RailsTia::Cli.start(['select', '--root', dir])).to eq(0) }.to output("spec\n").to_stdout
          .and output(/No coverage map available/).to_stderr
      end
    end

    it 'fails instead of returning no changes when the base commit cannot be fetched' do
      dir = checkout(@source)
      git(dir, 'remote', 'set-url', 'origin', File.join(@tmp, 'missing'))

      expect { changed_files_in(dir, 'CI_COMMIT_SHA' => @source, 'CI_MERGE_REQUEST_DIFF_BASE_SHA' => @base) }
        .to raise_error(RailsTia::Ci::Git::CommandError, /git fetch/)
    end

    it 'rejects a merge request pipeline without a usable base SHA' do
      dir = checkout(@source)

      expect { changed_files_in(dir, {}) }.to raise_error(RailsTia::Error, /sets none of/)
      ['--upload-pack=x', @base[0, 12]].each do |base|
        expect { changed_files_in(dir, 'CI_MERGE_REQUEST_DIFF_BASE_SHA' => base) }
          .to raise_error(RailsTia::Error, /CI_MERGE_REQUEST_DIFF_BASE_SHA is not a full commit SHA/)
      end
    end

    it 'rejects a CI_COMMIT_SHA that git could read as an option' do
      dir = checkout(@source)
      output = File.join(@tmp, 'written-by-git')

      expect { changed_files_in(dir, 'CI_COMMIT_SHA' => "--output=#{output}", 'CI_MERGE_REQUEST_DIFF_BASE_SHA' => @base) }
        .to raise_error(RailsTia::Error, /CI_COMMIT_SHA is not a full commit SHA/)
      expect(File.exist?(output)).to be(false)
    end

    it 'returns no changes outside merge request pipelines without running git' do
      expect(Open3).not_to receive(:capture3)
      with_env('CI_PIPELINE_SOURCE' => 'push') { expect(adapter.changed_files).to eq [] }
    end
  end

  describe 'fetching map fragments' do
    let(:pipeline) { { 'id' => 100, 'created_at' => '2026-09-08T00:00:00Z' } }

    before do
      allow(config).to receive(:gitlab_options).and_return(
        'map_ref' => 'master',
        'map_pipeline_source' => 'schedule',
        'map_pipeline_candidates' => 10,
        'map_job_name' => 'rails_tia_map',
        'map_artifact_path' => 'tmp/rails_tia/fragments',
      )
    end

    it 'fetches fragments from the matching job artifact archive' do
      with_env('CI_PROJECT_ID' => '42') do
        allow(http).to receive(:get_json)
          .with(a_string_including('/pipelines?ref=master')).and_return([pipeline])
        allow(http).to receive(:get_json)
          .with(a_string_including('/pipelines/100/jobs')).and_return(
            [
              { 'id' => 1, 'name' => 'rails_tia_map', 'status' => 'success', 'artifacts_file' => { 'filename' => 'artifacts.zip' } },
              { 'id' => 2, 'name' => 'rails_rubocop' },
            ],
            [],
          )

        archive = Zip::OutputStream.write_buffer do |zip|
          %w(map-3-1.json.gz map-3-2.json.gz).each do |name|
            zip.put_next_entry("tmp/rails_tia/fragments/#{name}")
            map = RailsTia::Map.new(generated_at: Time.now).add("spec/#{name}_spec.rb", ['lib/a.rb'])
            zip.write(JSON.generate(map.to_h))
          end
          zip.put_next_entry('other/report.xml')
          zip.write('<testsuite/>')
        end.string
        allow_download(http, '/projects/42/jobs/1/artifacts', archive)

        Dir.mktmpdir do |dir|
          saved = adapter.fetch_map_fragments(dir)

          expect(saved.map { |path| File.basename(path) })
            .to eq %w(job_1_0_map-3-1.json.gz job_1_1_map-3-2.json.gz)
          # Do not request artifacts for unrelated jobs.
          expect(http).not_to have_received(:download).with(a_string_including('/jobs/2/'), anything)
        end
      end
    end

    it 'encodes map_ref as a query parameter' do
      allow(config).to receive(:gitlab_options).and_return(
        config.gitlab_options.merge('map_ref' => 'release/1.0+hotfix#2'),
      )
      with_env('CI_PROJECT_ID' => '42') do
        expect(http).to receive(:get_json)
          .with(a_string_including('/pipelines?ref=release%2F1.0%2Bhotfix%232&')).and_return([])

        Dir.mktmpdir do |dir|
          expect { adapter.fetch_map_fragments(dir) }.to output.to_stderr
        end
      end
    end

    it 'returns an empty list when no map pipeline exists so selection falls back to a full run' do
      with_env('CI_PROJECT_ID' => '42') do
        allow(http).to receive(:get_json).with(a_string_including('/pipelines?')).and_return([])

        Dir.mktmpdir do |dir|
          expect { @saved = adapter.fetch_map_fragments(dir) }
            .to output(/No map-generation pipeline found/).to_stderr
          expect(@saved).to eq []
        end
      end
    end
  end
end
