module RailsTia
  # Select spec files affected by a list of changed files.
  #
  # Take the union of five sources:
  #   1. Reverse lookup in the coverage map (primary).
  #   2. Static mappings for new files, templates, and missed classes without executable bodies.
  #   3. Changed spec files themselves.
  #   4. Specs that the map does not list, whose dependencies are unknown.
  #   5. Specs that failed while the map was generated, whose dependencies are only partly known.
  #
  # A full-run rule replaces the selection with every spec. When the map is usable, the prediction is still
  # computed and returned separately so a full run can be audited against what the map would have selected.
  class Predictor
    Result = Struct.new(:full_run, :reason, :reason_code, :own_reason_code, :forced, :matches, :specs, :sources,
                        :sources_since_map,
                        :prediction, :prediction_error, :unmatched_files, :added_unmapped_specs, :added_failed_specs,
                        keyword_init: true) do
      def full_run? = !!full_run
      def forced? = !!forced
    end

    # Without a merge request diff or a usable map, a prediction has no meaning.
    UNPREDICTABLE_REASONS = %w(not_merge_request missing_map incomplete_map stale_map).freeze

    def initialize(config:, map:)
      @config = config
      @map = map
      @fallback = Fallback.new(config: config, map: map)
    end

    def call(context, trace: false)
      reason_code, reason = @fallback.decision(context)
      common = { reason: reason, reason_code: reason_code, own_reason_code: @fallback.own_reason_code(context),
                 forced: context.force_full_run?, sources: context.changed_files,
                 sources_since_map: context.changed_files_since_map }
      return full_run(context, trace, **common) if reason

      predicted = predict(context, trace)
      Result.new(full_run: false, specs: predicted.fetch(:prediction), **predicted, **common)
    end

    private

    def full_run(context, trace, **common)
      predicted = {}
      # A prediction without the changes since the map could look like a missed failure in an audit.
      error = context.map_comparison_error
      unless error || UNPREDICTABLE_REASONS.include?(common[:reason_code])
        begin
          predicted = predict(context, trace)
        rescue StandardError => e
          # Every spec runs regardless, so a failure to record the prediction must not fail the job.
          error = "#{e.class}: #{e.message}"
        end
      end
      warn "[rails_tia] Cannot compute the prediction for a full run: #{error}" if error
      Result.new(full_run: true, specs: @config.all_specs, prediction_error: error, **predicted, **common)
    end

    def predict(context, trace)
      @static_mapping ||= StaticMapping.new(@config.static_mapping_rules, root: @config.root)
      exists = Hash.new { |cache, spec| cache[spec] = File.exist?(File.join(@config.root, spec)) }
      glob_cache = {}
      matches = {} if trace
      unmatched = []

      context.all_changed_files.each do |path|
        static = @static_mapping.candidates_for(path, glob_cache: glob_cache)
        mapped_count = @map.specs_for(path).count { |spec| exists[spec] }
        static_count = static.count { |spec| exists[spec] }
        is_spec = @config.spec_file?(path)
        changed_spec = is_spec && exists[path]
        if trace
          matches[path] = { mapped_specs: mapped_count, static_specs: static_count, changed_spec: changed_spec }
        end

        next if mapped_count.positive? || static_count.positive? || is_spec
        next if @config.full_run_path?(path) || @config.unrelated_path?(path)

        unmatched << path
      end

      specs = exists.filter_map { |spec, present| spec if present }
      added = @config.select_unmapped_specs? ? @map.unmapped_specs(@config.all_specs) - specs : []
      failed = @map.failed_specs.select { |spec| exists[spec] } - specs
      unmatched &= context.changed_files
      { prediction: (specs + added + failed).sort, matches: matches, unmatched_files: unmatched.sort,
        added_unmapped_specs: added, added_failed_specs: failed.sort }
    end
  end
end
