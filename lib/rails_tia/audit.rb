require 'set'

module RailsTia
  # Check predictions for missed failures.
  #
  # Check whether specs that failed in a full-suite JUnit report were predicted for the same change.
  # A missing spec indicates a gap in the dependency map or configuration.
  #
  # Keep auditing full-suite runs in CI to detect failures silently omitted by selective execution.
  class Audit
    Result = Struct.new(:failed_specs, :predicted_specs, :missed_specs, :baseline_excluded_specs, :ignored_specs,
                        :validation_errors, keyword_init: true) do
      def ok? = Array(validation_errors).empty? && missed_specs.empty?

      def summary
        unless Array(validation_errors).empty?
          return "[rails_tia] Cannot validate audit:\n" + validation_errors.map { |error| "  - #{error}" }.join("\n")
        end

        if ok?
          return "[rails_tia] No missed failures (#{breakdown})" if excluding?

          return "[rails_tia] No missed failures (all #{failed_specs.size} failing specs were predicted)"
        end

        "[rails_tia] Prediction missed #{missed_specs.size} failing specs#{" (#{breakdown})" if excluding?}:\n" +
          missed_specs.sort.map { |spec| "  - #{spec}" }.join("\n")
      end

      private

      def excluding? = !(baseline_excluded_specs.nil? && ignored_specs.nil?)

      def breakdown
        excluded = baseline_excluded_specs.to_a.size + ignored_specs.to_a.size
        parts = ["#{failed_specs.size - missed_specs.size - excluded} predicted"]
        parts << "#{baseline_excluded_specs.size} also failed at the baseline" if baseline_excluded_specs
        parts << "#{ignored_specs.size} ignored" if ignored_specs
        "#{failed_specs.size} failing specs: #{parts.join(', ')}"
      end
    end

    def initialize(junit_report:, predicted_specs:, full_run: false, input_errors: [], baseline_report: nil,
                   ignore_patterns: nil)
      @junit_report = junit_report
      @predicted_specs = Set.new(predicted_specs)
      @full_run = full_run
      @input_errors = input_errors
      @baseline_report = baseline_report
      @ignore_patterns = ignore_patterns
    end

    def call
      failed = @junit_report.failed_files
      unpredicted = @full_run ? Set.new : failed - @predicted_specs
      baseline_excluded = @baseline_report && unpredicted.select { |spec| failed_at_baseline?(spec) }.to_set
      ignored = @ignore_patterns && (unpredicted - baseline_excluded.to_a).select { |spec| ignored?(spec) }.to_set
      Result.new(
        failed_specs: failed,
        predicted_specs: @predicted_specs,
        missed_specs: unpredicted - baseline_excluded.to_a - ignored.to_a,
        baseline_excluded_specs: baseline_excluded,
        ignored_specs: ignored,
        validation_errors: @input_errors + @junit_report.validation_errors + baseline_errors,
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

    def ignored?(spec)
      @ignore_patterns.any? { |pattern| File.fnmatch?(pattern, spec, Configuration::FNMATCH_FLAGS) }
    end

    # A broken baseline could only add misses, but it more likely means the wrong directory was passed.
    def baseline_errors
      return [] if @baseline_report.nil?

      errors = @baseline_report.validation_errors.map { |error| "Baseline JUnit: #{error}" }
      if @junit_report.file_ids.intersect?(@baseline_report.file_ids)
        errors << 'The current run and baseline include the same JUnit XML file'
      end
      errors
    end
  end
end
