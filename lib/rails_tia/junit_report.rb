require 'rexml/document'
require 'set'
require 'pathname'

module RailsTia
  # Read JUnit XML produced by rspec_junit_formatter.
  #
  # Used for two purposes:
  #   - Estimate execution time savings by summing testcase durations per spec file.
  #   - Audit missed predictions by collecting the failed testcases of each spec file.
  class JunitReport
    FAILURE_ELEMENTS = %w(failure error).freeze

    class << self
      def load_dir(dir, expected_files: [])
        files = Dir.glob('**/*.xml', base: dir).sort
        paths = files.map { |name| File.join(dir, name) }
        expected = expected_files.map { |name| Pathname.new(name).cleanpath.to_s }.uniq
        new(paths, missing_files: expected - files, expected_paths: expected.map { |name| File.join(dir, name) })
      end
    end

    attr_reader :missing_files

    def initialize(paths, missing_files: [], expected_paths: [])
      @paths = paths
      @missing_files = missing_files
      @expected_paths = expected_paths
      @durations = Hash.new(0.0)
      @failed_testcases = {}
      @testcases = {}
      @errors_outside_testcases = []
      @parsed = false
      @validation_errors = missing_files.map { |name| "Missing expected JUnit file: #{name}" }
      @parsed_paths = Set.new
      @file_ids = Set.new
    end

    def durations
      parse
      @durations
    end

    def failed_files
      Set.new(failed_testcases.keys)
    end

    # Spec file => set of [classname, name] pairs of its failing testcases.
    def failed_testcases
      parse
      @failed_testcases
    end

    # Spec file => [classname, name] pair => results (:passed, :failed, or :skipped) of every testcase with it.
    def testcases
      parse
      @testcases
    end

    def no_files? = @paths.empty?

    # Metrics can use partial aggregates, but Audit must not interpret missing input as success.
    def validation_errors
      parse
      @validation_errors
    end

    # These are not among the validation errors, because the results of the testcases are still usable.
    def errors_outside_testcases
      parse
      @errors_outside_testcases
    end

    def file_ids
      parse
      @file_ids
    end

    def parsed_file_count
      parse
      @parsed_paths.size
    end

    def complete?
      return nil if @expected_paths.empty?

      parse
      @missing_files.empty? && @expected_paths.all? { |path| @parsed_paths.include?(path) }
    end

    def empty?
      parse
      @durations.empty?
    end

    private

    def parse
      return if @parsed

      @parsed = true
      @validation_errors << 'No JUnit XML files found' if @paths.empty?
      @paths.each { |path| parse_file(path) }
    end

    def parse_file(path)
      xml = File.open(path) do |file|
        stat = file.stat
        @file_ids << [stat.dev, stat.ino]
        file.read
      end
      document = REXML::Document.new(xml)
      unless document.root && %w(testsuite testsuites).include?(document.root.name)
        @validation_errors << "#{path}: No JUnit testsuite/testsuites element found"
        return
      end

      if error_outside_testcases?(document)
        @errors_outside_testcases << "#{path}: An error outside the testcases does not identify its spec file"
      end
      REXML::XPath.each(document, '//testcase') do |testcase|
        file = normalize(testcase.attributes['file'])
        if file.nil?
          @validation_errors << "#{path}: A failing testcase has no file attribute" if failed?(testcase)
          next
        end

        @durations[file] += testcase.attributes['time'].to_f
        id = [testcase.attributes['classname'], testcase.attributes['name']]
        ((@testcases[file] ||= {})[id] ||= []) << result(testcase)
        (@failed_testcases[file] ||= Set.new) << id if failed?(testcase)
      end
      # An empty suite still counts as a parsed shard.
      @parsed_paths << path
    rescue REXML::ParseException, SystemCallError => e
      # Keep processing other files if a JUnit report is truncated, for example by a job timeout.
      message = "Could not read junit.xml: #{path}: #{e.message}"
      @validation_errors << message
      warn "[rails_tia] #{message}"
    end

    def result(testcase)
      return :failed if failed?(testcase)

      testcase.elements.any? { |element| element.name == 'skipped' } ? :skipped : :passed
    end

    # An error outside the examples, such as in an after(:context) hook or while loading a spec file, appears only
    # in the counts of the suite or, in a merged report, of the root. The failure counts cannot be compared the same
    # way, because minitest-junit includes skipped tests in them.
    def error_outside_testcases?(document)
      REXML::XPath.match(document, '//testsuites | //testsuite').any? do |suite|
        errors = suite.attributes['errors'].to_i
        errors.positive? && errors > REXML::XPath.match(suite, './/testcase/error').size
      end
    end

    def failed?(testcase)
      testcase.elements.any? { |element| FAILURE_ELEMENTS.include?(element.name) }
    end

    # rspec_junit_formatter emits paths in the form "./spec/...".
    def normalize(file)
      return nil if file.nil? || file.strip.empty?

      file.delete_prefix('./')
    end
  end
end
