require 'open3'
require 'rails_tia/ci/git'

module RailsTia
  module Ci
    # List the files changed between two commits of the checked-out repository.
    #
    # A two-dot diff needs no common ancestor, so a shallow clone only needs the base commit.
    class CommitDiff
      FULL_SHA = /\A(?:\h{40}|\h{64})\z/

      def initialize(root)
        @root = root
      end

      # --no-renames lists a rename as a deletion and an addition, so the old path's dependents are selected too.
      def changed_files(base, head)
        fetch_commit(base)
        git('diff', '--relative', '--name-only', '--no-renames', '-z', base, head, '--').split("\0")
      end

      # List the files changed anywhere in the repository, with paths from its top.
      def repository_files(base, head, only_added: false)
        fetch_commit(base)
        filter = only_added ? ['--diff-filter=A'] : []
        git('-c', 'diff.relative=false', 'diff', '--name-only', '--no-renames', *filter, '-z', base, head, '--').split("\0")
      end

      # Convert paths from the top of the repository to project paths. Files outside the project keep their paths.
      def project_paths(files)
        prefix = git('rev-parse', '--show-prefix').chomp
        files.map { |path| path.delete_prefix(prefix) }
      end

      def commit_time(sha)
        fetch_commit(sha)
        Time.at(Integer(git('log', '-1', '--format=%ct', sha)))
      end

      # Resolve a revision to the full SHA of its commit. Only a full SHA is fetched when missing,
      # because a shallow clone cannot resolve other revisions without the history they name.
      def resolve(revision)
        raise RailsTia::Error, "Revision must not start with '-': #{revision.inspect}" if revision.start_with?('-')

        fetch_commit(revision) if revision.match?(FULL_SHA)
        stdout, stderr, status = Open3.capture3('git', 'rev-parse', '--verify', '--quiet', "#{revision}^{commit}",
                                                chdir: @root)
        return stdout.strip if status.success?

        detail = stderr.strip.empty? ? 'Pass a full commit SHA to fetch a commit missing from the clone' : stderr.strip
        raise RailsTia::Error, "Cannot resolve #{revision.inspect} to a commit: #{detail}"
      end

      # Fetch a commit that the clone lacks. A caller that must not rely on origin passes a URL, and the credentials
      # for it in env, which unlike arguments and .git/config leaves them out of process lists and later steps.
      #
      # --depth would turn a complete clone into a shallow one, so it is used only when the clone is already shallow.
      def fetch_commit(sha, remote: 'origin', env: {})
        return if git_succeeds?('cat-file', '-e', "#{sha}^{commit}")

        depth = git('rev-parse', '--is-shallow-repository').strip == 'true' ? ['--depth=1'] : []
        git('fetch', '--no-tags', '--quiet', *depth, remote, sha, env: env)
      end

      private

      def git(*arguments, env: {})
        stdout, stderr, status = Open3.capture3(env, 'git', *arguments, chdir: @root)
        raise Git::CommandError, "Command failed: git #{arguments.join(' ')}: #{stderr.strip}" unless status.success?

        stdout
      end

      def git_succeeds?(*arguments)
        Open3.capture3('git', *arguments, chdir: @root).last.success?
      end
    end
  end
end
