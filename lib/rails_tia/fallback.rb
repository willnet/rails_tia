module RailsTia
  # Determine when to run every spec instead of predicting.
  #
  # Cover changes invisible to coverage, such as gems, CI definitions, and the execution environment,
  # as well as situations that reduce confidence, such as stale maps or large changes.
  # Return the reason as text for CI logs and metrics.
  class Fallback
    SAMPLE_SIZE = 5
    FORCE_ENV = 'RAILS_TIA_FORCE_FULL_RUN'.freeze
    BASE_CHANGES = 'between the map commit and the base commit'.freeze
    private_constant :BASE_CHANGES

    class InvalidForceValue < StandardError; end

    def self.sample(paths)
      suffix = paths.size > SAMPLE_SIZE ? " and #{paths.size - SAMPLE_SIZE} more" : ''
      "#{paths.first(SAMPLE_SIZE).join(', ')}#{suffix}"
    end

    # Reject unrecognized values so a typo in a CI variable cannot silently leave selection enabled.
    def self.forced_by_env?(env = ENV)
      value = env[FORCE_ENV].to_s.strip.downcase
      return false if ['', '0', 'false'].include?(value)
      return true if %w(1 true).include?(value)

      raise InvalidForceValue, "#{FORCE_ENV} must be 1, true, 0, or false: #{env[FORCE_ENV].inspect}"
    end

    def initialize(config:, map:)
      @config = config
      @map = map
    end

    def reason(context) = decision(context)&.last

    # The rule that would apply with a map of the base commit and without the override.
    def own_reason_code(context) = matched_rule(context.without_changes_since_map)&.first

    # Check forced runs last so reason_code keeps the rule that would apply without the override.
    def decision(context) = matched_rule(context) || forced(context)

    private

    def matched_rule(context)
      not_merge_request(context) ||
        missing_map ||
        incomplete_map ||
        stale_map ||
        matched_label(context) ||
        matched_title(context) ||
        matched_commit_message(context) ||
        too_many_changes(context) ||
        matched_full_run_path(context) ||
        added_since_map(context)
    end

    def not_merge_request(context)
      return nil if context.merge_request?

      ['not_merge_request', 'Not a merge request pipeline']
    end

    def missing_map
      # A run that failed before any test leaves an empty map, which incomplete_map reports.
      return nil unless @map.nil? || (@map.complete? && @map.empty?)

      ['missing_map', 'No coverage map available']
    end

    def incomplete_map
      return nil if @map.complete?

      ['incomplete_map', 'Coverage map is incomplete because its test run was interrupted or its collection failed']
    end

    def stale_map
      return nil unless @map.stale?(max_age_days: @config.map_max_age_days)

      generated = @map.generated_at ? @map.generated_at.utc.iso8601 : 'unknown'
      ['stale_map', "Coverage map is stale (generated: #{generated} / maximum age: #{@config.map_max_age_days} days)"]
    end

    def matched_label(context)
      hit = @config.full_run_labels & context.labels
      return nil if hit.empty?

      ['label', "Full-run label matched: #{hit.join(', ')}"]
    end

    def matched_title(context)
      hit = tokens_in(context.title)
      return nil if hit.empty?

      ['title', "Full-run token found in title: #{hit.join(', ')}"]
    end

    def matched_commit_message(context)
      hit = tokens_in(context.commit_message)
      return nil if hit.empty?

      ['commit_message', "Full-run token found in commit message: #{hit.join(', ')}"]
    end

    def tokens_in(text)
      @config.full_run_tokens.select { |token| text.to_s.include?(token) }
    end

    def too_many_changes(context)
      limit = @config.max_changed_files
      since_map = context.changed_files_since_map.to_a.size
      total = context.changed_files.size + since_map
      return nil if limit.nil? || total <= limit

      detail = since_map.zero? ? '' : ", including #{since_map} #{BASE_CHANGES}"
      ['changed_file_limit', "Too many changed files (#{total} > #{limit}#{detail})"]
    end

    def matched_full_run_path(context)
      hit = full_run_paths(context.changed_files)
      return ['path', "Full-run path changed: #{self.class.sample(hit)}"] unless hit.empty?

      hit = full_run_paths(context.changed_files_since_map.to_a)
      return nil if hit.empty?

      ['path', "Full-run path changed #{BASE_CHANGES}: #{self.class.sample(hit)}"]
    end

    # Code that loads every file in a directory can give a spec a new dependency without a change to any file that
    # the spec ran, so neither the map nor the changed files tell which specs use an added file. An added spec is
    # selected as a changed file, and other specs do not load it.
    #
    # Check this rule last so its reason_code counts the runs that no other rule would have made full.
    def added_since_map(context)
      hit = context.added_files_since_map.to_a.reject do |path|
        @config.spec_file?(path) || @config.unrelated_path?(path)
      end
      return nil if hit.empty?

      ['added_since_map', "File added #{BASE_CHANGES}: #{self.class.sample(hit)}"]
    end

    def full_run_paths(paths)
      paths.select { |path| @config.full_run_path?(path) }
    end

    def forced(context)
      return nil unless context.force_full_run?

      ['forced', "Full run forced by #{FORCE_ENV}"]
    end
  end
end
