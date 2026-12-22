require 'erb'
require 'json'
require 'pathname'
require 'yaml'

module RailsTia
  # Render the configuration that init writes, adapted to the directories and settings found in the project.
  class Preset
    SPEC_GLOBS = { 'rspec' => Configuration::DEFAULTS.fetch('spec_glob'), 'minitest' => 'test/**/*_test.rb' }.freeze
    PACKS_SPEC_GLOB = '{spec,packs/*/spec}/**/*_spec.rb'.freeze
    PACKS_FULL_RUN_TOKEN = '__ALL_SPECS__'.freeze
    SHAKAPACKER_CONFIG = 'config/shakapacker.yml'.freeze

    # Problems and next steps that the generated file cannot express. Available after render.
    attr_reader :notices

    def initialize(root:, runner:, config_path:)
      @root = File.expand_path(root)
      @runner = runner
      @config_path = config_path
      @notices = []
    end

    def render
      @shakapacker_source = find_shakapacker_source
      add_pack_notices if @runner == 'rspec'
      template = File.read(File.join(__dir__, 'templates', "#{@runner}.yml.erb"))
      ERB.new(template, trim_mode: '-').result(binding)
    end

    private

    attr_reader :shakapacker_source

    def packs?
      return @packs if defined?(@packs)

      @packs = @runner == 'rspec' && Dir.glob('packs/*/spec/', base: @root).any?
    end

    def spec_glob = packs? ? PACKS_SPEC_GLOB : SPEC_GLOBS.fetch(@runner)

    def config_path_pattern
      root_prefix = File.join(File.realpath(@root), '')
      absolute = File.join(File.realpath(File.dirname(@config_path)), File.basename(@config_path))
      return unless absolute.start_with?(root_prefix)

      absolute.delete_prefix(root_prefix).gsub(/[\\*?\[\]{}]/) { |char| "\\#{char}" }
    end

    def add_pack_notices
      if packs?
        @notices << "Found packs/*/spec. A full run prints #{PACKS_FULL_RUN_TOKEN}, which the script that runs the selection " \
                    "must replace with every spec directory, for example: bundle exec rspec --pattern '**/*_spec.rb' spec packs " \
                    '(see "Packs" in docs/usage.md)'
      end

      outside = Dir.glob('packs/**/*_spec.rb', base: @root).sort
                   .reject { |path| File.fnmatch?(spec_glob, path, Configuration::FNMATCH_FLAGS) }
      return if outside.empty?

      @notices << "Specs under packs/ that do not match spec_glob #{spec_glob}, so changing one does not select it: " \
                  "#{outside.size}. Adjust spec_glob to include #{outside.first(5).join(', ')}#{', ...' if outside.size > 5}. " \
                  'The settings that deeper packs need are under "Packs" in docs/usage.md'
      return if packs?

      # Widening spec_glob alone would count these specs in the suite while full runs and maps still leave them out.
      @notices << "Without packs/*/spec, a full run prints #{Configuration::DEFAULTS.fetch('full_run_token')}, which can leave out " \
                  "specs under packs/. Set full_run_token to #{PACKS_FULL_RUN_TOKEN} and use the selection script and " \
                  'collection command under "Packs" in docs/usage.md'
    end

    # The directory that Shakapacker compiles in tests, or nil when the preset's own rules already cover it.
    def find_shakapacker_source
      file = File.join(@root, SHAKAPACKER_CONFIG)
      return unless File.file?(file)

      source = configured_shakapacker_source(YAML.safe_load_file(file, aliases: true))
      return if source.nil?
      return add_shakapacker_notice("source_path is #{source.inspect}") unless project_directory?(source)

      source = Pathname(source).cleanpath.to_s
      source unless "#{source}/".match?(%r{\Aapp/(?:javascript|assets)/})
    rescue Psych::Exception => e
      add_shakapacker_notice(e.message)
    end

    # Shakapacker itself falls back to the production section, and then to app/javascript.
    def configured_shakapacker_source(settings)
      section = settings['test'] || settings['production'] if settings.is_a?(Hash)
      section['source_path'] if section.is_a?(Hash)
    end

    def project_directory?(source)
      return false unless source.is_a?(String) && !source.include?('<%') && !File.absolute_path?(source)

      path = Pathname(source).cleanpath
      path.to_s != '.' && path.each_filename.first != '..'
    end

    def add_shakapacker_notice(reason)
      @notices << "Cannot use source_path from #{SHAKAPACKER_CONFIG} (#{reason}). " \
                  'Add your JavaScript directory to the static_mapping rule for browser-side files.'
      nil
    end
  end
end
