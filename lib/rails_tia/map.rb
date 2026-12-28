require 'fileutils'
require 'json'
require 'set'
require 'stringio'
require 'time'
require 'zlib'

module RailsTia
  # Map spec files to the source files they execute.
  #
  # Queries always go from changed sources to affected specs,
  # so store dependencies as a reverse index: source -> Set(spec).
  class Map
    # Version 2 added complete and failed_specs. Readers of version 1 ignore unknown fields and would trust an
    # incomplete map, so they must reject the new version.
    FORMAT_VERSION = 2
    READABLE_VERSIONS = [1, FORMAT_VERSION].freeze

    class FormatError < StandardError; end

    # The CI node and process that collected a fragment. parallel_tests leaves TEST_ENV_NUMBER empty
    # for its first process, so that process and a run without parallel_tests both count as process 1.
    Worker = Struct.new(:node, :process) do
      def self.current(env = ENV)
        node = env['CI_NODE_INDEX'].to_s
        process = env['TEST_ENV_NUMBER'].to_s
        new(node.empty? ? nil : node, process.empty? ? '1' : process)
      end

      def to_s
        node ? "node #{node} process #{process}" : "process #{process}"
      end
    end

    attr_reader :generated_at, :commit_sha, :run_id, :failed_specs
    # Only fragments identify a worker. A merged map describes several.
    attr_accessor :worker

    class << self
      # Report corrupted files, such as truncated gzip or JSON, as FormatError with the path
      # so that the CLI can fail with a diagnostic instead of a backtrace.
      def load(path)
        json = read_json(path)
        map = new
        map.load_hash(JSON.parse(json))
        yield json if block_given?
        map
      rescue FormatError, JSON::ParserError, Zlib::Error => e
        raise FormatError, "Invalid map file: #{path}: #{e.message}"
      end

      # Merge fragments produced by parallel_tests processes and CI nodes.
      # Start from the first fragment, because merging into a blank map would drop its run_id.
      def merge_files(paths, expected_workers: nil, **validation, &on_fragment)
        merged = paths.reduce(nil) do |map, path|
          fragment = load(path, &on_fragment)
          fragment.validate_fragment!(path, **validation) unless validation.empty?
          expected_workers&.add(fragment, path)
          next fragment if map.nil?

          begin
            map.merge!(fragment)
          rescue FormatError => e
            raise FormatError, "Cannot merge #{path}: #{e.message}"
          end
        end
        expected_workers&.verify_complete!
        (merged || new).tap { |map| map.worker = nil }
      end

      private

      def read_json(path)
        raw = File.binread(path)
        gzipped?(raw) ? Zlib::GzipReader.new(StringIO.new(raw)).read : raw
      end

      # Detect gzip using its magic bytes rather than the filename extension.
      # CI artifact transfer paths may not preserve extensions.
      def gzipped?(raw)
        raw.getbyte(0) == 0x1f && raw.getbyte(1) == 0x8b
      end
    end

    def initialize(generated_at: nil, commit_sha: nil, run_id: nil, worker: nil)
      @specs = Set.new
      @failed_specs = Set.new
      @complete = true
      @edges = {}
      @generated_at = generated_at
      @commit_sha = commit_sha
      @run_id = run_id
      @worker = worker
    end

    def add(spec, sources)
      @specs << spec
      sources.each do |source|
        (@edges[source] ||= Set.new) << spec
      end
      self
    end

    def specs_for(source)
      @edges[source] || Set.new
    end

    def unmapped_specs(discovered)
      discovered.reject { |spec| @specs.include?(spec) }
    end

    def known_source?(source)
      @edges.key?(source)
    end

    def specs
      @specs
    end

    def sources
      @edges.keys
    end

    def empty?
      @specs.empty?
    end

    # Fragments from different commits describe different code, so refuse to label them as one commit.
    # A fragment without a commit, such as one collected outside CI, is accepted.
    def merge!(other)
      if @commit_sha && other.commit_sha && @commit_sha != other.commit_sha
        raise FormatError, "commit_sha mismatch: #{@commit_sha} and #{other.commit_sha}"
      end

      @complete &&= other.complete?
      # Another fragment may have run the same spec without a failure, but possibly only some of its examples.
      @failed_specs.merge(other.failed_specs)
      @specs.merge(other.specs)
      other.sources.each do |source|
        (@edges[source] ||= Set.new).merge(other.specs_for(source))
      end
      # Use the oldest fragment timestamp to keep freshness checks conservative.
      @generated_at = [@generated_at, other.generated_at].compact.min
      @commit_sha ||= other.commit_sha
      # Unlike the commit, a missing run ID means the map is not entirely from one CI run.
      @run_id = nil unless @run_id == other.run_id
      self
    end

    def validate_fragment!(path, max_age_days:, expected_commit:)
      raise FormatError, "Incomplete map fragment: #{path}" unless complete?
      raise FormatError, "Empty map fragment: #{path}" if empty?
      raise FormatError, "Invalid or stale map fragment: #{path}" if stale?(max_age_days: max_age_days)
      if expected_commit && commit_sha != expected_commit
        raise FormatError, "Map fragment does not match the source commit: #{path}"
      end
    end

    # An interrupted run or a collection error can leave any spec without some of its dependencies.
    def mark_incomplete!
      @complete = false
      self
    end

    def complete? = @complete

    # A spec stops recording dependencies where it fails, so the recorded ones cannot rule it out.
    def mark_failed(specs)
      @specs.merge(specs)
      @failed_specs.merge(specs)
      self
    end

    # Treat an unknown generation timestamp as stale to stay conservative.
    def stale?(max_age_days:, now: Time.now)
      return true if @generated_at.nil?

      now - @generated_at > max_age_days * 24 * 60 * 60
    end

    def dump(path)
      json = JSON.generate(to_h)
      FileUtils.mkdir_p(File.dirname(path))
      if path.end_with?('.gz')
        File.open(path, 'wb') { |f| Zlib::GzipWriter.wrap(f) { |gz| gz.write(json) } }
      else
        File.write(path, json)
      end
      yield json if block_given?
      path
    end

    def to_h
      spec_list = @specs.to_a.sort
      spec_index = spec_list.each_with_index.to_h
      source_list = @edges.keys.sort

      metadata = {
        'format_version' => FORMAT_VERSION,
        'generated_at' => @generated_at&.utc&.iso8601,
        'commit_sha' => @commit_sha,
        'run_id' => @run_id,
        'complete' => @complete,
        'failed_specs' => @failed_specs.sort,
      }
      # Omit the key for merged maps so their map IDs match those of maps written without worker support.
      metadata['worker'] = { 'node' => @worker.node, 'process' => @worker.process } if @worker
      metadata.merge(
        'specs' => spec_list,
        'sources' => source_list,
        'edges' => source_list.map { |source| @edges[source].map { |spec| spec_index[spec] }.sort },
      )
    end

    def load_hash(hash)
      raise FormatError, 'map must be an object' unless hash.is_a?(Hash)

      version = hash['format_version']
      raise FormatError, "unsupported format_version: #{version.inspect}" unless READABLE_VERSIONS.include?(version)

      spec_list = hash['specs']
      source_list = hash['sources']
      edges = hash['edges']
      valid_paths = [spec_list, source_list].all? do |paths|
        paths.is_a?(Array) && paths.all? { |path| path.is_a?(String) } && paths.uniq.size == paths.size
      end
      unless valid_paths
        raise FormatError, 'specs and sources must be arrays of unique strings'
      end
      valid_edges = edges.is_a?(Array) && edges.size == source_list.size && edges.all? do |ids|
        ids.is_a?(Array) && ids.all? { |id| id.is_a?(Integer) && id >= 0 && id < spec_list.size }
      end
      unless valid_edges
        raise FormatError, 'edges must contain one array of valid spec indices per source'
      end

      complete, failed_specs = version == 1 ? [true, []] : hash.values_at('complete', 'failed_specs')
      raise FormatError, "invalid complete: #{complete.inspect}" unless [true, false].include?(complete)
      unless failed_specs.is_a?(Array) && (failed_specs - spec_list).empty?
        raise FormatError, 'failed_specs must be an array of paths listed in specs'
      end

      @complete = complete
      @failed_specs = Set.new(failed_specs)
      @specs = Set.new(spec_list)
      @edges = {}
      source_list.each_with_index do |source, i|
        @edges[source] = Set.new(edges[i].map { |id| spec_list[id] })
      end
      @generated_at = parse_time(hash['generated_at'])
      @commit_sha = hash['commit_sha']
      run_id = hash['run_id']
      raise FormatError, "invalid run_id: #{run_id.inspect}" unless run_id.nil? || run_id.is_a?(String)

      @run_id = run_id
      @worker = parse_worker(hash['worker'])
      self
    end

    private

    def parse_worker(value)
      return nil if value.nil?

      node, process = value.values_at('node', 'process') if value.is_a?(Hash)
      unless (node.nil? || node.is_a?(String)) && process.is_a?(String)
        raise FormatError, "invalid worker: #{value.inspect}"
      end

      Worker.new(node, process)
    end

    def parse_time(value)
      return nil if value.nil?

      Time.iso8601(value)
    rescue ArgumentError, TypeError
      raise FormatError, "invalid generated_at: #{value.inspect}"
    end
  end
end
