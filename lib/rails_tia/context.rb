module RailsTia
  # Prediction inputs collected by a CI adapter.
  # Normalize adapter differences here so Predictor and downstream logic remain CI-independent.
  Context = Struct.new(
    :changed_files,
    :changed_files_since_map,
    :added_files_since_map,
    :map_comparison_error,
    :base_sha,
    :labels,
    :title,
    :commit_message,
    :merge_request,
    :force_full_run,
    keyword_init: true,
  ) do
    def merge_request? = !!merge_request
    def force_full_run? = !!force_full_run

    # changed_files_since_map lists the files that differ between the map commit and base_sha, without those in
    # changed_files. It is nil when the two commits were not compared, and map_comparison_error says why if the
    # comparison failed.
    #
    # added_files_since_map lists the files in base_sha that the map commit lacks, including those in changed_files.
    def initialize(changed_files: [], changed_files_since_map: nil, added_files_since_map: nil,
                   map_comparison_error: nil, base_sha: nil, labels: [], title: nil, commit_message: nil,
                   merge_request: false, force_full_run: false)
      super
    end

    def all_changed_files = changed_files | changed_files_since_map.to_a

    def without_changes_since_map
      self.class.new(**to_h, changed_files_since_map: nil, added_files_since_map: nil)
    end
  end
end
