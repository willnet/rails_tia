require 'tempfile'

module RailsTia
  class SkillInstaller
    DIRECTORIES = { 'codex' => '.agents', 'claude-code' => '.claude' }.freeze
    SOURCE = File.expand_path('../../skills/rails-tia/SKILL.md', __dir__)

    def initialize(root)
      @root = root
    end

    def install(agent:, force:)
      contents = File.binread(SOURCE)
      path = destination(agent || detect_agent)
      unless File.exist?(path)
        File.open(path, 'wbx') { |file| file.write(contents) }
        return "Created #{path}"
      end

      raise Error, "#{path} is not a regular file" unless File.file?(path)
      return "Already up to date: #{path}" if File.binread(path) == contents
      raise Error, "#{path} differs from the bundled skill. Use --force to replace it." unless force

      Tempfile.create('skill', File.dirname(path)) do |file|
        file.binmode.write(contents)
        file.chmod(File.stat(path).mode & 0o777)
        file.close
        File.rename(file.path, path)
      end
      "Updated #{path}"
    end

    private

    def destination(agent)
      path = @root
      [DIRECTORIES.fetch(agent), 'skills', 'rails-tia'].each do |part|
        path = File.join(path, part)
        reject_symlink(path)
        Dir.mkdir(path) unless File.directory?(path)
      end

      path = File.join(path, 'SKILL.md')
      reject_symlink(path)
      path
    end

    def detect_agent
      agents = []
      agents << 'codex' if %w[AGENTS.md .codex .agents].any? { |name| File.exist?(File.join(@root, name)) }
      agents << 'claude-code' if %w[CLAUDE.md .claude].any? { |name| File.exist?(File.join(@root, name)) }
      return agents.first if agents.size == 1

      raise Error, 'Could not identify a single agent. Specify --agent codex or --agent claude-code.'
    end

    def reject_symlink(path)
      raise Error, "Refusing to install through a symbolic link: #{path}" if File.symlink?(path)
    end
  end
end
