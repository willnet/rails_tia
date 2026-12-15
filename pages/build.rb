# frozen_string_literal: true

# Stages the README and docs/ as a Jekyll source directory for GitHub Pages.
#
# Usage: ruby pages/build.rb OUTPUT_DIR
#
# The Markdown files stay readable on GitHub, so their relative links point at
# repository paths. This script rewrites links between published pages to the
# generated HTML and links to other repository files to GitHub at the built
# commit.

require 'fileutils'
require 'pathname'
require 'yaml'

ROOT = Pathname.new(File.expand_path('..', __dir__))
SKELETON = ROOT.join('pages/site')
NAV_ORDER = %w[
  README.md
  docs/usage.md
  docs/configuration.md
  docs/github-actions.md
  docs/gitlab-ci.md
  docs/audit.md
  docs/reports.md
  docs/design.md
].freeze

def published_paths
  docs = Dir.chdir(ROOT) { Dir['docs/*.md'] }.sort
  NAV_ORDER.select { |path| ROOT.join(path).file? } | docs
end

def output_path(source)
  source == 'README.md' ? 'index.md' : source
end

def html_path(source)
  output_path(source).sub(/\.md\z/, '.html')
end

def repository_url
  server = ENV.fetch('GITHUB_SERVER_URL', 'https://github.com')
  "#{server}/#{ENV.fetch('GITHUB_REPOSITORY', 'willnet/rails_tia')}"
end

def revision
  ENV['GITHUB_SHA'] || Dir.chdir(ROOT) { `git rev-parse HEAD`.strip }
end

def title_of(markdown, source)
  markdown[/^# (.+)$/, 1] or abort "#{source}: missing a level-one heading"
end

def rewrite_target(target, source, published)
  return target if target.match?(%r{\A([a-z][a-z0-9+.-]*:|#|/)}i)

  path, anchor = target.split('#', 2)
  resolved = ROOT.join(File.dirname(source), path).cleanpath
  repo_path = resolved.relative_path_from(ROOT).to_s
  abort "#{source}: broken link to #{target}" unless resolved.exist? && !repo_path.start_with?('..')

  rewritten =
    if published.include?(repo_path)
      Pathname.new(html_path(repo_path)).relative_path_from(Pathname.new(File.dirname(output_path(source)))).to_s
    else
      "#{repository_url}/#{resolved.directory? ? 'tree' : 'blob'}/#{revision}/#{repo_path}"
    end
  anchor ? "#{rewritten}##{anchor}" : rewritten
end

def rewrite_links(markdown, source, published)
  in_fence = false
  markdown.each_line.map do |line|
    in_fence = !in_fence if line.match?(/\A\s*(```|~~~)/)
    next line if in_fence

    line.gsub(/\]\(([^)\s]+)\)/) { "](#{rewrite_target(Regexp.last_match(1), source, published)})" }
  end.join
end

output = ARGV.fetch(0) { abort 'Usage: ruby pages/build.rb OUTPUT_DIR' }
FileUtils.rm_rf(output)
FileUtils.mkdir_p(output)
FileUtils.cp_r("#{SKELETON}/.", output)

published = published_paths
navigation = published.map do |source|
  markdown = ROOT.join(source).read
  title = title_of(markdown, source)
  destination = File.join(output, output_path(source))
  FileUtils.mkdir_p(File.dirname(destination))
  # Guide examples contain GitHub Actions expressions such as ${{ github.sha }},
  # which Liquid would otherwise evaluate.
  File.write(destination, <<~PAGE)
    #{YAML.dump('title' => title, 'source' => source)}---
    {% raw %}
    #{rewrite_links(markdown, source, published)}
    {% endraw %}
  PAGE
  { 'title' => source == 'README.md' ? 'Overview' : title, 'url' => "/#{html_path(source).delete_suffix('index.html')}" }
end

FileUtils.mkdir_p(File.join(output, '_data'))
File.write(File.join(output, '_data/navigation.yml'), YAML.dump(navigation))
File.write(File.join(output, '_data/repository.yml'),
           YAML.dump('url' => repository_url, 'revision' => revision))
