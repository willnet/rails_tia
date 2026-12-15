module RailsTia
  # Prediction inputs collected by a CI adapter.
  # Normalize adapter differences here so Predictor and downstream logic remain CI-independent.
  Context = Struct.new(
    :changed_files,
    :labels,
    :title,
    :commit_message,
    :merge_request,
    :force_full_run,
    keyword_init: true,
  ) do
    def merge_request? = !!merge_request
    def force_full_run? = !!force_full_run

    def initialize(changed_files: [], labels: [], title: nil, commit_message: nil, merge_request: false,
                   force_full_run: false)
      super
    end
  end
end
