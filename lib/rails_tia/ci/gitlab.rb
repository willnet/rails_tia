require 'fileutils'
require 'open3'
require 'time'
require 'tmpdir'
require 'zip'
require 'rails_tia/http'
require 'rails_tia/ci/base'
require 'rails_tia/ci/git'

module RailsTia
  module Ci
    # GitLab CI adapter. Authenticates with the job's CI_JOB_TOKEN (GitLab 18.3 or later).
    #
    # The job token cannot read merge request diffs, so changed files come from a two-commit
    # git diff. A two-dot diff needs no common ancestor, so it works in shallow clones.
    class Gitlab < Base
      class AuthenticationError < StandardError; end
      # A candidate pipeline whose map cannot be used. Fetching moves on to an older candidate.
      class UnusablePipeline < StandardError; end

      PER_PAGE = 100

      # The first variable with a value is the commit the merge request's changes start from.
      # CI_MERGE_REQUEST_DIFF_BASE_SHA comes last: in merged results pipelines it also covers
      # changes merged into the target branch by other merge requests.
      DIFF_BASE_VARIABLES = %w(
        CI_MERGE_REQUEST_PIPELINE_BASE_SHA
        CI_MERGE_REQUEST_TARGET_BRANCH_SHA
        CI_MERGE_REQUEST_DIFF_BASE_SHA
      ).freeze

      JOB_TOKEN_HINT = 'If GitLab rejected CI_JOB_TOKEN: listing pipelines and jobs with it needs GitLab 18.3 or later, ' \
                       'and a project that limits its own job token with fine-grained permissions must allow ' \
                       'READ_PIPELINES and READ_JOBS'.freeze
      COMMIT_SHA = /\A(?:\h{40}|\h{64})\z/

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

      # --no-renames lists a rename as a deletion and an addition, so the old path's dependents are selected too.
      def changed_files
        return [] unless merge_request?

        base = diff_base_sha
        head = ENV['CI_COMMIT_SHA'].to_s.empty? ? 'HEAD' : commit_sha!('CI_COMMIT_SHA')
        fetch_commit(base)
        git('diff', '--name-only', '--no-renames', '-z', base, head, '--').split("\0")
      end

      # Use the newest candidate pipeline whose map jobs all succeeded and whose maps validate.
      # The pipeline status is not checked: a pipeline canceled or failed after its map jobs
      # finished still has a usable map. Problems with a candidate's data skip that candidate;
      # authentication, API, and transport errors fail the fetch.
      def fetch_map_fragments(dest_dir)
        if options['map_job_name'].to_s.empty?
          raise RailsTia::Error, 'ci.gitlab.map_job_name is required to fetch maps from GitLab'
        end

        candidates = map_pipeline_candidates
        if candidates.empty?
          warn '[rails_tia] No map-generation pipeline found'
          return []
        end

        FileUtils.mkdir_p(dest_dir)
        candidates.each_with_index do |pipeline, index|
          fragments = fetch_pipeline_fragments(pipeline, dest_dir)
          skipped = index.positive? ? " after skipping #{index} newer #{pipelines(index)}" : ''
          warn "[rails_tia] Map source pipeline: #{pipeline['id']} (#{pipeline['created_at']})#{skipped}"
          return fragments
        rescue UnusablePipeline, Map::FormatError => e
          warn "[rails_tia] Skipping map pipeline #{pipeline['id']} (#{pipeline['status']}): #{e.message}"
        end
        count = candidates.size == 1 ? '' : "#{candidates.size} "
        warn "[rails_tia] No usable map in the #{count}newest map-generation #{pipelines(candidates.size)}"
        []
      end

      private

      def options = @config.gitlab_options

      def pipelines(count) = count == 1 ? 'pipeline' : 'pipelines'
      def project_id = ENV.fetch('CI_PROJECT_ID')

      def http
        @http ||= Http.new(
          base_url: ENV.fetch('CI_API_V4_URL'),
          headers: auth_header,
        )
      end

      def auth_header
        token = ENV['CI_JOB_TOKEN']
        raise AuthenticationError, 'GitLab API access requires CI_JOB_TOKEN, which GitLab sets in CI jobs' if token.to_s.empty?

        { 'JOB-TOKEN' => token }
      end

      def diff_base_sha
        name = DIFF_BASE_VARIABLES.find { |variable| !ENV[variable].to_s.empty? }
        raise RailsTia::Error, "Merge request pipeline sets none of #{DIFF_BASE_VARIABLES.join(', ')}" if name.nil?

        commit_sha!(name)
      end

      # Only full SHAs reach git, so a value can never be read as an option or an ambiguous name.
      def commit_sha!(name)
        sha = ENV.fetch(name)
        raise RailsTia::Error, "#{name} is not a full commit SHA: #{sha.inspect}" unless sha.match?(COMMIT_SHA)

        sha
      end

      # Fetch only the base commit. --depth would turn a complete clone into a shallow one,
      # so it is used only when the clone is already shallow.
      def fetch_commit(sha)
        return if git_succeeds?('cat-file', '-e', "#{sha}^{commit}")

        depth = git('rev-parse', '--is-shallow-repository').strip == 'true' ? ['--depth=1'] : []
        git('fetch', '--no-tags', '--quiet', *depth, 'origin', sha)
      end

      def git(*arguments)
        stdout, stderr, status = Open3.capture3('git', *arguments, chdir: @config.root)
        raise Git::CommandError, "Command failed: git #{arguments.join(' ')}: #{stderr.strip}" unless status.success?

        stdout
      end

      def git_succeeds?(*arguments)
        Open3.capture3('git', *arguments, chdir: @config.root).last.success?
      end

      def explain_job_token_error(context, statuses = [Http::Denied, Http::NotFound])
        yield
      rescue *statuses => e
        raise Http::Error, "#{context}: #{e.message}. #{JOB_TOKEN_HINT}"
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

      # GitLab accepts one source per request, so list each source and merge the newest pipelines.
      def map_pipeline_candidates
        limit = options.fetch('map_pipeline_candidates')
        pipelines = Array(options.fetch('map_pipeline_source')).flat_map do |source|
          # Encode values so refs containing characters such as + or # are not altered.
          query = URI.encode_www_form(ref: options.fetch('map_ref'), source: source, per_page: limit)
          explain_job_token_error('Cannot list map pipelines') { http.get_json("/projects/#{project_id}/pipelines?#{query}") }
        end
        pipelines.uniq { |pipeline| pipeline['id'] }.sort_by { |pipeline| -pipeline['id'].to_i }.first(limit)
      end

      # Validate everything in staging; do not publish partial fragments if any step fails.
      def fetch_pipeline_fragments(pipeline, dest_dir)
        jobs = pipeline_jobs(pipeline['id']).select { |job| map_job?(job['name']) }
        validate_map_jobs!(jobs)
        Dir.mktmpdir('fetch-', dest_dir) do |staging|
          fragments = jobs.flat_map do |job|
            downloaded = download_fragments(job, staging)
            raise UnusablePipeline, "No map fragments found for #{job['name']}" if downloaded.empty?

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

      def pipeline_jobs(pipeline_id)
        jobs = []
        # The pipeline listing already succeeded with the job token, so a 404 here is not about the version.
        explain_job_token_error("Cannot list jobs of pipeline #{pipeline_id}", [Http::Denied]) do
          each_page("/projects/#{project_id}/pipelines/#{pipeline_id}/jobs?include_retried=false") { |job| jobs << job }
        end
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
        raise UnusablePipeline, "No map-generation jobs found: #{expected.inspect}" if jobs.empty?
        unless jobs.all? { |job| job['status'] == 'success' }
          raise UnusablePipeline, 'Not all map-generation jobs succeeded'
        end
        validate_map_job_names!(jobs, expected) unless jobs.size == 1 && jobs.first['name'] == expected
        validate_map_job_age!(jobs)
        # GitLab lists artifacts_file only while the archive can be downloaded.
        expired = jobs.find { |job| job['artifacts_file'].nil? }
        raise UnusablePipeline, "Artifacts of #{expired['name']} are not downloadable" if expired
      end

      def validate_map_job_names!(jobs, expected)
        matches = jobs.map { |job| job['name'].match(/\A#{Regexp.escape(expected)} (\d+)\/(\d+)\z/) }
        if matches.any?(&:nil?)
          raise UnusablePipeline, 'Map-generation job names must use a single job name or the name index/total format'
        end
        totals = matches.map { |match| match[2].to_i }.uniq
        indices = matches.map { |match| match[1].to_i }.sort
        unless totals.size == 1 && totals.first.positive? && indices == (1..totals.first).to_a
          raise UnusablePipeline, 'Map-generation nodes are missing or duplicated'
        end
      end

      # A map is generated while its job runs, so a job that finished before the freshness cutoff
      # produced a stale map. Skip the download in that case.
      def validate_map_job_age!(jobs)
        cutoff = Time.now - (@config.map_max_age_days * 24 * 60 * 60)
        old = jobs.find do |job|
          finished = job['finished_at'] && Time.iso8601(job['finished_at'])
          finished && finished < cutoff
        rescue ArgumentError, TypeError
          false
        end
        raise UnusablePipeline, "#{old['name']} finished before the map age limit" if old
      end

      def validate_fragment!(path, pipeline)
        Map.load(path).validate_fragment!(path, max_age_days: @config.map_max_age_days, expected_commit: pipeline['sha'])
      end

      def download_fragments(job, dest_dir)
        path = single_file_path
        path ? [download_file(job, path, dest_dir)] : download_archive(job, dest_dir)
      end

      # A single file at a fixed path, such as a map merged in each job, can be extracted by GitLab
      # so the rest of the artifacts (logs, coverage) is never transferred.
      # The job listing already showed a downloadable archive with the same token, so a 404 or 410
      # means this candidate lacks the file. Other HTTP and transport errors fail the fetch.
      def download_file(job, path, dest_dir)
        output = File.join(dest_dir, "job_#{job['id']}_0_#{File.basename(path)}")
        http.download("/projects/#{project_id}/jobs/#{job['id']}/artifacts/#{encode_artifact_path(path)}", output)
      rescue Http::NotFound, Http::Gone => e
        raise UnusablePipeline, "#{path} not found in artifacts of #{job['name']}: #{e.message}"
      rescue Http::Denied => e
        raise Http::Error, "Cannot fetch #{path} from artifacts of #{job['name']}: #{e.message}. #{JOB_TOKEN_HINT}"
      rescue Http::Error => e
        raise Http::Error, "Cannot fetch #{path} from artifacts of #{job['name']}: #{e.message}"
      end

      # Enumerate job artifacts instead of guessing filenames or process counts.
      # Spool the archive to disk so large artifacts are not held in memory.
      def download_archive(job, dest_dir)
        Dir.mktmpdir('archive-', dest_dir) do |spool|
          archive = http.download("/projects/#{project_id}/jobs/#{job['id']}/artifacts", File.join(spool, 'artifacts.zip'))
          with_artifact_zip(archive) do |zip|
            zip.entries.reject(&:directory?).select { |entry| fragment_entry?(entry.name) }.sort_by(&:name)
               .each_with_index.map do |entry, index|
              # Do not use archive entry paths as output paths; avoid collisions and path traversal.
              output = File.join(dest_dir, "job_#{job['id']}_#{index}_#{File.basename(entry.name)}")
              entry.get_input_stream { |input| File.open(output, 'wb') { |file| IO.copy_stream(input, file) } }
              output
            end
          end
        end
      rescue Http::NotFound, Http::Gone => e
        raise UnusablePipeline, "Artifacts of #{job['name']} are not available: #{e.message}"
      rescue Http::Denied => e
        raise Http::Error, "Cannot fetch artifacts for #{job['name']}: #{e.message}. #{JOB_TOKEN_HINT}"
      rescue Http::Error => e
        raise Http::Error, "Cannot fetch artifacts for #{job['name']}: #{e.message}"
      rescue Zip::Error => e
        raise UnusablePipeline, "Invalid artifacts archive for #{job['name']}: #{e.message}"
      end

      def with_artifact_zip(path)
        zip = Zip::File.open(path)
      rescue NoMethodError, TypeError, ArgumentError => e
        # Rubyzip can raise these while unpacking a truncated central directory.
        raise Zip::Error, e.message
      else
        yield zip
      ensure
        zip&.close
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
