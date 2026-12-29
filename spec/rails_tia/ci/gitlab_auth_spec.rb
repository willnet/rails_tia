require 'rails_tia/cli'

RSpec.describe 'GitLab API authentication' do
  around do |example|
    values = { 'CI_API_V4_URL' => 'https://gitlab.example.test/api/v4', 'CI_PROJECT_ID' => '42',
               'CI_PIPELINE_SOURCE' => 'merge_request_event', 'CI_MERGE_REQUEST_DIFF_BASE_SHA' => 'a' * 40,
               'CI_JOB_TOKEN' => 'secret-job-token',
               'RAILS_TIA_GITLAB_TOKEN' => 'leftover-api-token' }
    original = values.keys.to_h { |key| [key, ENV[key]] }
    values.each { |key, value| ENV[key] = value }
    with_project(['spec/a_spec.rb']) do |root|
      @root = root
      File.write(File.join(root, '.rails_tia.yml'), "ci:\n  adapter: gitlab\n  gitlab:\n    map_job_name: rails_tia_map\n")
      @config = RailsTia::Configuration.load(root: @root)
      RailsTia::Map.new.add('spec/a_spec.rb', ['lib/a.rb']).dump(@config.map_path)
      @original_map = File.binread(@config.map_path)
      example.run
    end
  ensure
    original.each { |key, value| ENV[key] = value }
  end

  def cli(*arguments)
    RailsTia::Cli.start([*arguments, '--root', @root])
  end

  def ok(body)
    Net::HTTPOK.new('1.1', '200', 'OK').tap { |response| allow(response).to receive(:body).and_return(body) }
  end

  # Answer by request path, record each request, and pass the response to a block like Net::HTTP#request.
  def stub_gitlab(&respond)
    requests = []
    connection = instance_double(Net::HTTP, 'ignore_eof=': false)
    allow(Net::HTTP).to receive(:start).and_yield(connection)
    allow(connection).to receive(:request) do |request, &block|
      requests << request
      respond.call(request.path).tap { |response| block&.call(response) }
    end
    requests
  end

  def denied(code)
    (code == '401' ? Net::HTTPUnauthorized : Net::HTTPForbidden).new('1.1', code, 'Denied')
  end

  def not_found(message)
    Net::HTTPNotFound.new('1.1', '404', 'Not Found')
      .tap { |response| allow(response).to receive(:body).and_return(JSON.generate('message' => message)) }
  end

  it 'sends only the job token and ignores a leftover RAILS_TIA_GITLAB_TOKEN' do
    requests = stub_gitlab { ok('[]') }

    expect { expect(cli('map', 'fetch')).to eq(0) }.to output(/No map-generation pipeline found/).to_stderr
    expect(requests).not_to be_empty
    expect(requests.map { |request| request['JOB-TOKEN'] }).to all(eq('secret-job-token'))
    expect(requests.map { |request| request['PRIVATE-TOKEN'] }).to all(be_nil)
  end

  it 'requires CI_JOB_TOKEN for map fetch and preserves the existing map' do
    ENV.delete('CI_JOB_TOKEN')
    expect(Net::HTTP).not_to receive(:start)

    expect { expect(cli('map', 'fetch')).to eq(1) }.to output(/requires CI_JOB_TOKEN/).to_stderr
    expect(File.binread(@config.map_path)).to eq(@original_map)
  end

  [['401', /denied: 401/], ['403', /denied: 403/], ['404', /not found: 404/]].each do |code, status|
    it "explains the GitLab version and permissions when listing pipelines returns #{code}" do
      stub_gitlab { code == '404' ? not_found('404 Project Not Found') : denied(code) }

      expect { expect(cli('map', 'fetch')).to eq(1) }
        .to output(a_string_matching(status).and(a_string_including('GitLab 18.3', 'READ_PIPELINES and READ_JOBS'))).to_stderr
      expect(File.binread(@config.map_path)).to eq(@original_map)
    end
  end

  it 'explains the job token permissions when listing jobs is denied' do
    stub_gitlab { |path| path.include?('/pipelines?') ? ok('[{"id":100}]') : denied('403') }

    expect { expect(cli('map', 'fetch')).to eq(1) }
      .to output(a_string_including('Cannot list jobs of pipeline 100', 'READ_PIPELINES and READ_JOBS')).to_stderr
    expect(File.binread(@config.map_path)).to eq(@original_map)
  end

  %w(401 403).each do |code|
    it "explains the job token permissions when an artifact download returns #{code}" do
      jobs = '[{"id":1,"name":"rails_tia_map","status":"success","artifacts_file":{"filename":"artifacts.zip"}}]'
      stub_gitlab do |path|
        if path.include?('/pipelines?') then ok('[{"id":100}]')
        elsif path.include?('/jobs?') then ok(jobs)
        else denied(code)
        end
      end

      expect { expect(cli('map', 'fetch')).to eq(1) }
        .to output(a_string_including("Cannot fetch artifacts for rails_tia_map: GET https://gitlab.example.test/api/v4/projects/42/jobs/1/artifacts denied: #{code}",
                                      'GitLab 18.3')).to_stderr
      expect(File.binread(@config.map_path)).to eq(@original_map)
    end
  end

  context 'when an artifact download returns 404' do
    # Two pipelines with one map job each.
    def stub_artifacts(message)
      stub_gitlab do |path|
        if path.include?('/pipelines?') then ok('[{"id":101},{"id":100}]')
        elsif path.include?('/jobs?')
          ok(%([{"id":#{path[%r{/pipelines/(\d+)/}, 1]},"name":"rails_tia_map","status":"success","artifacts_file":{"filename":"artifacts.zip"}}]))
        else not_found(message)
        end
      end
    end

    def downloads(requests) = requests.map(&:path).grep(%r{/artifacts})

    ['', "    map_artifact_path: tmp/rails_tia/node-map.json.gz\n"].each do |option|
      it "names the required plan and tries no other pipeline if GitLab hides the project (#{option.strip.inspect})" do
        File.write(File.join(@root, '.rails_tia.yml'), option, mode: 'a')
        requests = stub_artifacts('404 Project Not Found')

        expect { expect(cli('map', 'fetch')).to eq(1) }
          .to output(a_string_matching(/^\[rails_tia\] Cannot fetch .*rails_tia_map: GET .* not found: 404 Not Found\. rails_tia requires GitLab Premium or Ultimate/)).to_stderr
        expect(downloads(requests).size).to eq(1)
        expect(File.binread(@config.map_path)).to eq(@original_map)
      end

      it "skips the pipelines if only the artifacts are missing (#{option.strip.inspect})" do
        File.write(File.join(@root, '.rails_tia.yml'), option, mode: 'a')
        requests = stub_artifacts('404 Not Found')

        expect { expect(cli('map', 'fetch')).to eq(0) }
          .to output(a_string_including('No usable map in the 2 map-generation pipelines checked')
            .and(a_string_matching(/\A(?!.*Premium)/m))).to_stderr
        expect(downloads(requests).size).to eq(2)
      end
    end
  end

  it 'does not disclose the job token in diagnostics' do
    stub_gitlab { denied('401') }
    diagnostic = nil
    allow_any_instance_of(RailsTia::Cli).to receive(:warn) { |_cli, message| diagnostic = message }

    expect(cli('map', 'fetch')).to eq(1)
    expect(diagnostic).to include('401')
    expect(diagnostic).not_to include('secret-job-token', 'leftover-api-token')
  end
end
