require 'fileutils'
require 'tmpdir'
require 'zip'
require 'rails_tia/http'
require 'rails_tia/ci/base'

module RailsTia
  module Ci
    # GitLab CI adapter.
    #
    # Do not use Git for changed files: shallow CI clones (GIT_DEPTH) may lack the common
    # ancestor with the target branch, making git diff origin/master...HEAD unavailable.
    # Fetch merge request diffs through the API instead.
    class Gitlab < Base
      class AuthenticationError < StandardError; end

      PER_PAGE = 100

      def self.available?
        !ENV['CI_API_V4_URL'].to_s.empty? && !ENV['CI_PROJECT_ID'].to_s.empty?
      end

      def merge_request?
        ENV['CI_PIPELINE_SOURCE'] == 'merge_request_event'
      end

      def labels
        ENV['CI_MERGE_REQUEST_LABELS'].to_s.split(',').map(&:strip).reject(&:empty?)
      end

      def commit_message
        ENV['CI_COMMIT_MESSAGE']
      end

      def changed_files
        iid = ENV['CI_MERGE_REQUEST_IID']
        return [] if iid.to_s.empty?

        paths = []
        each_page("/projects/#{project_id}/merge_requests/#{iid}/diffs") do |diff|
          # Include dependencies of the old path when a file is renamed or deleted.
          paths << diff['new_path'] unless diff['deleted_file']
          paths << diff['old_path']
        end
        paths.compact.uniq
      end

      def fetch_map_fragments(dest_dir)
        pipeline = latest_map_pipeline
        if pipeline.nil?
          warn '[rails_tia] No map-generation pipeline found'
          return []
        end

        warn "[rails_tia] Map source pipeline: #{pipeline['id']} (#{pipeline['created_at']})"
        FileUtils.mkdir_p(dest_dir)

        jobs = pipeline_jobs(pipeline['id']).select { |job| map_job?(job['name']) }
        validate_map_jobs!(jobs)
        # Validate everything in staging; do not publish partial fragments if any step fails.
        Dir.mktmpdir('fetch-', dest_dir) do |staging|
          fragments = jobs.flat_map do |job|
            downloaded = download_fragments(job, staging)
            raise Map::FormatError, "No map fragments found for #{job['name']}" if downloaded.empty?

            downloaded.each { |path| validate_fragment!(path, pipeline) }
            downloaded
          end
          fragments.map do |path|
            output = File.join(dest_dir, File.basename(path))
            FileUtils.mv(path, output)
            output
          end
        end
      end

      private

      def options = @config.gitlab_options
      def project_id = ENV.fetch('CI_PROJECT_ID')

      def http
        @http ||= Http.new(
          base_url: ENV.fetch('CI_API_V4_URL'),
          headers: auth_header,
        )
      end

      # A normal CI_JOB_TOKEN is insufficient for MR diffs and pipeline/job discovery.
      def auth_header
        token = ENV['RAILS_TIA_GITLAB_TOKEN']
        if token.to_s.empty?
          raise AuthenticationError,
                'GitLab API requires RAILS_TIA_GITLAB_TOKEN with read_api scope. CI_JOB_TOKEN alone does not support MR diffs or map discovery'
        end

        { 'PRIVATE-TOKEN' => token }
      end

      def each_page(path)
        page = 1
        loop do
          separator = path.include?('?') ? '&' : '?'
          chunk = http.get_json("#{path}#{separator}per_page=#{PER_PAGE}&page=#{page}")
          break if chunk.empty?

          chunk.each { |item| yield item }
          break if chunk.size < PER_PAGE

          page += 1
        end
      end

      def latest_map_pipeline
        # Encode values so refs containing characters such as + or # are not altered.
        query = URI.encode_www_form(
          ref: options.fetch('map_ref'),
          status: 'success',
          source: options.fetch('map_pipeline_source'),
          per_page: 1,
        )
        http.get_json("/projects/#{project_id}/pipelines?#{query}").first
      end

      def pipeline_jobs(pipeline_id)
        jobs = []
        each_page("/projects/#{project_id}/pipelines/#{pipeline_id}/jobs?include_retried=false") { |job| jobs << job }
        jobs
      end

      # Parallel job names look like "rails_tia_map 3/18", so match by prefix.
      def map_job?(name)
        expected = options['map_job_name']
        return false if expected.to_s.empty?

        name == expected || name.start_with?("#{expected} ")
      end

      # Listing only successful nodes would misidentify failed or missing nodes as a complete map.
      def validate_map_jobs!(jobs)
        expected = options['map_job_name']
        raise Map::FormatError, "No map-generation jobs found: #{expected.inspect}" if jobs.empty?
        unless jobs.all? { |job| job['status'] == 'success' }
          raise Map::FormatError, 'Not all map-generation jobs succeeded'
        end
        return if jobs.size == 1 && jobs.first['name'] == expected

        matches = jobs.map { |job| job['name'].match(/\A#{Regexp.escape(expected)} (\d+)\/(\d+)\z/) }
        if matches.any?(&:nil?)
          raise Map::FormatError, 'Map-generation job names must use a single job name or the name index/total format'
        end
        totals = matches.map { |match| match[2].to_i }.uniq
        indices = matches.map { |match| match[1].to_i }.sort
        unless totals.size == 1 && totals.first.positive? && indices == (1..totals.first).to_a
          raise Map::FormatError, 'Map-generation nodes are missing or duplicated'
        end
      end

      def validate_fragment!(path, pipeline)
        map = Map.load(path)
        raise Map::FormatError, "Empty map fragment: #{path}" if map.empty?
        raise Map::FormatError, "Invalid or stale map fragment: #{path}" if map.stale?(max_age_days: @config.map_max_age_days)
        if pipeline['sha'] && map.commit_sha != pipeline['sha']
          raise Map::FormatError, "Map fragment does not match the source commit: #{path}"
        end
      end

      def download_fragments(job, dest_dir)
        path = single_file_path
        path ? [download_file(job, path, dest_dir)] : download_archive(job, dest_dir)
      end

      # A single file at a fixed path, such as a map merged in each job, can be extracted by GitLab
      # so the rest of the artifacts (logs, coverage) is never transferred.
      # GitLab does not document the status for a missing file, so every failure fails the fetch.
      def download_file(job, path, dest_dir)
        output = File.join(dest_dir, "job_#{job['id']}_0_#{File.basename(path)}")
        http.download("/projects/#{project_id}/jobs/#{job['id']}/artifacts/#{encode_artifact_path(path)}", output)
      rescue Http::NotFound => e
        raise Map::FormatError, "#{path} not found in artifacts of #{job['name']}: #{e.message}"
      rescue Http::Error => e
        raise Map::FormatError, "Cannot fetch #{path} from artifacts of #{job['name']}: #{e.message}"
      end

      # Enumerate job artifacts instead of guessing filenames or process counts.
      # Spool the archive to disk so large artifacts are not held in memory.
      def download_archive(job, dest_dir)
        Dir.mktmpdir('archive-', dest_dir) do |spool|
          archive = http.download("/projects/#{project_id}/jobs/#{job['id']}/artifacts", File.join(spool, 'artifacts.zip'))
          Zip::File.open(archive) do |zip|
            zip.entries.reject(&:directory?).select { |entry| fragment_entry?(entry.name) }.sort_by(&:name)
               .each_with_index.map do |entry, index|
              # Do not use archive entry paths as output paths; avoid collisions and path traversal.
              output = File.join(dest_dir, "job_#{job['id']}_#{index}_#{File.basename(entry.name)}")
              entry.get_input_stream { |input| File.open(output, 'wb') { |file| IO.copy_stream(input, file) } }
              output
            end
          end
        end
      rescue Http::Error, Zip::Error => e
        raise Map::FormatError, "Cannot fetch artifacts for #{job['name']}: #{e.message}"
      end

      def artifact_pattern
        pattern = options['map_artifact_path']
        pattern.to_s.empty? ? @config.map_fragment_dir.delete_prefix("#{@config.root}/") : pattern
      end

      def glob?(pattern) = pattern.match?(/[\*?\[{]/)

      def single_file_path
        pattern = artifact_pattern
        pattern if !glob?(pattern) && pattern.end_with?('.json', '.json.gz')
      end

      # Keep slashes as in GitLab's documented example and encode each path segment.
      def encode_artifact_path(path)
        path.split('/').map { |segment| URI.encode_www_form_component(segment).gsub('+', '%20') }.join('/')
      end

      def fragment_entry?(name)
        return false unless name.end_with?('.json', '.json.gz')

        pattern = artifact_pattern
        pattern = "#{pattern.chomp('/')}/**/*.json*" unless glob?(pattern) || pattern.end_with?('.json', '.json.gz')
        File.fnmatch?(pattern, name, Configuration::FNMATCH_FLAGS)
      end
    end
  end
end
