require 'set'

module RailsTia
  # Select spec files affected by a list of changed files.
  #
  # Take the union of three sources:
  #   1. Reverse lookup in the coverage map (primary).
  #   2. Static mappings for new files, templates, and missed classes without executable bodies.
  #   3. Changed spec files themselves.
  #
  # A full-run rule replaces the selection with every spec. When the map is usable, the prediction is still
  # computed and returned separately so a full run can be audited against what the map would have selected.
  class Predictor
    Result = Struct.new(:full_run, :reason, :reason_code, :forced, :matches, :specs, :sources,
                        :prediction, :prediction_error, :unmatched_files, keyword_init: true) do
      def full_run? = !!full_run
      def forced? = !!forced
    end

    # Without a merge request diff or a usable map, a prediction has no meaning.
    UNPREDICTABLE_REASONS = %w(not_merge_request missing_map stale_map).freeze

    def initialize(config:, map:)
      @config = config
      @map = map
      @fallback = Fallback.new(config: config, map: map)
    end

    def call(context, trace: false)
      reason_code, reason = @fallback.decision(context)
      common = { reason: reason, reason_code: reason_code, forced: context.force_full_run?, sources: context.changed_files }
      return full_run(context, trace, **common) if reason

      specs, matches, unmatched = predict(context, trace)
      Result.new(full_run: false, matches: matches, specs: specs, prediction: specs, unmatched_files: unmatched,
                 **common)
    end

    private

    def full_run(context, trace, **common)
      prediction = matches = unmatched = error = nil
      unless UNPREDICTABLE_REASONS.include?(common[:reason_code])
        begin
          prediction, matches, unmatched = predict(context, trace)
        rescue StandardError => e
          # Every spec runs regardless, so a failure to record the prediction must not fail the job.
          error = "#{e.class}: #{e.message}"
          warn "[rails_tia] Cannot compute the prediction for a full run: #{error}"
        end
      end
      Result.new(full_run: true, specs: @config.all_specs, matches: matches, prediction: prediction,
                 prediction_error: error, unmatched_files: unmatched, **common)
    end

    def predict(context, trace)
      @static_mapping ||= StaticMapping.new(@config.static_mapping_rules, root: @config.root)
      specs = Set.new
      glob_cache = {}
      static_by_source = {}
      context.changed_files.each do |path|
        static = @static_mapping.candidates_for(path, glob_cache: glob_cache)
        specs.merge(@map.specs_for(path)).merge(static)
        specs << path if spec_file?(path)
        static_by_source[path] = static
      end

      specs.keep_if { |spec| File.exist?(File.join(@config.root, spec)) }
      matches = match_counts(static_by_source, specs) if trace
      [specs.sort, matches, unmatched_files(static_by_source, specs)]
    end

    # A changed test file never counts as unmatched: it is its own test, and a deleted one leaves nothing to run.
    # A full-run path always runs the whole suite, so listing it would only repeat the full-run reason.
    def unmatched_files(static_by_source, selected)
      static_by_source.filter_map do |source, static|
        next if spec_file?(source) || @config.full_run_path?(source) || @config.unrelated_path?(source)
        next if @map.specs_for(source).any? { |spec| selected.include?(spec) } || static.any? { |spec| selected.include?(spec) }

        source
      end.sort
    end

    def spec_file?(path)
      File.fnmatch?(@config.spec_glob, path, Configuration::FNMATCH_FLAGS)
    end

    def match_counts(static_by_source, selected)
      static_by_source.to_h do |source, static|
        counts = {
          mapped_specs: @map.specs_for(source).count { |spec| selected.include?(spec) },
          static_specs: static.count { |spec| selected.include?(spec) },
          changed_spec: spec_file?(source) && selected.include?(source),
        }
        [source, counts]
      end
    end
  end
end
