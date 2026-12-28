require 'fileutils'
require 'stringio'
require 'time'
require 'tmpdir'
require 'zip'
require 'rails_tia/ci/commit_diff'
require 'rails_tia/ci/git'
require 'rails_tia/http'

module RailsTia
  module Ci
    class GithubActions < Git
      class Error < StandardError; end

      MapCandidate = Struct.new(:run_id, :commit_sha, :artifact_id, :created_at, :time_from_base, keyword_init: true)
      private_constant :MapCandidate

      PER_PAGE = 100
      MAX_MAP_DOWNLOADS = 10

      def merge_request?
        ENV['GITHUB_EVENT_NAME'] == 'pull_request'
      end

      def changed_files
        return [] unless merge_request?

        commit_diff.project_paths(pull_request_files)
      end

      # Comparing the map commit with HEAD directly would hide a file that the base branch changed and the
      # pull request changed back, so the two ranges are listed separately.
      def changed_files_since_map(map_commit)
        files_since_map(map_commit) { |files| files - pull_request_files }
      end

      # Keep the files that the pull request changed too, because the map does not tell which specs use them either.
      def added_files_since_map(map_commit)
        files_since_map(map_commit, only_added: true)
      end

      def base_sha
        base_commit if merge_request?
      end

      def labels
        return [] unless merge_request?

        labels = pull_request.fetch('labels', [])
        unless labels.is_a?(Array) && labels.all? { |label| label.is_a?(Hash) && label['name'].is_a?(String) }
          raise Error, 'Invalid labels in the GitHub pull_request event'
        end

        labels.map { |label| label.fetch('name') }
      end

      def title
        return unless merge_request?

        title = pull_request['title']
        raise Error, 'Invalid title in the GitHub pull_request event' unless title.nil? || title.is_a?(String)

        title
      end

      def commit_message
        return unless merge_request?

        capture('git', 'log', '-1', '--pretty=%B', merge_checkout? ? 'HEAD^2' : 'HEAD')
      end

      def map_download_dir = File.join(@config.map_fragment_dir, 'github-actions')

      # Use the map whose run is closest in time to the base commit, preferring one of that commit. select covers the
      # difference between the two commits, so neither an ancestor of the base nor a finished run is required, and the
      # order only affects how much of the suite runs. An artifact that is missing or expired, or whose map is incomplete
      # or stale, skips to the next one. Authentication, API, and transport errors and invalid maps fail the fetch.
      def fetch_map_fragments(dest_dir)
        return [] unless merge_request?

        candidates = map_candidates
        candidates.first(MAX_MAP_DOWNLOADS).each do |candidate|
          path = fetch_map(candidate, dest_dir)
          next if path.nil?

          fetch_map_commit(candidate.commit_sha)
          warn "[rails_tia] Map source run: #{candidate.run_id} " \
               "(commit #{candidate.commit_sha}, #{base_relation(candidate)})"
          return [path]
        end
        warn "[rails_tia] No usable #{option('map_artifact_name').inspect} artifact in the latest " \
             "#{option('map_event')} runs of #{option('map_workflow')} on #{environment('GITHUB_BASE_REF')}"
        []
      end

      private

      def commit_diff = @commit_diff ||= CommitDiff.new(@config.root)

      # Include the files outside the project, because full-run paths and static mappings can name files such as
      # the repository's workflows. Such a file can have the same path as a project file, so compare these paths
      # before converting them.
      def pull_request_files = @pull_request_files ||= commit_diff.repository_files(base_commit, 'HEAD')

      def files_since_map(map_commit, **options)
        return unless merge_request?
        return [] if map_commit == base_commit

        unless CommitDiff::FULL_SHA.match?(map_commit.to_s)
          raise Error, "The map does not record a full commit SHA: #{map_commit.inspect}"
        end

        files = commit_diff.repository_files(map_commit, base_commit, **options)
        files = yield files if block_given?
        commit_diff.project_paths(files)
      rescue CommandError => e
        raise Error, "Cannot compare map commit #{map_commit} with the pull request base #{base_commit}. " \
                     'If the clone lacks the map commit, run map fetch in the same checkout or fetch the commit ' \
                     "before running select. #{e.message}"
      end

      def base_commit
        # Derive the baseline from the checked-out merge commit so a moving base branch
        # cannot make the Git diff and downloaded map describe different commits.
        @base_commit ||= merge_checkout? ? merge_checkout_base : head_merge_base
      end

      def merge_checkout_base
        capture('git', 'rev-parse', '--verify', 'HEAD^1').strip
      rescue CommandError => e
        raise Error, "Cannot read the PR merge commit's base parent. Set actions/checkout fetch-depth: 2. #{e.message}"
      end

      def head_merge_base
        unless checkout_sha == pull_request.dig('head', 'sha')
          raise Error, 'Check out the GitHub pull request merge commit or pull request head'
        end

        base_sha = pull_request.dig('base', 'sha')
        unless base_sha.is_a?(String) && base_sha.match?(/\A[0-9a-f]{40}\z/)
          raise Error, 'Missing or invalid base SHA in the GitHub pull_request event'
        end

        capture('git', 'merge-base', base_sha, 'HEAD').strip
      rescue TypeError
        raise Error, 'Invalid head or base data in the GitHub pull_request event'
      end

      def checkout_sha
        @checkout_sha ||= capture('git', 'rev-parse', 'HEAD').strip
      end

      def merge_checkout?
        ENV['GITHUB_REF'].to_s.match?(%r{\Arefs/pull/\d+/merge\z}) && checkout_sha == ENV['GITHUB_SHA']
      end

      def pull_request
        @pull_request ||= begin
          event = JSON.parse(File.read(environment('GITHUB_EVENT_PATH')))
          pr = event['pull_request'] if event.is_a?(Hash)
          raise Error, 'Missing pull_request data in the GitHub event' unless pr.is_a?(Hash)

          pr
        end
      rescue JSON::ParserError, SystemCallError => e
        raise Error, "Cannot read the GitHub pull_request event: #{e.message}"
      end

      # Two list requests cover every candidate, because the limit on GITHUB_TOKEN requests applies to the repository.
      # Matching them by run ID leaves out artifacts from forks, other workflows, and other events.
      def map_candidates
        runs = map_runs.to_h { |run| [run.fetch('id'), run] }
        return [] if runs.empty?

        base_time = Time.at(Integer(capture('git', 'log', '-1', '--format=%ct', base_commit)))
        oldest = Time.now - (@config.map_max_age_days * 24 * 60 * 60)
        candidates = map_artifacts.filter_map do |artifact|
          run = runs[artifact.dig('workflow_run', 'id')]
          next if run.nil? || artifact.fetch('expired')

          # GitHub may leave this time null. The time in the downloaded map then decides whether it is stale.
          created_at = time(artifact)
          next if created_at && created_at < oldest

          MapCandidate.new(run_id: run.fetch('id'), commit_sha: run.fetch('head_sha'), artifact_id: artifact.fetch('id'),
                           created_at: created_at, time_from_base: (time(run) - base_time).abs)
        end
        candidates.sort_by do |candidate|
          # A rerun or a scheduled run can publish another map of the same commit. Prefer the newest by its time,
          # because artifact IDs do not follow the order of creation.
          exact = candidate.commit_sha == base_commit
          [exact ? 0 : 1, exact ? 0 : candidate.time_from_base, -candidate.created_at.to_f]
        end
      end

      def map_runs
        workflow = option('map_workflow')
        unless workflow.match?(/\A(\d+|[\w.-]+\.ya?ml)\z/)
          raise Error, 'ci.github_actions.map_workflow must be a workflow filename or numeric ID'
        end

        event = option('map_event')
        unless %w(push schedule).include?(event)
          raise Error, 'ci.github_actions.map_event must be push or schedule'
        end

        query = URI.encode_www_form(branch: environment('GITHUB_BASE_REF'), event: event, per_page: PER_PAGE)
        response_items("#{actions_path}/workflows/#{workflow}/runs?#{query}", 'workflow_runs') do |run|
          valid_id?(run['id']) && CommitDiff::FULL_SHA.match?(run['head_sha'].to_s) && time(run)
        end
      end

      def map_artifacts(scope = actions_path)
        name = option('map_artifact_name')
        query = URI.encode_www_form(name: name, per_page: PER_PAGE)
        response_items("#{scope}/artifacts?#{query}", 'artifacts') do |artifact|
          artifact['name'] == name && valid_id?(artifact['id']) && [true, false].include?(artifact['expired'])
        end
      end

      # Return the path of the validated map, or nil to try the next candidate.
      def fetch_map(candidate, dest_dir)
        archive = download_artifact(candidate)
        path = stage_map(archive, candidate, dest_dir) if archive
        return path if path

        reason = archive ? 'the map is incomplete or stale' : 'the artifact is no longer available'
        warn "[rails_tia] Skipping map artifact #{candidate.artifact_id} of run #{candidate.run_id}: #{reason}"
        nil
      end

      def download_artifact(candidate)
        http.get("#{actions_path}/artifacts/#{candidate.artifact_id}/zip")
      rescue Http::Gone
        nil
      rescue Http::NotFound
        # A 404 alone can also mean the token cannot access the resource. List the artifacts of the run, because newer
        # uploads can push an artifact that still exists out of the repository-wide list.
        listed = map_artifacts("#{actions_path}/runs/#{candidate.run_id}")
        raise if listed.any? { |artifact| artifact.fetch('id') == candidate.artifact_id && !artifact.fetch('expired') }

        nil
      end

      def stage_map(archive, candidate, dest_dir)
        FileUtils.mkdir_p(dest_dir)
        Dir.mktmpdir('fetch-', dest_dir) do |staging|
          path = extract_map(archive, candidate.artifact_id, staging)
          map = Map.load(path)
          # An incomplete map can be empty, because RSpec runs no examples if a spec file fails to load.
          if (map.complete? && map.empty?) || map.commit_sha != candidate.commit_sha || map.generated_at.nil?
            raise Map::FormatError, "Invalid map or unexpected source commit in GitHub artifact #{candidate.artifact_id}"
          end
          return if !map.complete? || map.stale?(max_age_days: @config.map_max_age_days)

          output = File.join(dest_dir, File.basename(path))
          File.rename(path, output)
          output
        end
      rescue Zip::Error => e
        raise Map::FormatError, "Invalid ZIP for GitHub map artifact #{candidate.artifact_id}: #{e.message}"
      end

      # select compares the map commit with the base, and a shallow clone lacks it. Fetch it here because this step
      # has the token, while the checkout may not keep credentials for origin.
      def fetch_map_commit(sha)
        return if sha == base_commit

        server = environment('GITHUB_SERVER_URL')
        commit_diff.fetch_commit(sha, remote: "#{server}/#{repository}.git", env: git_credentials(server))
      rescue CommandError => e
        raise Error, "Cannot fetch map commit #{sha}. Fetching it with GITHUB_TOKEN needs the contents: read " \
                     "permission and Git 2.31 or later. #{e.message}"
      end

      # Clear the header that actions/checkout saves for the same key. Git would otherwise send both.
      # Refuse redirects, because Git sends the header to the host that a redirect leads to.
      def git_credentials(server)
        key = "http.#{server}/.extraheader"
        basic = ["x-access-token:#{environment('GITHUB_TOKEN')}"].pack('m0')
        count = ENV['GIT_CONFIG_COUNT'].to_i
        {
          'GIT_TERMINAL_PROMPT' => '0',
          'GIT_CONFIG_COUNT' => (count + 3).to_s,
          "GIT_CONFIG_KEY_#{count}" => key, "GIT_CONFIG_VALUE_#{count}" => '',
          "GIT_CONFIG_KEY_#{count + 1}" => key, "GIT_CONFIG_VALUE_#{count + 1}" => "Authorization: Basic #{basic}",
          "GIT_CONFIG_KEY_#{count + 2}" => 'http.followRedirects', "GIT_CONFIG_VALUE_#{count + 2}" => 'false',
        }
      end

      def base_relation(candidate)
        candidate.commit_sha == base_commit ? 'the pull request base' : "near the pull request base #{base_commit}"
      end

      def extract_map(archive, artifact_id, staging)
        path = nil
        Zip::File.open_buffer(StringIO.new(archive)) do |zip|
          entries = zip.entries.reject(&:directory?).select { |entry| entry.name.end_with?('.json', '.json.gz') }
          unless entries.size == 1
            raise Map::FormatError, 'Expected exactly one merged map (.json or .json.gz) in the GitHub artifact'
          end

          entry = entries.first
          extension = entry.name.end_with?('.gz') ? '.json.gz' : '.json'
          path = File.join(staging, "github-actions-#{artifact_id}#{extension}")
          File.binwrite(path, zip.get_input_stream(entry).read)
        end
        path
      end

      def response_items(path, key, &valid)
        payload = http.get_json(path)
        items = payload[key] if payload.is_a?(Hash)
        return items if items.is_a?(Array) && items.all?(Hash) && items.all?(&valid)

        raise Error, "Invalid GitHub API response for #{path}: unexpected #{key}"
      rescue JSON::ParserError
        raise Error, "Invalid JSON in GitHub API response for #{path}"
      end

      def valid_id?(id) = id.is_a?(Integer) && id.positive?

      def time(item)
        Time.iso8601(item['created_at'].to_s)
      rescue ArgumentError
        nil
      end

      def option(name)
        value = @config.github_actions_options[name].to_s
        raise Error, "Set ci.github_actions.#{name} to fetch maps from GitHub Actions" if value.empty?

        value
      end

      def actions_path = "/repos/#{repository}/actions"

      def repository
        name = environment('GITHUB_REPOSITORY')
        return name if name.match?(%r{\A[\w-]+/[\w.-]+\z})

        raise Error, 'Invalid GITHUB_REPOSITORY; expected owner/repository'
      end

      def http
        @http ||= Http.new(
          base_url: environment('GITHUB_API_URL'),
          headers: {
            'Accept' => 'application/vnd.github+json',
            'Authorization' => "Bearer #{environment('GITHUB_TOKEN')}",
          },
        )
      end

      def environment(name)
        value = ENV[name].to_s
        raise Error, "Set #{name} to use the github_actions adapter" if value.empty?

        value
      end
    end
  end
end
