require 'digest'
require 'fileutils'
require 'json'
require 'securerandom'
require 'tempfile'
require 'time'
require 'zlib'
require 'rails_tia/ci_node'

module RailsTia
  class RunReport
    SCHEMA_VERSION = 1
    class Error < StandardError; end

    def self.for(type, config)
      path = ENV['RAILS_TIA_REPORT_DIR']
      new(type, config.absolute(path)) unless path.to_s.empty?
    end

    def self.load_selection(path)
      data = JSON.parse(File.read(path))
      valid = data.is_a?(Hash) && data['schema_version'] == SCHEMA_VERSION && data['type'] == 'select' &&
        data['report_id'].is_a?(String) && !data['report_id'].empty? &&
        [true, false].include?(data['full_run']) &&
        data['selected_specs'].is_a?(Array) && data['selected_specs'].all?(String) &&
        valid_prediction?(data['prediction'])
      raise Error, "Invalid selection report: #{path}" unless valid

      data
    rescue JSON::ParserError => e
      raise Error, "Invalid selection report: #{path}: #{e.message}"
    rescue SystemCallError, IOError => e
      raise Error, "Cannot read selection report #{path}: #{e.message}"
    end

    def self.valid_prediction?(prediction)
      prediction.nil? ||
        (prediction.is_a?(Hash) && prediction['specs'].is_a?(Array) && prediction['specs'].all?(String))
    end

    def initialize(type, directory)
      @type = type
      @directory = directory
      @timings = Hash.new(0.0)
      @id = SecureRandom.uuid
    end

    attr_reader :timings

    def measure(key)
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = yield
      @timings[key] += Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
      result
    end

    def merge_map(fragments, path, **validation)
      fragment_ids = []
      map = measure(:merge) do
        Map.merge_files(fragments, **validation) { |json| fragment_ids << Digest::SHA256.hexdigest(json) }
      end
      json = nil
      measure(:write_map) { map.dump(path) { |serialized| json = serialized } }
      write do
        counts = map.sources.to_h { |source| [source, map.specs_for(source).size] }
        {
          map_id: measure(:archive_map) { archive_map(json) }, map_commit_sha: map.commit_sha,
          generated_at: map.generated_at&.utc&.iso8601, map_run_id: map.run_id,
          fragment_ids: fragment_ids, fragment_count: fragments.size, complete: map.complete?,
          spec_count: map.specs.size, failed_spec_count: map.failed_specs.size,
          source_count: counts.size, edge_count: counts.values.sum,
          top_sources: counts.sort_by { |source, count| [-count, source] }.first(10).to_h,
        }
      end
      map
    end

    def write
      path = File.join(@directory, "#{@type}-#{@id}.json")
      data = {
        schema_version: SCHEMA_VERSION, type: @type, report_id: @id, recorded_at: Time.now.utc.iso8601(6),
        rails_tia_version: VERSION, commit_sha: RailsTia.commit_sha,
        repository: ENV['GITHUB_REPOSITORY'] || ENV['CI_PROJECT_PATH'] || circleci_repository,
        run_id: RailsTia.run_id, attempt: ENV['GITHUB_RUN_ATTEMPT'],
        job: ENV['GITHUB_JOB'] || ENV['CI_JOB_NAME'] || ENV['CIRCLE_JOB'],
        job_id: ENV['CI_JOB_ID'] || ENV['CIRCLE_BUILD_NUM'],
        node: CiNode.index, worker: ENV['TEST_ENV_NUMBER'], pid: Process.pid,
      }.merge(yield)
      data[:timings_seconds] = @timings unless @timings.empty?
      publish(path) { |file| file.write(JSON.generate(data)) }
      path
    rescue SystemCallError, IOError, Zlib::Error, JSON::GeneratorError, EncodingError => e
      warn "[rails_tia] Cannot save run report #{path}: #{e.message}"
      nil
    end

    private

    def circleci_repository
      names = ENV.values_at('CIRCLE_PROJECT_USERNAME', 'CIRCLE_PROJECT_REPONAME')
      names.join('/') if names.all?
    end

    def archive_map(json)
      id = Digest::SHA256.hexdigest(json)
      path = File.join(@directory, 'maps', "#{id}.json.gz")
      unless File.exist?(path)
        publish(path) do |file|
          gzip = Zlib::GzipWriter.new(file)
          gzip.mtime = 0
          gzip.write(json)
          gzip.finish
        end
      end
      id
    end

    def publish(path)
      dir = File.dirname(path)
      FileUtils.mkdir_p(dir)
      Tempfile.create('.rails-tia-', dir) do |file|
        file.binmode
        yield file
        file.chmod(0o644 & ~File.umask)
        file.close
        File.rename(file.path, path)
      end
    end
  end
end
