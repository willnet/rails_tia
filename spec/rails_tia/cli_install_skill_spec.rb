require 'rails_tia/cli'

RSpec.describe 'install-skill' do
  let(:skill) { File.binread(File.expand_path('../../skills/rails-tia/SKILL.md', __dir__)) }
  let(:codex) { '.agents/skills/rails-tia/SKILL.md' }
  let(:claude) { '.claude/skills/rails-tia/SKILL.md' }

  def install(root, *options)
    RailsTia::Cli.start(['install-skill', '--root', root, *options])
  end

  { 'AGENTS.md' => :codex, '.codex/config.toml' => :codex, '.agents/skills/other/SKILL.md' => :codex,
    'CLAUDE.md' => :claude, '.claude/settings.json' => :claude }.each do |marker, agent|
    it "installs the bundled skill for #{agent} when it finds #{marker}" do
      with_project([marker]) do |root|
        expect { expect(install(root)).to eq(0) }.to output(/Created/).to_stdout
        expect(File.binread(File.join(root, agent == :codex ? codex : claude))).to eq(skill)
      end
    end
  end

  [[], %w[AGENTS.md CLAUDE.md]].each do |markers|
    it "requires an explicit agent with #{markers.size} matching agents" do
      with_project(markers) do |root|
        expect { expect(install(root)).to eq(1) }.to output(/--agent codex or --agent claude-code/).to_stderr
        expect(Dir.children(root)).to match_array(markers)
      end
    end
  end

  it 'honors the explicit agent and leaves an identical skill untouched' do
    with_project(['AGENTS.md']) do |root|
      args = [root, '--agent', 'claude-code']
      expect { expect(install(*args)).to eq(0) }.to output(/Created/).to_stdout
      expect(File.exist?(File.join(root, codex))).to be(false)
      path = File.join(root, claude)
      File.utime(0, 0, path)
      expect { expect(install(*args)).to eq(0) }.to output(/Already up to date/).to_stdout
      expect(File.mtime(path).to_i).to eq(0)
    end
  end

  it 'only replaces a different skill with --force' do
    with_project([codex]) do |root|
      path = File.join(root, codex)
      original = File.binread(path)
      expect { expect(install(root, '--agent', 'codex')).to eq(1) }.to output(/--force/).to_stderr
      expect(File.binread(path)).to eq(original)
      expect { expect(install(root, '--force')).to eq(0) }.to output(/Updated/).to_stdout
      expect(File.binread(path)).to eq(skill)
    end
  end

  it 'rejects unsupported agents before writing files' do
    with_project([]) do |root|
      expect { expect(install(root, '--agent', 'unknown')).to eq(1) }.to output(/invalid argument/).to_stderr
      expect(Dir.children(root)).to be_empty
    end
  end

  it 'does not overwrite a linked gem skill even with --force' do
    with_project(['gem/SKILL.md']) do |root|
      FileUtils.mkdir_p(File.join(root, '.agents/skills'))
      File.symlink(File.join(root, 'gem'), File.join(root, File.dirname(codex)))
      expect { expect(install(root, '--force')).to eq(1) }.to output(/symbolic link/).to_stderr
      expect(File.read(File.join(root, 'gem/SKILL.md'))).to eq("# gem/SKILL.md\n")
    end
  end
end
