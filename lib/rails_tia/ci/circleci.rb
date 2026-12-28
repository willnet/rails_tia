require 'rails_tia/ci/git'
require 'rails_tia/ci/map_comparison'

module RailsTia
  module Ci
    # Read the pull request from CircleCI's variables and its changes from Git. The workflow passes the map between
    # pipelines through the CircleCI cache, because downloading an artifact takes a personal API token.
    class Circleci < Git
      include MapComparison

      class Error < RailsTia::Error; end

      # CircleCI does not provide the base branch of a pull request, so a pipeline of the configured base branch, such
      # as one for a release pull request, runs the full suite.
      def merge_request?
        branch = environment('CIRCLE_BRANCH')
        !branch.empty? && !environment('CIRCLE_PULL_REQUEST').empty? && branch != base_branch
      end

      def labels
        if merge_request? && @config.full_run_labels.any?
          warn '[rails_tia] The circleci adapter cannot read pull request labels, so full_run.labels has no effect. ' \
               'Use a commit message token or RAILS_TIA_FORCE_FULL_RUN to force a full run'
        end
        []
      end

      def commit_message
        super if merge_request?
      end

      def fetch_map_fragments(_dest_dir)
        raise UnsupportedError, 'The circleci adapter does not fetch maps. Restore the map with a restore_cache step instead'
      end

      private

      def missing_map_commit_hint
        'If the clone lacks the map commit, run select in a job that can fetch it from origin.'
      end

      def base_commit
        @base_commit ||= capture('git', 'merge-base', "refs/remotes/origin/#{base_branch}", 'HEAD').strip
      rescue CommandError => e
        raise Error, "Cannot find where the pull request branched from origin/#{base_branch}. Set " \
                     'ci.circleci.base_branch to the target branch and check out the repository with its history. ' \
                     "#{e.message}"
      end

      def base_branch
        branch = @config.circleci_options['base_branch'].to_s
        raise Error, 'Set ci.circleci.base_branch to the target branch of pull requests' if branch.empty?

        branch
      end

      def environment(name) = ENV[name].to_s
    end
  end
end
