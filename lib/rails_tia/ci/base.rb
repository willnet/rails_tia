module RailsTia
  module Ci
    # CI adapter interface.
    # Keep CI-specific details behind this interface so Predictor and downstream logic stay CI-independent.
    class Base
      class UnsupportedError < StandardError; end

      def initialize(config)
        @config = config
      end

      def self.available?
        false
      end

      # Collect inputs for prediction.
      def context
        Context.new(
          changed_files: changed_files,
          base_sha: base_sha,
          labels: labels,
          title: title,
          commit_message: commit_message,
          merge_request: merge_request?,
        )
      end

      def changed_files = raise(NotImplementedError)
      def merge_request? = raise(NotImplementedError)
      def base_sha = nil
      def labels = []
      def title = nil
      def commit_message = nil
      def map_download_dir = @config.map_fragment_dir

      # List the files that differ between the map commit and base_sha, without those in changed_files.
      # Return nil if the adapter does not compare them.
      def changed_files_since_map(_map_commit) = nil

      # List the files in base_sha that the map commit lacks, including those in changed_files, or return nil as above.
      def added_files_since_map(_map_commit) = nil

      # Download map fragments to dest_dir and return their paths.
      def fetch_map_fragments(_dest_dir)
        raise UnsupportedError, "#{self.class.name} does not support map fetching"
      end
    end
  end
end
