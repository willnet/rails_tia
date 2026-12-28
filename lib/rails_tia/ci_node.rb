module RailsTia
  module CiNode
    # CircleCI also numbers the only container of a job without parallelism. Like GitLab, leave that one unnamed,
    # because map merge expects a node only when --expect-nodes lists it.
    def self.index(env = ENV)
      node = env['CI_NODE_INDEX'].to_s
      node = env['CIRCLE_NODE_INDEX'].to_s if node.empty? && env['CIRCLE_NODE_TOTAL'].to_i > 1
      node unless node.empty?
    end
  end
end
