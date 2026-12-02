require 'rails_tia/cli'

RSpec.describe 'GitLab API authentication' do
  around do |example|
    values = { 'CI_API_V4_URL' => 'https://gitlab.example.test/api/v4', 'CI_PROJECT_ID' => '42',
               'CI_MERGE_REQUEST_IID' => '7', 'CI_PIPELINE_SOURCE' => 'merge_request_event',
               'CI_JOB_TOKEN' => 'secret-job-token', 'RAILS_TIA_GITLAB_TOKEN' => 'secret-api-token' }
    original = values.keys.to_h { |key| [key, ENV[key]] }
    values.each { |key, value| ENV[key] = value }
    with_project(['spec/a_spec.rb']) do |root|
      @root = root
      File.write(File.join(root, '.rails_tia.yml'), "ci:\n  adapter: gitlab\n  gitlab:\n    map_job_name: rails_tia_map\n")
      example.run
    end
  ensure
    original.each { |key, value| ENV[key] = value }
  end

  def cli(*arguments)
    RailsTia::Cli.start([*arguments, '--root', @root])
  end

  it 'identifies the required variable and permissions without making a request when only JOB-TOKEN is available' do
    ENV.delete('RAILS_TIA_GITLAB_TOKEN')
    expect(Net::HTTP).not_to receive(:start)
    expect { expect(cli('select')).to eq(1) }
      .to output(/RAILS_TIA_GITLAB_TOKEN.*read_api/).to_stderr
  end

  it 'requires an API token for map fetch and preserves the existing map' do
    ENV['RAILS_TIA_GITLAB_TOKEN'] = ''
    config = RailsTia::Configuration.load(root: @root)
    map = RailsTia::Map.new(generated_at: Time.now).add('spec/a_spec.rb', ['lib/a.rb'])
    map.dump(config.map_path)
    original = File.binread(config.map_path)
    expect(Net::HTTP).not_to receive(:start)
    expect { expect(cli('map', 'fetch')).to eq(1) }.to output(/read_api/).to_stderr
    expect(File.binread(config.map_path)).to eq(original)
  end

  it 'sets PRIVATE-TOKEN on merge request diff requests' do
    response = Net::HTTPOK.new('1.1', '200', 'OK')
    allow(response).to receive(:body).and_return('[{"old_path":"lib/a.rb","new_path":"lib/b.rb"}]')
    connection = instance_double(Net::HTTP)
    expect(Net::HTTP).to receive(:start).and_yield(connection)
    expect(connection).to receive(:request) do |request|
      expect(request['PRIVATE-TOKEN']).to eq('secret-api-token')
      expect(request['JOB-TOKEN']).to be_nil
      expect(request.path).to include('/projects/42/merge_requests/7/diffs')
      response
    end
    adapter = RailsTia::Ci::Gitlab.new(RailsTia::Configuration.load(root: @root))
    expect(adapter.changed_files).to contain_exactly('lib/a.rb', 'lib/b.rb')
  end

  [['401', Net::HTTPUnauthorized], ['403', Net::HTTPForbidden], ['404', Net::HTTPNotFound]].each do |code, response_class|
    it "exits with a nonzero status for #{response_class} without disclosing the token" do
      response = response_class.new('1.1', code, 'Denied')
      connection = instance_double(Net::HTTP, request: response)
      allow(Net::HTTP).to receive(:start).and_yield(connection)
      diagnostic = nil
      allow_any_instance_of(RailsTia::Cli).to receive(:warn) { |_cli, message| diagnostic = message }
      expect { expect(cli('select')).to eq(1) }.to output('').to_stdout
      expect(diagnostic).to include(code)
      expect(diagnostic).not_to include('secret-api-token', 'secret-job-token')
    end
  end
  [Net::HTTPUnauthorized, Net::HTTPForbidden].each do |response_class|
    it "reports #{response_class} when fetching artifacts and preserves the existing map" do
      config = RailsTia::Configuration.load(root: @root)
      RailsTia::Map.new.add('spec/a_spec.rb', ['lib/a.rb']).dump(config.map_path)
      original = File.binread(config.map_path)
      connection = instance_double(Net::HTTP, 'ignore_eof=': false)
      allow(Net::HTTP).to receive(:start).and_yield(connection)
      respond = lambda do |path|
        case path
        when /\/pipelines\?/
          Net::HTTPOK.new('1.1', '200', 'OK').tap { |ok| allow(ok).to receive(:body).and_return('[{"id":100}]') }
        when /\/jobs\?/
          Net::HTTPOK.new('1.1', '200', 'OK').tap do |ok|
            allow(ok).to receive(:body).and_return('[{"id":1,"name":"rails_tia_map","status":"success","artifacts_file":{"filename":"artifacts.zip"}}]')
          end
        else
          response_class.new('1.1', response_class == Net::HTTPUnauthorized ? '401' : '403', 'Denied')
        end
      end
      # Like Net::HTTP#request, pass the response to a block when one is given.
      allow(connection).to receive(:request) do |request, &block|
        respond.call(request.path).tap { |response| block&.call(response) }
      end
      expect { expect(cli('map', 'fetch')).to eq(1) }.to output(/Denied/).to_stderr
      expect(File.binread(config.map_path)).to eq(original)
    end
  end

end
