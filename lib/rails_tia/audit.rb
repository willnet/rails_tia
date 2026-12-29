require 'set'

module RailsTia
  # Check predictions for missed failures.
  #
  # Check whether specs that failed in a full-suite JUnit report were predicted for the same change.
  # A missing spec indicates a gap in the dependency map or configuration.
  #
  # Keep auditing full-suite runs in CI to detect failures silently omitted by selective execution.
  class Audit
    # retry_passed_specs is a subset of missed_specs, because a pass on retry does not show that the change
    # did not cause the failure. The audit is comparable if every file in missed_specs is a miss, even if unreadable
    # results leave the list incomplete.
    Result = Struct.new(:failed_specs, :predicted_specs, :missed_specs, :baseline_excluded_specs, :ignored_specs,
                        :retry_passed_specs, :fail_on, :comparable, :validation_errors, keyword_init: true) do
      def ok?
        Array(validation_errors).empty? && (fail_on == 'unresolved' ? unresolved_specs : missed_specs).empty?
      end

      def unresolved_specs = missed_specs - retry_passed_specs.to_a

      def summary
        unless Array(validation_errors).empty?
          text = "[rails_tia] Cannot validate audit:\n#{list(validation_errors)}"
          return text unless comparable && missed_specs.any?

          return "#{text}\n[rails_tia] Missed failures found in the readable results:\n#{list(missed_specs.sort)}"
        end

        if missed_specs.empty?
          return "[rails_tia] No missed failures (#{breakdown})" if excluding?

          return "[rails_tia] No missed failures (all #{failed_specs.size} failing specs were predicted)"
        end

        "[rails_tia] Prediction missed #{missed_specs.size} failing specs#{retry_summary}" \
          "#{" (#{breakdown})" if excluding?}:\n" +
          list(unresolved_specs.sort + retry_passed_specs.to_a.sort.map { |spec| "#{spec} (passed on retry)" })
      end

      private

      def list(items) = items.map { |item| "  - #{item}" }.join("\n")

      def excluding? = !(baseline_excluded_specs.nil? && ignored_specs.nil?)

      def retry_summary
        ", #{retry_passed_specs.size} of which passed on retry" if retry_passed_specs
      end

      def breakdown
        excluded = baseline_excluded_specs.to_a.size + ignored_specs.to_a.size
        parts = ["#{failed_specs.size - missed_specs.size - excluded} predicted"]
        parts << "#{baseline_excluded_specs.size} also failed at the baseline" if baseline_excluded_specs
        parts << "#{ignored_specs.size} ignored" if ignored_specs
        "#{failed_specs.size} failing specs: #{parts.join(', ')}"
      end
    end

    def initialize(junit_report:, predicted_specs:, full_run: false, input_errors: [], baseline_report: nil,
                   ignore_patterns: nil, retry_report: nil, fail_on: 'missed')
      @junit_report = junit_report
      @predicted_specs = Set.new(predicted_specs)
      @full_run = full_run
      @input_errors = input_errors
      @baseline_report = baseline_report
      @ignore_patterns = ignore_patterns
      @retry_report = retry_report
      @fail_on = fail_on
    end

    def call
      failed = @junit_report.failed_files
      unpredicted = @full_run ? Set.new : failed - @predicted_specs
      baseline_excluded = @baseline_report && unpredicted.select { |spec| failed_at_baseline?(spec) }.to_set
      ignored = @ignore_patterns && (unpredicted - baseline_excluded.to_a).select { |spec| ignored?(spec) }.to_set
      missed = unpredicted - baseline_excluded.to_a - ignored.to_a
      Result.new(
        failed_specs: failed,
        predicted_specs: @predicted_specs,
        missed_specs: missed,
        baseline_excluded_specs: baseline_excluded,
        ignored_specs: ignored,
        retry_passed_specs: @retry_report && missed.select { |spec| passed_on_retry?(spec) }.to_set,
        fail_on: @fail_on,
        comparable: (@input_errors + baseline_errors).empty? && !shares_files?(@retry_report),
        validation_errors: @input_errors + junit_errors + baseline_errors + retry_errors,
      )
    end

    private

    # Compare testcases rather than files, so a new failure in a file that already failed at the baseline
    # is still a miss. Unnamed testcases cannot be told apart, so they never match.
    def failed_at_baseline?(spec)
      failures = @junit_report.failed_testcases.fetch(spec)
      return false if failures.any? { |_, name| name.to_s.empty? }

      failures.subset?(@baseline_report.failed_testcases.fetch(spec, Set.new))
    end

    # Every failing testcase must match exactly one testcase in each run. Two with the same name cannot be told
    # apart, and neither can the attempts of several retries, so they never count as passed.
    def passed_on_retry?(spec)
      return false if @retry_report.errors_outside_testcases.any? || @retry_report.failed_testcases.key?(spec)

      results = @junit_report.testcases.fetch(spec)
      retried = @retry_report.testcases.fetch(spec, {})
      @junit_report.failed_testcases.fetch(spec).all? do |id|
        !id.last.to_s.empty? && results.fetch(id).one? && retried[id] == [:passed]
      end
    end

    def ignored?(spec)
      @ignore_patterns.any? { |pattern| File.fnmatch?(pattern, spec, Configuration::FNMATCH_FLAGS) }
    end

    # An error outside the testcases may come from a spec that the prediction missed.
    def junit_errors = @junit_report.validation_errors + @junit_report.errors_outside_testcases

    def shares_files?(report) = !report.nil? && @junit_report.file_ids.intersect?(report.file_ids)

    # A broken baseline could only add misses, but it more likely means the wrong directory was passed.
    def baseline_errors
      return [] if @baseline_report.nil?

      errors = @baseline_report.validation_errors.map { |error| "Baseline JUnit: #{error}" }
      if shares_files?(@baseline_report)
        errors << 'The current run and baseline include the same JUnit XML file'
      end
      errors
    end

    # A run without failures, or with too many to retry, has no retry results. Every miss then stays unresolved.
    def retry_errors
      return [] if @retry_report.nil? || @retry_report.no_files?

      errors = @retry_report.validation_errors.map { |error| "Retry JUnit: #{error}" }
      if shares_files?(@retry_report)
        errors << 'The current run and retry include the same JUnit XML file'
      end
      if @baseline_report&.file_ids&.intersect?(@retry_report.file_ids)
        errors << 'The baseline and retry include the same JUnit XML file'
      end
      errors
    end
  end
end
