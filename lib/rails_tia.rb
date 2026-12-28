require 'rails_tia/version'
require 'rails_tia/configuration'
require 'rails_tia/context'
require 'rails_tia/map'
require 'rails_tia/static_mapping'
require 'rails_tia/fallback'
require 'rails_tia/predictor'

# Do not load these entry points here: the formatter requires rspec-core to be loaded,
# while boot must start Coverage as early as possible.
module RailsTia
  class Error < StandardError; end

  class << self
    attr_writer :config

    def config
      @config ||= Configuration.load(ENV['RAILS_TIA_CONFIG'])
    end

    # Record the commit used to generate the map for freshness checks
    # and for investigating missed predictions.
    def commit_sha
      ENV['CI_COMMIT_SHA'] || ENV['GITHUB_SHA'] || ENV['CIRCLE_SHA1']
    end

    # On CircleCI, rerunning failed jobs starts another workflow in the same pipeline. The workflow ID would therefore
    # tell apart the fragments that were collected before and after the rerun.
    def run_id
      ENV['GITHUB_RUN_ID'] || ENV['CI_PIPELINE_ID'] || ENV['CIRCLE_PIPELINE_ID']
    end

    # CircleCI also numbers the only container of a job without parallelism. Like GitLab, leave that one unnamed,
    # because map merge expects a node only when --expect-nodes lists it.
    def node_index(env = ENV)
      node = env['CI_NODE_INDEX'].to_s
      node = env['CIRCLE_NODE_INDEX'].to_s if node.empty? && env['CIRCLE_NODE_TOTAL'].to_i > 1
      node unless node.empty?
    end
  end
end
