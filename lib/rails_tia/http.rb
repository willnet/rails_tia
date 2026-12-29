require 'json'
require 'net/http'
require 'openssl'
require 'uri'

module RailsTia
  # Minimal GET client for CI APIs.
  class Http
    OPEN_TIMEOUT_SECONDS = 10
    READ_TIMEOUT_SECONDS = 30
    MAX_REDIRECTS = 5

    # Wrap transport exceptions in Error so callers can handle failures at the job level.
    NETWORK_ERRORS = [
      Timeout::Error, # Parent of Net::OpenTimeout and Net::ReadTimeout.
      SystemCallError, # Parent of errors such as Errno::ECONNRESET and Errno::ECONNREFUSED.
      SocketError,
      IOError,
      OpenSSL::SSL::SSLError,
    ].freeze

    class Error < StandardError; end

    # Indicates a missing artifact, such as an expired artifact or a nonexistent process filename.
    # Distinguish this from transient transport failures when deciding whether to stop fetching.
    class NotFound < Error
      # The response body, in which an API can tell why it answered 404.
      attr_reader :body

      def initialize(message = nil, body: nil)
        super(message)
        @body = body
      end
    end
    class Gone < Error; end
    # 401 or 403: the credentials were rejected or lack permission.
    class Denied < Error; end

    def initialize(base_url:, headers: {})
      @base_url = base_url.to_s.chomp('/')
      @headers = headers
    end

    # Report errors with the requested URI, not a redirect target, to keep signed CDN URLs out of CI logs.
    def get(path)
      uri = URI.parse("#{@base_url}#{path}")
      response = follow_redirects(uri) { |target, headers| perform(target, headers) }
      check_response!(uri, response)
      response.body
    rescue *NETWORK_ERRORS => e
      raise Error, "GET #{uri} failed: #{e.class}: #{e.message}"
    end

    def get_json(path)
      JSON.parse(get(path))
    end

    # Stream the response body to a file so large artifacts are not held in memory.
    def download(path, destination)
      uri = URI.parse("#{@base_url}#{path}")
      follow_redirects(uri) do |target, headers|
        stream(target, headers) do |response|
          next if response.is_a?(Net::HTTPRedirection)

          check_response!(uri, response)
          File.open(destination, 'wb') { |file| response.read_body { |chunk| file.write(chunk) } }
        end
      end
      destination
    rescue *NETWORK_ERRORS => e
      raise Error, "GET #{uri} failed: #{e.class}: #{e.message}"
    end

    private

    def check_response!(uri, response)
      if response.is_a?(Net::HTTPNotFound)
        raise NotFound.new("GET #{uri} not found: #{response.code} #{response.message}", body: response.body)
      end
      raise Gone, "GET #{uri} gone: #{response.code} #{response.message}" if response.is_a?(Net::HTTPGone)
      if response.is_a?(Net::HTTPUnauthorized) || response.is_a?(Net::HTTPForbidden)
        raise Denied, "GET #{uri} denied: #{response.code} #{response.message}"
      end
      raise Error, "GET #{uri} failed: #{response.code} #{response.message}" unless response.is_a?(Net::HTTPSuccess)
    end

    # GitLab.com may redirect artifact downloads through a CDN.
    # The block performs one request and returns its response.
    def follow_redirects(uri)
      target = uri
      headers = @headers
      (MAX_REDIRECTS + 1).times do
        response = yield(target, headers)
        return response unless response.is_a?(Net::HTTPRedirection)

        location = response['location']
        raise Error, "GET #{uri} failed: #{response.code} without a Location header" if location.to_s.empty?

        next_target = URI.join(target.to_s, location)
        raise Error, "GET #{uri} failed: redirected to a non-HTTP location" unless next_target.is_a?(URI::HTTP)

        # Never forward the API token to another origin, such as object storage with signed URLs.
        headers = {} unless origin(next_target) == origin(target)
        target = next_target
      end
      raise Error, "GET #{uri} failed: more than #{MAX_REDIRECTS} redirects"
    rescue URI::Error => e
      raise Error, "GET #{uri} failed: invalid redirect location: #{e.message}"
    end

    def origin(uri) = [uri.scheme, uri.host, uri.port]

    def perform(uri, headers)
      start(uri) { |http| http.request(build_request(uri, headers)) }
    end

    # Fail on a body shorter than Content-Length instead of saving a truncated file.
    def stream(uri, headers, &block)
      start(uri) do |http|
        http.ignore_eof = false
        http.request(build_request(uri, headers), &block)
      end
    end

    def build_request(uri, headers)
      request = Net::HTTP::Get.new(uri)
      headers.each { |key, value| request[key] = value }
      request
    end

    def start(uri, &block)
      options = {
        use_ssl: uri.scheme == 'https',
        open_timeout: OPEN_TIMEOUT_SECONDS,
        read_timeout: READ_TIMEOUT_SECONDS,
      }
      Net::HTTP.start(uri.host, uri.port, **options, &block)
    end
  end
end
