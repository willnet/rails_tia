# frozen_string_literal: true

# Stages the README, docs/, and their Japanese translations as a Jekyll source
# directory for GitHub Pages.
#
# Usage: ruby pages/build.rb OUTPUT_DIR
#
# The Markdown files stay readable on GitHub, so their relative links point at
# repository paths. This script rewrites links between published pages to the
# generated HTML and links to other repository files to GitHub at the built
# commit.

require 'fileutils'
require 'pathname'
require 'uri'
require 'yaml'

ROOT = Pathname.new(File.expand_path('..', __dir__))
SKELETON = ROOT.join('pages/site')
NAV_ORDER = %w[
  README.md
  docs/usage.md
  docs/configuration.md
  docs/github-actions.md
  docs/gitlab-ci.md
  docs/circleci.md
  docs/audit.md
  docs/reports.md
  docs/design.md
].freeze
OVERVIEW_TITLES = { 'en' => 'Overview', 'ja' => '概要' }.freeze

def english_pages
  docs = Dir.chdir(ROOT) { Dir['docs/*.md'] }.sort
  NAV_ORDER.select { |path| ROOT.join(path).file? } | docs
end

def translation_of(source)
  source == 'README.md' ? 'README.ja.md' : source.sub(%r{\Adocs/}, 'docs/ja/')
end

def check_translations(english)
  translations = english.map { |source| translation_of(source) }
  missing = translations.reject { |path| ROOT.join(path).file? }
  orphaned = Dir.chdir(ROOT) { Dir['docs/ja/*.md'] } - translations
  abort "Missing Japanese translations: #{missing.join(', ')}" if missing.any?
  abort "Japanese pages without an English original: #{orphaned.join(', ')}" if orphaned.any?
  translations
end

def language_of(source)
  source == 'README.ja.md' || source.start_with?('docs/ja/') ? 'ja' : 'en'
end

def output_path(source)
  case source
  when 'README.md' then 'index.md'
  when 'README.ja.md' then 'ja/index.md'
  else source.sub(%r{\Adocs/ja/}, 'ja/docs/')
  end
end

def html_path(source)
  output_path(source).sub(/\.md\z/, '.html')
end

def site_url(source)
  "/#{html_path(source).delete_suffix('index.html')}"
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

def each_line_outside_fences(markdown)
  in_fence = false
  markdown.each_line.map do |line|
    in_fence = !in_fence if line.match?(/\A\s*(```|~~~)/)
    in_fence ? line : yield(line)
  end.join
end

# Mirrors the heading IDs GitHub generates so that anchors written for GitHub
# also work on the site. kramdown drops non-ASCII characters from its own IDs
# and rejects them in {#id}, so headings are written as HTML elements instead.
def github_slug(heading)
  text = heading.gsub(/\[([^\]]*)\]\([^)]*\)/, '\1').delete('`*')
  text.downcase.gsub(/[^\p{L}\p{M}\p{N}\p{Pc} -]/, '').tr(' ', '-')
end

def add_heading_ids(markdown)
  counts = Hash.new(0)
  slugs = []
  marked = each_line_outside_fences(markdown) do |line|
    level, heading = line.match(/\A(#+) (.+?)\s*\z/)&.captures
    next line unless heading

    base = github_slug(heading)
    slug = counts[base].positive? ? "#{base}-#{counts[base]}" : base
    counts[base] += 1
    slugs << slug
    %(<h#{level.size} id="#{slug}" markdown="span">#{heading}</h#{level.size}>\n)
  end
  [marked, slugs]
end

class Page
  attr_reader :source, :markdown, :slugs

  def initialize(source)
    @source = source
    @markdown, @slugs = add_heading_ids(ROOT.join(source).read)
  end

  def title = title_of(ROOT.join(source).read, source)
  def lang = language_of(source)
end

# GitHub resolves both raw and percent-encoded fragments, such as
# #%E8%A8%AD%E5%AE%9A for a heading named 設定.
def heading_id(anchor)
  URI.decode_uri_component(anchor)
rescue ArgumentError
  anchor
end

def rewrite_target(target, page, pages)
  return target if target.match?(%r{\A([a-z][a-z0-9+.-]*:|/)}i)

  path, anchor = target.split('#', 2)
  repo_path =
    if path.empty?
      page.source
    else
      resolved = ROOT.join(File.dirname(page.source), path).cleanpath
      relative = resolved.relative_path_from(ROOT).to_s
      abort "#{page.source}: broken link to #{target}" unless resolved.exist? && !relative.start_with?('..')
      relative
    end

  linked = pages[repo_path]
  if linked && anchor && !linked.slugs.include?(heading_id(anchor))
    abort "#{page.source}: link to #{target} names a missing heading"
  end
  return target if path.empty?

  rewritten =
    if linked
      Pathname.new(html_path(repo_path)).relative_path_from(Pathname.new(File.dirname(output_path(page.source)))).to_s
    else
      kind = ROOT.join(repo_path).directory? ? 'tree' : 'blob'
      "#{repository_url}/#{kind}/#{revision}/#{repo_path}"
    end
  anchor ? "#{rewritten}##{anchor}" : rewritten
end

def rewrite_links(page, pages)
  each_line_outside_fences(page.markdown) do |line|
    line.gsub(/\]\(([^)\s]+)\)/) { "](#{rewrite_target(Regexp.last_match(1), page, pages)})" }
  end
end

output = ARGV.fetch(0) { abort 'Usage: ruby pages/build.rb OUTPUT_DIR' }
FileUtils.rm_rf(output)
FileUtils.mkdir_p(output)
FileUtils.cp_r("#{SKELETON}/.", output)

english = english_pages
alternates = english.zip(check_translations(english)).flat_map { |pair| [pair, pair.reverse] }.to_h
pages = alternates.keys.to_h { |source| [source, Page.new(source)] }

navigation = Hash.new { |hash, lang| hash[lang] = [] }
pages.each_value do |page|
  destination = File.join(output, output_path(page.source))
  FileUtils.mkdir_p(File.dirname(destination))
  front_matter = {
    'title' => page.title,
    'lang' => page.lang,
    'source' => page.source,
    'alternate_url' => site_url(alternates.fetch(page.source))
  }
  # Guide examples contain GitHub Actions expressions such as ${{ github.sha }},
  # which Liquid would otherwise evaluate.
  File.write(destination, <<~PAGE)
    #{YAML.dump(front_matter)}---
    {% raw %}
    #{rewrite_links(page, pages)}
    {% endraw %}
  PAGE
  title = page.source.start_with?('README') ? OVERVIEW_TITLES.fetch(page.lang) : page.title
  navigation[page.lang] << { 'title' => title, 'url' => site_url(page.source) }
end

FileUtils.mkdir_p(File.join(output, '_data'))
File.write(File.join(output, '_data/navigation.yml'), YAML.dump(navigation.to_h))
File.write(File.join(output, '_data/repository.yml'),
           YAML.dump('url' => repository_url, 'revision' => revision))
