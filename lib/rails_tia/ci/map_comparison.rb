require 'rails_tia/ci/commit_diff'

module RailsTia
  module Ci
    # Add the changes between the map commit and the base of the pull request to a Git adapter.
    #
    # The adapter defines Error, base_commit, which returns the full SHA of the base, and missing_map_commit_hint, which
    # tells how to provide a map commit that the clone lacks.
    module MapComparison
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

      private

      def commit_diff = @commit_diff ||= CommitDiff.new(@config.root)

      # Include the files outside the project, because full-run paths and static mappings can name files such as
      # the repository's CI configuration. Such a file can have the same path as a project file, so compare these
      # paths before converting them.
      def pull_request_files = @pull_request_files ||= commit_diff.repository_files(base_commit, 'HEAD')

      def files_since_map(map_commit, **options)
        return unless merge_request?
        return [] if map_commit == base_commit

        unless CommitDiff::FULL_SHA.match?(map_commit.to_s)
          raise self.class::Error, "The map does not record a full commit SHA: #{map_commit.inspect}"
        end

        files = commit_diff.repository_files(map_commit, base_commit, **options)
        files = yield files if block_given?
        commit_diff.project_paths(files)
      rescue Git::CommandError => e
        raise self.class::Error, "Cannot compare map commit #{map_commit} with the pull request base #{base_commit}. " \
                                 "#{missing_map_commit_hint} #{e.message}"
      end
    end
  end
end
