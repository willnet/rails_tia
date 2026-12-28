require 'rails_tia/ci/git'
require 'rails_tia/ci/map_comparison'

module RailsTia
  module Ci
    # Read the pull request from CircleCI's variables and its changes from Git. The workflow passes the map between
    # pipelines through the CircleCI cache, because downloading an artifact takes a personal API token.
    class Circleci < Git
      include MapComparison

      class Error < RailsTia::Error; end

      # Compared with the configured base branch, a pull request into another branch can seem to lack files that it
      # changes there. Jobs do not know the target by default, so this relies on the workflow to pass it.
      def merge_request?
        branch = environment('CIRCLE_BRANCH')
        return false if branch.empty? || branch == base_branch || environment('CIRCLE_PULL_REQUEST').empty?

        !other_target?
      end

      def context
        if other_target?
          warn "[rails_tia] The pull request targets #{target_branch}, not ci.circleci.base_branch (#{base_branch}), " \
               'so the full suite runs'
        end
        super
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

      def other_target? = !target_branch.nil? && target_branch != base_branch

      def target_branch
        branch = environment('RAILS_TIA_PULL_REQUEST_BASE')
        # CircleCI writes this for a pipeline value that is not set, as in pipelines for pushes.
        branch unless branch.empty? || branch == '<nil>'
      end

      def environment(name) = ENV[name].to_s
    end
  end
end
