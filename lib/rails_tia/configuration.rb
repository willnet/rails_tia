require 'yaml'

module RailsTia
  # Load .rails_tia.yml and apply defaults.
  #
  # Match path patterns with File.fnmatch?(FNM_PATHNAME | FNM_EXTGLOB).
  # Use patterns such as config/**/*, as in GitLab CI rules:changes.
  # The pattern config/** does not match nested paths.
  class Configuration
    DEFAULT_PATH = '.rails_tia.yml'.freeze
    FNMATCH_FLAGS = File::FNM_PATHNAME | File::FNM_EXTGLOB
    FULL_RUN_LISTS = %w(paths exclude_paths labels tokens).freeze

    DEFAULTS = {
      'spec_glob' => 'spec/**/*_spec.rb',
      # The single line emitted by select for a full run; use a value accepted by RSpec or a splitting script.
      'full_run_token' => 'spec',
      'select_unmapped_specs' => true,
      'map' => {
        'fragment_dir' => 'tmp/rails_tia/fragments',
        'path' => 'tmp/rails_tia/map.json.gz',
        'max_age_days' => 3,
      },
      'full_run' => {
        'paths' => [],
        'exclude_paths' => [],
        'max_changed_files' => 300,
        'labels' => [],
        'tokens' => [],
      },
      'static_mapping' => [],
      'unrelated_paths' => [],
      'described_class' => { 'enabled' => true },
      'rails' => {
        'enabled' => 'auto',
        'active_record' => true,
        'action_view' => true,
        'object_allocations' => 'auto',
        'constant_reads' => true,
        'app_dirs' => [],
      },
      'ci' => {
        'adapter' => 'auto',
        'gitlab' => {
          'map_ref' => 'master',
          'map_pipeline_source' => 'schedule',
          'map_pipeline_candidates' => 10,
          'map_job_name' => nil,
          'map_artifact_path' => 'tmp/rails_tia/fragments',
        },
        'github_actions' => {
          'map_workflow' => nil,
          'map_event' => 'push',
          'map_artifact_name' => 'rails-tia-map',
        },
        'circleci' => {
          'base_branch' => 'main',
        },
      },
      'metrics_path' => 'tmp/rails_tia/metrics.json',
    }.freeze

    class << self
      def load(path = nil, root: Dir.pwd)
        root = File.expand_path(root)
        path ||= File.join(root, DEFAULT_PATH)
        raw = File.exist?(path) ? (YAML.safe_load_file(path) || {}) : {}
        new(raw, root: root)
      end
    end

    attr_reader :root, :app_dirs

    def initialize(raw, root: Dir.pwd)
      @root = File.expand_path(root)
      raw ||= {}
      @data = deep_merge(DEFAULTS, raw)
      @data['spec_glob'] = @data.fetch('spec_glob').delete_prefix('./')
      @app_dirs = build_app_dirs
      full_run = raw['full_run']
      if full_run.is_a?(Hash)
        # Ignoring the former key would silently stop its tokens from forcing full runs.
        if full_run.key?('commit_message_tokens')
          raise Error, 'full_run.commit_message_tokens was renamed to full_run.tokens, which also matches merge and pull request titles'
        end
        FULL_RUN_LISTS.each { |key| validate_string_list!("full_run.#{key}", full_run[key]) if full_run.key?(key) }
      end
      validate_string_list!('unrelated_paths', raw['unrelated_paths']) if raw.key?('unrelated_paths')
      gitlab = raw.dig('ci', 'gitlab') if raw['ci'].is_a?(Hash)
      if gitlab.is_a?(Hash)
        if gitlab.key?('map_artifact_glob')
          raise Error, 'ci.gitlab.map_artifact_glob was renamed to ci.gitlab.map_artifact_path'
        end
        if gitlab.key?('map_artifact_path')
          @data.dig('ci', 'gitlab')['map_artifact_path'] = artifact_path(gitlab['map_artifact_path'])
        end
        validate_pipeline_source!(gitlab['map_pipeline_source']) if gitlab.key?('map_pipeline_source')
        validate_pipeline_candidates!(gitlab['map_pipeline_candidates']) if gitlab.key?('map_pipeline_candidates')
      end
      rails = raw['rails']
      if rails.is_a?(Hash) && rails.key?('form_allocations') && !rails.key?('object_allocations')
        warn '[rails_tia] rails.form_allocations is deprecated; use rails.object_allocations to configure tracking for all application classes'
        @data.fetch('rails')['object_allocations'] = rails.fetch('form_allocations')
      end
      @constant_reads = boolean('rails.constant_reads', dig('rails', 'constant_reads'))
      @select_unmapped_specs = boolean('select_unmapped_specs', @data['select_unmapped_specs'])
      @allocation_mode = case dig('rails', 'object_allocations')
                         when true, 'true' then true
                         when false, 'false' then false
                         when 'auto' then 'auto'
                         else raise Error, 'rails.object_allocations must be true, false or auto'
                         end
    end

    def spec_glob = @data.fetch('spec_glob')
    def full_run_token = @data.fetch('full_run_token')
    def select_unmapped_specs? = @select_unmapped_specs
    def metrics_path = absolute(@data.fetch('metrics_path'))

    def map_fragment_dir = absolute(dig('map', 'fragment_dir'))
    def map_path = absolute(dig('map', 'path'))
    def map_max_age_days = dig('map', 'max_age_days')

    def full_run_paths = dig('full_run', 'paths')
    def max_changed_files = dig('full_run', 'max_changed_files')
    def full_run_labels = dig('full_run', 'labels')
    def full_run_tokens = dig('full_run', 'tokens')

    def static_mapping_rules = @data.fetch('static_mapping')
    def described_class_enabled? = dig('described_class', 'enabled')

    def ci_adapter = dig('ci', 'adapter')
    def gitlab_options = dig('ci', 'gitlab')
    def github_actions_options = dig('ci', 'github_actions')
    def circleci_options = dig('ci', 'circleci')

    def constant_reads_enabled? = @constant_reads

    def object_allocations_required? = @allocation_mode == true

    def object_allocations_enabled?
      @allocation_mode == 'auto' ? RUBY_ENGINE == 'ruby' : @allocation_mode
    end

    def active_record_enabled? = dig('rails', 'active_record')
    def action_view_enabled? = dig('rails', 'action_view')

    # In auto mode, enable support when Rails is loaded.
    # Enable eager-load handling and model dependency supplementation by default to avoid silently losing accuracy.
    def rails_enabled?
      value = dig('rails', 'enabled')
      return !!value unless value == 'auto'

      defined?(::Rails) ? true : false
    end

    # Overlapping brace alternatives such as spec/{**,models}/*_spec.rb make Dir.glob return a file twice.
    def all_specs
      Dir.chdir(@root) { Dir.glob(spec_glob).uniq.sort }
    end

    def spec_file?(path) = File.fnmatch?(spec_glob, path, FNMATCH_FLAGS)

    def full_run_path?(path)
      full_run_paths.any? { |pattern| File.fnmatch?(pattern, path, FNMATCH_FLAGS) } &&
        dig('full_run', 'exclude_paths').none? { |pattern| File.fnmatch?(pattern, path, FNMATCH_FLAGS) }
    end

    def unrelated_path?(path)
      @data.fetch('unrelated_paths').any? { |pattern| File.fnmatch?(pattern, path, FNMATCH_FLAGS) }
    end

    def absolute(path)
      return path if path.nil?

      File.absolute_path?(path) ? path : File.join(@root, path)
    end

    private

    def boolean(key, value)
      case value
      when true, 'true' then true
      when false, 'false' then false
      else raise Error, "#{key} must be true or false"
      end
    end

    def build_app_dirs
      extra = dig('rails', 'app_dirs')
      unless extra.is_a?(Array) && extra.all? { |dir| valid_application_directory?(dir) }
        raise Error, 'rails.app_dirs must be a list of project-relative directories or globs without .. components'
      end

      dirs = extra.flat_map { |dir| directory_glob?(dir) ? matching_directories(dir) : [dir] }
      (%w[app lib] + dirs).uniq.freeze
    end

    # As a glob, an existing directory named packs/billing[v1] would not match itself and would silently go untracked.
    def directory_glob?(dir)
      dir.match?(/[*?\[{]/) && !File.directory?(File.join(@root, dir))
    end

    # Expand globs such as packs/*/app once, so constant and allocation tracking search the same directories.
    def matching_directories(pattern)
      Dir.glob(pattern, base: @root).filter_map do |match|
        path = File.join(@root, match)
        next unless File.directory?(path)

        @real_root ||= File.join(File.realpath(@root), '')
        unless File.join(File.realpath(path), '').start_with?(@real_root)
          raise Error, "rails.app_dirs pattern #{pattern.inspect} matches #{match}, which resolves outside the project"
        end

        match.chomp('/')
      end
    end

    def valid_application_directory?(dir)
      return false unless dir.is_a?(String) && !dir.strip.empty? && !dir.include?("\0")

      path = File::ALT_SEPARATOR ? dir.tr(File::ALT_SEPARATOR, '/') : dir
      !File.absolute_path?(path) && !path.split('/').include?('..')
    end

    # Artifact paths are matched against archive entries and sent in API URLs, so keep them inside the artifacts.
    # A leading ./ is dropped because archive entries never start with it.
    def artifact_path(value)
      # An empty value makes the GitLab adapter use map.fragment_dir.
      return value if value.nil? || value == ''

      path = value.is_a?(String) ? value.sub(%r{\A(?:\./)+}, '') : nil
      segments = path&.chomp('/')&.split('/', -1)
      if path.nil? || path.start_with?('/') || segments.empty? || segments.any? { |segment| ['', '.', '..'].include?(segment) }
        raise Error, "ci.gitlab.map_artifact_path must be a relative path inside the job artifacts: #{value.inspect}"
      end

      path
    end

    # An empty token would match every title and commit message.
    def validate_string_list!(name, value)
      return if value.is_a?(Array) && value.all? { |item| item.is_a?(String) && !item.empty? }

      raise Error, "#{name} must be a list of non-empty strings: #{value.inspect}"
    end

    def validate_pipeline_source!(value)
      sources = value.is_a?(Array) ? value : [value]
      return if !sources.empty? && sources.all? { |source| source.is_a?(String) && !source.empty? && source == source.strip }

      raise Error, "ci.gitlab.map_pipeline_source must be a pipeline source or a non-empty list of sources: #{value.inspect}"
    end

    # GitLab returns at most 100 pipelines per page, and one page per source keeps fetching bounded.
    def validate_pipeline_candidates!(value)
      return if value.is_a?(Integer) && value.between?(1, 100)

      raise Error, "ci.gitlab.map_pipeline_candidates must be an integer from 1 to 100: #{value.inspect}"
    end

    def dig(*keys) = @data.dig(*keys)

    def deep_merge(base, override)
      base.merge(override) do |_key, old, new|
        old.is_a?(Hash) && new.is_a?(Hash) ? deep_merge(old, new) : new
      end
    end
  end
end
