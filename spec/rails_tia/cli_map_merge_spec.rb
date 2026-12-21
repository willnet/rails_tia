require 'rails_tia/cli'

RSpec.describe 'rails-tia map merge with expected workers' do
  around do |example|
    Dir.mktmpdir do |root|
      @root = root
      @dir = File.join(root, 'fragments')
      @output = File.join(root, 'map.json.gz')
      example.run
    end
  end

  # Merge as outside CI unless an example sets the merging job's metadata. This suite itself runs in CI.
  before { stub_ci }

  def stub_ci(**values)
    allow(ENV).to receive(:[]).and_call_original
    %w(CI_COMMIT_SHA GITHUB_SHA CI_PIPELINE_ID GITHUB_RUN_ID).each do |name|
      allow(ENV).to receive(:[]).with(name).and_return(values[name.to_sym])
    end
  end

  def fragment(name, node:, process:, commit_sha: 'abc123', run_id: '1201', spec: "spec/#{name}_spec.rb")
    map = RailsTia::Map.new(generated_at: Time.now, commit_sha: commit_sha, run_id: run_id,
                            worker: node == :none ? nil : RailsTia::Map::Worker.new(node, process))
    map.add(spec, ["app/#{name}.rb"]) if spec
    map.dump(File.join(@dir, "#{name}.json.gz"))
  end

  def merge(*options)
    RailsTia::Cli.start(['map', 'merge', '--root', @root, '--fragments', @dir, '--output', @output, *options])
  end

  # Two processes on each of two nodes: a and b on unit-0, c and d on system-0.
  def complete_fragments
    fragment('a', node: 'unit-0', process: '1')
    fragment('b', node: 'unit-0', process: '2')
    fragment('c', node: 'system-0', process: '1')
    fragment('d', node: 'system-0', process: '2')
  end

  it 'merges one fragment from every expected node and process' do
    complete_fragments

    expect { expect(merge('--expect-nodes', 'unit-0', '--expect-nodes', 'system-0', '--expect-processes', '2')).to eq(0) }
      .to output(/Merged 4 fragments/).to_stderr
    map = RailsTia::Map.load(@output)
    expect(map.specs.size).to eq(4)
    expect(map.worker).to be_nil
  end

  it 'expects one process without CI_NODE_INDEX by default' do
    fragment('a', node: nil, process: '1')

    expect { expect(merge('--expect-processes', '1')).to eq(0) }.to output(/Merged 1 fragments/).to_stderr
  end

  {
    'a missing process' => [-> { File.delete(File.join(@dir, 'd.json.gz')) },
                            /Missing map fragments from node system-0 process 2$/],
    'a duplicate process' => [-> { fragment('a2', node: 'unit-0', process: '2') },
                              /Duplicate map fragments from node unit-0 process 2: .*a2\.json\.gz and .*b\.json\.gz/],
    'an unexpected node' => [-> { fragment('e', node: 'unit-1', process: '1') },
                             /Unexpected map fragment from node unit-1 process 1: .*e\.json\.gz/],
    'an unexpected process' => [-> { fragment('e', node: 'unit-0', process: '3') },
                                /Unexpected map fragment from node unit-0 process 3/],
    'a fragment without a worker' => [-> { fragment('e', node: :none, process: nil) },
                                      /does not record its CI node and process: .*e\.json\.gz/],
    'an empty fragment' => [-> { fragment('d', node: 'system-0', process: '2', spec: nil) },
                            /Empty map fragment from node system-0 process 2/],
    'a fragment from another CI run' => [-> { fragment('d', node: 'system-0', process: '2', run_id: '1202') },
                                         /different CI runs: .*a\.json\.gz \(1201\) and .*d\.json\.gz \(1202\)/],
    'a fragment without a commit' => [-> { fragment('d', node: 'system-0', process: '2', commit_sha: nil) },
                                      /different commits: .*a\.json\.gz \(abc123\) and .*d\.json\.gz \(none\)/],
  }.each do |problem, (change, error)|
    it "keeps the previous map when the fragments include #{problem}" do
      complete_fragments
      instance_exec(&change)
      File.write(@output, 'previous map')

      expect { expect(merge('--expect-nodes', 'unit-0,system-0', '--expect-processes', '2')).to eq(1) }
        .to output(error).to_stderr
      expect(File.read(@output)).to eq('previous map')
    end
  end

  it 'counts the stale fragment of a failed run as present and keeps the merged map stale' do
    fragment('a', node: nil, process: '1')
    stale = RailsTia::Map.new(commit_sha: 'abc123', run_id: '1201', worker: RailsTia::Map::Worker.new(nil, '2'))
    stale.tap(&:mark_stale!).add('spec/b_spec.rb', []).dump(File.join(@dir, 'b.json.gz'))

    expect { expect(merge('--expect-processes', '2')).to eq(0) }.to output(/Merged 2 fragments/).to_stderr
    expect(RailsTia::Map.load(@output).stale?(max_age_days: 3)).to be(true)
  end

  it 'keeps rejecting a stale fragment in a GitLab map job' do
    fragment('a', node: '3', process: '1')
    stale = RailsTia::Map.new(commit_sha: 'abc123', run_id: '1201', worker: RailsTia::Map::Worker.new('3', '2'))
    stale.tap(&:mark_stale!).add('spec/b_spec.rb', []).dump(File.join(@dir, 'b.json.gz'))
    stub_ci(CI_COMMIT_SHA: 'abc123', CI_PIPELINE_ID: '1201')

    expect { expect(merge('--expect-nodes', '3', '--expect-processes', '2')).to eq(1) }
      .to output(/Invalid or stale map fragment: .*b\.json\.gz/).to_stderr
    expect(File.exist?(@output)).to be(false)
  end

  it 'also checks workers when validating GitLab fragments against the job commit' do
    fragment('a', node: '3', process: '1')
    stub_ci(CI_COMMIT_SHA: 'abc123', CI_PIPELINE_ID: '1201')

    expect { expect(merge('--expect-nodes', '3', '--expect-processes', '2')).to eq(1) }
      .to output(/Missing map fragments from node 3 process 2/).to_stderr
  end

  context 'in a CI job' do
    it 'merges fragments from its own run and commit' do
      complete_fragments
      stub_ci(GITHUB_SHA: 'abc123', GITHUB_RUN_ID: '1201')

      expect { expect(merge('--expect-nodes', 'unit-0,system-0', '--expect-processes', '2')).to eq(0) }
        .to output(/Merged 4 fragments/).to_stderr
    end

    # A reused workspace can keep a complete set from an earlier run when the current workers write nothing.
    {
      'an earlier run' => [{ GITHUB_SHA: 'abc123', GITHUB_RUN_ID: '1300' },
                           /not from the current CI run 1300: .*a\.json\.gz \(1201\)/],
      'another commit' => [{ GITHUB_SHA: 'def456', GITHUB_RUN_ID: '1201' },
                           /not from the current commit def456: .*a\.json\.gz \(abc123\)/],
      'an earlier GitLab pipeline of the same commit' => [{ CI_COMMIT_SHA: 'abc123', CI_PIPELINE_ID: '1300' },
                                                          /not from the current CI run 1300/],
    }.each do |source, (ci, error)|
      it "keeps the previous map when a complete set comes from #{source}" do
        complete_fragments
        File.write(@output, 'previous map')
        stub_ci(**ci)

        expect { expect(merge('--expect-nodes', 'unit-0,system-0', '--expect-processes', '2')).to eq(1) }
          .to output(error).to_stderr
        expect(File.read(@output)).to eq('previous map')
      end
    end
  end

  [
    [%w(--expect-processes 0), /--expect-processes must be a positive integer/],
    [%w(--expect-processes two), /--expect-processes must be a positive integer/],
    [%w(--expect-nodes 0,,1), /--expect-nodes must list distinct, non-empty/],
    [%w(--expect-nodes 0,1 --expect-nodes 1), /--expect-nodes must list distinct, non-empty/],
  ].each do |options, error|
    it "rejects #{options.join(' ')} before reading fragments" do
      expect { expect(merge(*options)).to eq(1) }.to output(error).to_stderr
    end
  end
end
