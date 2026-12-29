require 'rails_tia/http'
require 'socket'

RSpec.describe RailsTia::Http do
  subject(:http) { described_class.new(base_url: 'https://gitlab.example.test/api/v4', headers: { 'PRIVATE-TOKEN' => 'secret' }) }

  # Respond by request URI and record the headers sent to each one.
  def stub_responses(responses)
    requests = []
    connection = instance_double(Net::HTTP, 'ignore_eof=': false)
    allow(Net::HTTP).to receive(:start).and_yield(connection)
    # Like Net::HTTP#request, pass the response to a block when one is given.
    allow(connection).to receive(:request) do |request, &block|
      requests << { uri: request.uri.to_s, token: request['PRIVATE-TOKEN'] }
      responses.fetch(request.uri.to_s).call.tap { |response| block&.call(response) }
    end
    requests
  end

  def ok(body)
    Net::HTTPOK.new('1.1', '200', 'OK').tap do |response|
      allow(response).to receive(:body).and_return(body)
      allow(response).to receive(:read_body) { |&block| body.scan(/.{1,2}/m).each(&block) }
    end
  end

  def redirect(location)
    Net::HTTPFound.new('1.1', '302', 'Found').tap { |response| response['location'] = location }
  end

  def not_found(body)
    Net::HTTPNotFound.new('1.1', '404', 'Not Found').tap { |response| allow(response).to receive(:body).and_return(body) }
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

  describe '#download' do
    it 'streams the body to a file and drops the token on a cross-origin redirect' do
      requests = stub_responses(
        'https://gitlab.example.test/api/v4/jobs/1/artifacts/map.json.gz' => -> { redirect('https://cdn.example.test/m?sig=x') },
        'https://cdn.example.test/m?sig=x' => -> { ok('merged map') },
      )

      Dir.mktmpdir do |dir|
        path = File.join(dir, 'map.json.gz')
        expect(http.download('/jobs/1/artifacts/map.json.gz', path)).to eq(path)
        expect(File.binread(path)).to eq('merged map')
      end
      expect(requests.map { |request| request[:token] }).to eq(['secret', nil])
    end

    it 'reports failures with the original request URL and writes no file' do
      stub_responses(
        'https://gitlab.example.test/api/v4/jobs/1/artifacts/map.json.gz' => -> { redirect('https://cdn.example.test/m?sig=x') },
        'https://cdn.example.test/m?sig=x' => -> { not_found('<Error><Code>NoSuchKey</Code></Error>') },
      )

      Dir.mktmpdir do |dir|
        path = File.join(dir, 'map.json.gz')
        expect { http.download('/jobs/1/artifacts/map.json.gz', path) }.to raise_error(described_class::NotFound) { |error|
          expect(error.message).to include('/api/v4/jobs/1/artifacts/map.json.gz', '404')
          expect(error.message).not_to include('sig=x')
        }
        expect(File.exist?(path)).to be(false)
      end
    end
  end

  describe '#download with failures and same-origin redirects' do
    it 'keeps the token on a same-origin redirect' do
      requests = stub_responses(
        'https://gitlab.example.test/api/v4/old' => -> { redirect('/api/v4/new') },
        'https://gitlab.example.test/api/v4/new' => -> { ok('body') },
      )

      Dir.mktmpdir { |dir| http.download('/old', File.join(dir, 'body')) }
      expect(requests.map { |request| request[:token] }).to eq %w(secret secret)
    end

    it 'wraps network errors in Error' do
      allow(Net::HTTP).to receive(:start).and_raise(Errno::ECONNRESET)

      Dir.mktmpdir do |dir|
        expect { http.download('/jobs/1/artifacts', File.join(dir, 'a.zip')) }
          .to raise_error(described_class::Error, %r{GET https://gitlab.example.test/api/v4/jobs/1/artifacts failed: Errno::ECONNRESET})
      end
    end

    it 'keeps the body of a 404 response in the error and writes no file' do
      server = TCPServer.new('127.0.0.1', 0)
      thread = Thread.new do
        client = server.accept
        client.readpartial(4096)
        client.write("HTTP/1.1 404 Not Found\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"message\"}")
        client.close
      end
      local = described_class.new(base_url: "http://127.0.0.1:#{server.addr[1]}")

      Dir.mktmpdir do |dir|
        path = File.join(dir, 'map.json.gz')
        expect { local.download('/map.json.gz', path) }
          .to raise_error(described_class::NotFound) { |error| expect(error.body).to eq('{"message"}') }
        expect(File.exist?(path)).to be(false)
      end
    ensure
      thread&.join
      server&.close
    end

    it 'fails when the connection closes before Content-Length bytes arrive' do
      server = TCPServer.new('127.0.0.1', 0)
      # Answer every connection, since some net-http versions retry an idempotent GET once.
      thread = Thread.new do
        loop do
          client = server.accept
          client.readpartial(4096)
          client.write("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\nConnection: close\r\n\r\npartial")
          client.close
        end
      rescue IOError
        nil
      end
      local = described_class.new(base_url: "http://127.0.0.1:#{server.addr[1]}")

      Dir.mktmpdir do |dir|
        expect { local.download('/map.json.gz', File.join(dir, 'map.json.gz')) }
          .to raise_error(described_class::Error, /EOFError/)
      end
    ensure
      server&.close
      thread&.join
    end
  end

  it 'fails when redirects exceed the limit' do
    stub_responses('https://gitlab.example.test/api/v4/loop' => -> { redirect('/api/v4/loop') })

    expect { http.get('/loop') }.to raise_error(described_class::Error, /more than 5 redirects/)
  end

  [[Net::HTTPUnauthorized, '401'], [Net::HTTPForbidden, '403']].each do |response_class, code|
    it "raises Denied for #{code}" do
      stub_responses('https://gitlab.example.test/api/v4/pipelines' => -> { response_class.new('1.1', code, 'Denied') })

      expect { http.get('/pipelines') }.to raise_error(described_class::Denied, /denied: #{code}/)
    end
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
