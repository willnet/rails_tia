require 'rails_tia/map'

module RailsTia
  # Check that parallel collection produced one fragment from every expected CI node and process,
  # all from the same CI run. Counting fragments is not enough: a missing fragment and a duplicate
  # would cancel out.
  class ExpectedWorkers
    # commit_sha and run_id describe the merging job. Pass nil when it runs outside CI.
    def initialize(nodes:, processes:, commit_sha: nil, run_id: nil)
      @expected = nodes.product((1..processes).map(&:to_s)).map { |node, process| Map::Worker.new(node, process) }
      @current = { commit_sha: commit_sha, run_id: run_id }
      @paths = {}
    end

    def add(fragment, path)
      worker = fragment.worker
      raise Map::FormatError, "Map fragment does not record its CI node and process: #{path}" if worker.nil?
      raise Map::FormatError, "Unexpected map fragment from #{worker}: #{path}" unless @expected.include?(worker)
      if @paths.key?(worker)
        raise Map::FormatError, "Duplicate map fragments from #{worker}: #{@paths[worker]} and #{path}"
      end
      raise Map::FormatError, "Empty map fragment from #{worker}: #{path}" if fragment.empty?

      check_same_run!(fragment, path)
      @paths[worker] = path
    end

    def verify_complete!
      missing = @expected.reject { |worker| @paths.key?(worker) }
      raise Map::FormatError, "Missing map fragments from #{missing.join(', ')}" unless missing.empty?
    end

    private

    # Map#merge! accepts a fragment without a commit, such as one collected outside CI,
    # and drops the run ID when runs differ. Neither belongs in one complete collection.
    # Comparing fragments only with each other would accept a complete set left over from an earlier run
    # when the current workers write nothing, so compare with the merging job's run when it is known.
    def check_same_run!(fragment, path)
      @first ||= [fragment, path]
      first, first_path = @first
      { 'commit' => :commit_sha, 'CI run' => :run_id }.each do |label, attribute|
        actual = fragment.public_send(attribute)
        if (current = @current[attribute])
          next if actual == current

          raise Map::FormatError, "Map fragment is not from the current #{label} #{current}: #{path} (#{actual || 'none'})"
        end
        expected = first.public_send(attribute)
        next if expected == actual

        raise Map::FormatError, "Map fragments from different #{label}s: #{first_path} (#{expected || 'none'}) " \
                                "and #{path} (#{actual || 'none'})"
      end
    end
  end
end
