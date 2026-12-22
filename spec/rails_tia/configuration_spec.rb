RSpec.describe RailsTia::Configuration do
  it 'validates constant tracking even when Rails tracking is disabled' do
    config = { 'rails' => { 'enabled' => false, 'constant_reads' => 'invalid' } }
    expect { described_class.new(config) }.to raise_error(RailsTia::Error, /rails.constant_reads/)
  end

  it 'accepts only booleans for select_unmapped_specs and enables it by default' do
    expect(described_class.new({})).to be_select_unmapped_specs
    expect(described_class.new({ 'select_unmapped_specs' => false })).not_to be_select_unmapped_specs
    ['no', nil, 0].each do |value|
      expect { described_class.new({ 'select_unmapped_specs' => value }) }
        .to raise_error(RailsTia::Error, 'select_unmapped_specs must be true or false')
    end
  end

  it 'validates app_dirs when loading configuration even if allocation tracking is disabled' do
    ['components', ['/outside'], ['components/../other'], ["invalid\0path"]].each do |dirs|
      config = { 'rails' => { 'app_dirs' => dirs, 'object_allocations' => false } }
      expect { described_class.new(config) }.to raise_error(RailsTia::Error, /rails.app_dirs/)
    end
  end

  it 'rejects app_dirs globs that are absolute or leave the project' do
    [['/srv/packs/*/app'], ['packs/../*/app']].each do |dirs|
      expect { described_class.new({ 'rails' => { 'app_dirs' => dirs } }) }
        .to raise_error(RailsTia::Error, /rails.app_dirs must be a list of project-relative directories or globs/)
    end
  end

  it 'expands app_dirs globs to the directories that exist in the project' do
    with_project(%w(packs/billing/app/a.rb packs/billing/lib/b.rb packs/users/app/c.rb packs/app components/d.rb)) do |root|
      config = described_class.new({ 'rails' => { 'app_dirs' => ['packs/*/app', 'packs/*/lib', 'packs/{billing,users}/app/',
                                                                  'packs/*/missing', 'components'] } }, root: root)

      expect(config.app_dirs)
        .to eq(%w(app lib packs/billing/app packs/users/app packs/billing/lib components))
    end
  end

  it 'keeps an app_dirs entry that names an existing directory even when it contains glob characters' do
    with_project(%w(packs/billing[v1]/app/a.rb packs/billingv/app/b.rb)) do |root|
      config = described_class.new({ 'rails' => { 'app_dirs' => ['packs/billing[v1]/app'] } }, root: root)

      expect(config.app_dirs).to eq(['app', 'lib', 'packs/billing[v1]/app'])
    end
  end

  it 'rejects an app_dirs glob that matches a directory linked from outside the project' do
    Dir.mktmpdir do |outside|
      with_project(%w(packs/billing/app/a.rb)) do |root|
        File.symlink(outside, File.join(root, 'packs/shared'))

        expect { described_class.new({ 'rails' => { 'app_dirs' => ['packs/*'] } }, root: root) }
          .to raise_error(RailsTia::Error, %r{"packs/\*" matches packs/shared, which resolves outside the project})
      end
    end
  end

  it 'rejects the former commit message token key so its tokens cannot be ignored' do
    old = { 'full_run' => { 'commit_message_tokens' => ['[run all tests]'] } }

    expect { described_class.new(old) }.to raise_error(RailsTia::Error, /renamed to full_run.tokens/)
    expect(described_class.new({ 'full_run' => { 'tokens' => ['[run all tests]'] } }).full_run_tokens)
      .to eq(['[run all tests]'])
    expect(described_class.new({}).full_run_tokens).to eq([])
  end

  it 'rejects full-run lists that are not lists of non-empty strings' do
    { 'exclude_paths' => 'config/locales/**/*', 'tokens' => [''], 'labels' => [nil], 'paths' => nil }.each do |key, value|
      expect { described_class.new({ 'full_run' => { key => value } }) }
        .to raise_error(RailsTia::Error, /full_run.#{key} must be a list of non-empty strings/)
    end
    expect { described_class.new({ 'full_run' => { 'tokens' => [], 'exclude_paths' => %w(config/locales/**/*) } }) }
      .not_to raise_error
  end

  it 'matches unrelated_paths and rejects a value that is not a list of non-empty strings' do
    config = described_class.new({ 'unrelated_paths' => %w(*.txt docs/**/*) })

    expect(config.unrelated_path?('NOTES.txt')).to be(true)
    expect(config.unrelated_path?('docs/guides/setup.md')).to be(true)
    expect(config.unrelated_path?('app/NOTES.txt')).to be(false)
    expect(described_class.new({}).unrelated_path?('NOTES.txt')).to be(false)
    expect { described_class.new({ 'unrelated_paths' => '*.md' }) }
      .to raise_error(RailsTia::Error, /unrelated_paths must be a list of non-empty strings/)
  end

  it 'leaves paths matching full_run.exclude_paths out of the full-run paths' do
    config = described_class.new({ 'full_run' => { 'paths' => %w(config/**/*), 'exclude_paths' => %w(config/locales/**/*) } })

    expect(config.full_run_path?('config/routes.rb')).to be(true)
    expect(config.full_run_path?('config/locales/ja.yml')).to be(false)
    expect(config.full_run_path?('config/locales/admin/en.yml')).to be(false)
    expect(described_class.new({ 'full_run' => { 'paths' => %w(config/**/*) } }).full_run_path?('config/locales/ja.yml'))
      .to be(true)
  end

  it 'reads the GitLab artifact path and rejects the former key' do
    config = described_class.new({ 'ci' => { 'gitlab' => { 'map_artifact_path' => 'tmp/rails_tia/node-map.json.gz' } } })
    expect(config.gitlab_options.fetch('map_artifact_path')).to eq('tmp/rails_tia/node-map.json.gz')

    old = { 'ci' => { 'gitlab' => { 'map_artifact_glob' => 'tmp/rails_tia/fragments' } } }
    expect { described_class.new(old) }.to raise_error(RailsTia::Error, /renamed to ci.gitlab.map_artifact_path/)
  end

  it 'keeps the default GitLab artifact directory when only the local fragment directory changes' do
    config = described_class.new({
      'ci' => { 'gitlab' => { 'map_job_name' => 'map' } },
      'map' => { 'fragment_dir' => 'other/fragments' },
    })
    expect(config.gitlab_options.fetch('map_artifact_path')).to eq('tmp/rails_tia/fragments')
  end

  it 'keeps the GitLab artifact path inside the artifacts' do
    path = ->(value) { described_class.new({ 'ci' => { 'gitlab' => { 'map_artifact_path' => value } } }).gitlab_options['map_artifact_path'] }

    expect(path.call('./tmp/rails_tia/node-map.json.gz')).to eq('tmp/rails_tia/node-map.json.gz')
    expect(path.call('tmp/rails_tia/fragments/')).to eq('tmp/rails_tia/fragments/')
    expect(path.call('tmp/**/*.json.gz')).to eq('tmp/**/*.json.gz')
    expect(path.call(nil)).to be_nil
    ['/tmp/map.json', '../map.json', 'tmp/../map.json', 'tmp//map.json', 'tmp/./map.json', '.', './', 3].each do |value|
      expect { path.call(value) }.to raise_error(RailsTia::Error, /map_artifact_path must be a relative path/)
    end
  end

  it 'reports the former GitLab key from the CLI without a backtrace' do
    Dir.mktmpdir do |root|
      File.write(File.join(root, '.rails_tia.yml'), "ci:\n  gitlab:\n    map_artifact_glob: tmp/rails_tia/fragments\n")
      require 'rails_tia/cli'
      expect { expect(RailsTia::Cli.start(['doctor', '--root', root])).to eq(1) }
        .to output(/\[rails_tia\] ci.gitlab.map_artifact_glob was renamed/).to_stderr
    end
  end

  it 'accepts one GitLab pipeline source or a list and rejects empty values' do
    gitlab = ->(options) { described_class.new({ 'ci' => { 'gitlab' => options } }).gitlab_options }

    expect(gitlab.call({})).to include('map_pipeline_source' => 'schedule', 'map_pipeline_candidates' => 10)
    expect(gitlab.call('map_pipeline_source' => %w(push schedule))).to include('map_pipeline_source' => %w(push schedule))
    [nil, '', ' ', ' push', [], [''], ['push', nil], 3].each do |value|
      expect { gitlab.call('map_pipeline_source' => value) }
        .to raise_error(RailsTia::Error, /map_pipeline_source must be a pipeline source/)
    end
  end

  it 'limits the number of GitLab pipeline candidates' do
    candidates = ->(value) { described_class.new({ 'ci' => { 'gitlab' => { 'map_pipeline_candidates' => value } } }) }

    expect(candidates.call(1).gitlab_options['map_pipeline_candidates']).to eq(1)
    expect(candidates.call(100).gitlab_options['map_pipeline_candidates']).to eq(100)
    [0, 101, -1, '10', 2.5, nil].each do |value|
      expect { candidates.call(value) }.to raise_error(RailsTia::Error, /map_pipeline_candidates must be an integer from 1 to 100/)
    end
  end
end
