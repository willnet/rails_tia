require 'rails_tia/http'

RSpec.describe RailsTia::Http do
  subject(:http) { described_class.new(base_url: 'https://gitlab.example.test/api/v4', headers: { 'PRIVATE-TOKEN' => 'secret' }) }

  # Respond by request URI and record the headers sent to each one.
  def stub_responses(responses)
    requests = []
    connection = instance_double(Net::HTTP)
    allow(Net::HTTP).to receive(:start).and_yield(connection)
    allow(connection).to receive(:request) do |request|
      requests << { uri: request.uri.to_s, token: request['PRIVATE-TOKEN'] }
      responses.fetch(request.uri.to_s).call
    end
    requests
  end

  def ok(body)
    Net::HTTPOK.new('1.1', '200', 'OK').tap { |response| allow(response).to receive(:body).and_return(body) }
  end

  def redirect(location)
    Net::HTTPFound.new('1.1', '302', 'Found').tap { |response| response['location'] = location }
  end

  it 'follows a CDN redirect without forwarding the token to another origin' do
    requests = stub_responses(
      'https://gitlab.example.test/api/v4/jobs/1/artifacts' => -> { redirect('https://cdn.example.test/a.zip?sig=x') },
      'https://cdn.example.test/a.zip?sig=x' => -> { ok('zip') },
    )

    expect(http.get('/jobs/1/artifacts')).to eq('zip')
    expect(requests).to eq [
      { uri: 'https://gitlab.example.test/api/v4/jobs/1/artifacts', token: 'secret' },
      { uri: 'https://cdn.example.test/a.zip?sig=x', token: nil },
    ]
  end

  it 'retains the token on a relative redirect to the same origin' do
    requests = stub_responses(
      'https://gitlab.example.test/api/v4/old' => -> { redirect('/api/v4/new') },
      'https://gitlab.example.test/api/v4/new' => -> { ok('body') },
    )

    expect(http.get('/old')).to eq('body')
    expect(requests.map { |request| request[:token] }).to eq %w(secret secret)
  end

  it 'reports redirect failures with the original request URL and omits the signed URL' do
    stub_responses(
      'https://gitlab.example.test/api/v4/jobs/1/artifacts' => -> { redirect('https://cdn.example.test/a.zip?sig=x') },
      'https://cdn.example.test/a.zip?sig=x' => -> { Net::HTTPForbidden.new('1.1', '403', 'Forbidden') },
    )

    expect { http.get('/jobs/1/artifacts') }.to raise_error(described_class::Error) { |error|
      expect(error.message).to include('/api/v4/jobs/1/artifacts', '403')
      expect(error.message).not_to include('sig=x')
    }
  end

  it 'fails when redirects exceed the limit' do
    stub_responses('https://gitlab.example.test/api/v4/loop' => -> { redirect('/api/v4/loop') })

    expect { http.get('/loop') }.to raise_error(described_class::Error, /more than 5 redirects/)
  end

  it 'raises a distinct error for 410 Gone' do
    stub_responses('https://gitlab.example.test/api/v4/artifact' => -> { Net::HTTPGone.new('1.1', '410', 'Gone') })

    expect { http.get('/artifact') }.to raise_error(described_class::Gone, /410 Gone/)
  end

  ['', 'ftp://cdn.example.test/a.zip', 'http://[invalid'].each do |location|
    it "rejects an invalid Location header (#{location.inspect})" do
      stub_responses('https://gitlab.example.test/api/v4/jobs/1/artifacts' => -> { redirect(location) })

      expect { http.get('/jobs/1/artifacts') }.to raise_error(described_class::Error, %r{/jobs/1/artifacts})
    end
  end

  it 'wraps network errors in Error' do
    allow(Net::HTTP).to receive(:start).and_raise(Errno::ECONNRESET)

    expect { http.get('/projects') }.to raise_error(described_class::Error, /ECONNRESET/)
  end
end
