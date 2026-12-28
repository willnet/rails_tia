# Set up and run rails_tia

## Installation

Use Ruby 3.3 or later with Minitest or `rspec-core` (`~> 3.9`). Add rails_tia to your application's Gemfile.

```ruby
gem 'rails_tia', group: :test
```

Constant tracking uses Rubydex. Bundler installs it even if tracking is disabled. Building Rubydex from source requires Rust on platforms without a precompiled gem. See the [Rubydex platform packages](https://rubygems.org/gems/rubydex/versions/0.4.4).

Installing the source gem requires make and, on CRuby, a C compiler. For a local path dependency, run `bundle install` and `bundle exec rake compile` in the gem checkout using the Ruby that generates the map.

Run these commands from the application root to install dependencies and generate `.rails_tia.yml`.

```bash
bundle install
bundle exec rails-tia init
```

`init` chooses Minitest when `test/` exists and `spec/` does not. Otherwise it chooses RSpec. Use `--runner minitest` or `--runner rspec` to choose explicitly.

## Configuration

Review the generated `.rails_tia.yml` for your application's layout. Use `full_run.paths` for changes that affect the whole suite and `static_mapping` for files you can match to tests by name. The [configuration reference](configuration.md) covers every setting, its default, and the rules generated for each runner.

If your tests live outside the default directory, set `spec_glob` relative to the project root. For example, `./checks/**/*_spec.rb` and `checks/**/*_spec.rb` select and report the same paths.

## Generate a map

Start with an empty fragment directory (default `tmp/rails_tia/fragments`) and run the full suite from the project root. Load the collector before Rails and `bootsnap/setup` to start coverage and disable Bootsnap's compile cache. If you call `Bootsnap.setup` directly, set `compile_cache_iseq: false` and `compile_cache_yaml: false` during collection. `-rbundler/setup` comes first so that Ruby can load rails_tia from your bundle. Without it, Ruby 4.1 cannot find the collector when the gem comes from a path or Git source, or may activate gem versions other than the locked ones.

### RSpec

```bash
bundle exec ruby -rbundler/setup -rrails_tia/boot -S rspec \
  --require rails_tia/formatter --format RailsTia::Formatter
```

To generate a SimpleCov report in the same run, put `require 'simplecov'` and `SimpleCov.start` in `spec/coverage_setup.rb` and pass `-r./spec/coverage_setup` between `-rbundler/setup` and `-rrails_tia/boot`. If `rails_helper.rb` starts SimpleCov, move that setup into the shared file and use `require_relative 'coverage_setup'` in the helper. Keep ordinary line coverage enabled, with optional branch coverage. One-shot line coverage is unsupported.

If your specs also live in packs, use the [collection command for packs](#packs).

### Minitest

With the Minitest preset, pass `test/` to include system tests.

```bash
bundle exec ruby -rbundler/setup -rrails_tia/minitest bin/rails test test/
```

Use serial execution or Rails process workers. For thread-parallel suites, set `PARALLEL_WORKERS=1`. Tests using `ActiveSupport::Testing::Isolation` cause collection to fail.

Disable SimpleCov during Minitest collection. The collector needs ordinary line counts before tests start and an uninterrupted coverage session until they finish. One-shot coverage, stopping coverage early, or restarting it invalidates collection.

### Merge the fragments

After the run, gather the fragments from every node and process in `map.fragment_dir` and merge them into `tmp/rails_tia/map.json.gz` (the default `map.path`).

```bash
bundle exec rails-tia map merge
```

Each fragment records the worker that wrote it: its node from `CI_NODE_INDEX` and its process from `TEST_ENV_NUMBER`. In a CircleCI job with `parallelism`, the node defaults to `CIRCLE_NODE_INDEX`. An empty `TEST_ENV_NUMBER`, which parallel_tests uses for its first process, and an unset one both count as process 1. Fragment names start with these values and end with a random part, such as `map-unit-0-2-1f0c9a7e3b5d2486.json.gz`, so fragments from different containers do not overwrite each other. To customize paths, set `RAILS_TIA_FRAGMENT_PATH` per worker or pass `--fragments DIR` and `--output PATH` to `map merge`. Fragments recorded at different commits fail the merge. See [failed and interrupted runs](#failed-and-interrupted-runs) for what the map records when tests fail.

For parallel collection, tell `map merge` which workers to expect. `--expect-nodes` takes a comma-separated list of nodes, and `--expect-processes N` expects processes 1 through N on each node. Without `--expect-nodes`, the fragments must come from processes without a node, and without `--expect-processes`, each node must run one process.

```bash
bundle exec rails-tia map merge --expect-nodes unit-0,unit-1,system-0 --expect-processes 2
```

The merge fails without writing a map if a fragment is missing, comes from an unexpected or repeated worker, records no worker, contains no test files, or comes from another commit or CI run. In GitHub Actions, GitLab CI, and CircleCI, which identify the commit and run in environment variables, every fragment must match the merging job's commit and run, so merge in the same CI run as the workers. Outside CI, the fragments only need to match each other. An incomplete fragment still counts as present and makes the merged map incomplete. In a GitLab map job, the [GitLab checks](gitlab-ci.md#map-job) also run and reject it.

After the first merge, run `bundle exec rails-tia doctor` to check your configuration, test discovery, map freshness, CI adapter, and static mappings. If a fresh map omits discovered test files, the map check still passes and reports the count and the first five paths. Selection includes these files [every time](#test-files-missing-from-the-map), so check that `spec_glob` matches the tests that the map job runs.

### Failed and interrupted runs

An RSpec map stays usable when examples fail. It lists the spec files that failed, and `select` includes them whatever changed, because a failing example records no dependencies beyond the failure. Standard error names up to five of them, and `added_failed_spec_count` records how many were selected for this reason alone. Rerunning the failed examples successfully does not remove a file from the list. The next map generated without the failure does. If you retry failures, leave the formatter out of the retry command.

The map is incomplete, and selection runs the full suite, in the following cases.

- RSpec stopped early, for example because of `--fail-fast` or a signal. Do not use `--fail-fast` when generating a map.
- A spec file failed to load.
- A `before/after(:context)` or `before/after(:suite)` hook failed.
- A Minitest test failed.
- Collection itself failed, for example because Rubydex could not build its index.

## Select and run tests

`select` prints one path per line or nothing when no tests match. A missing, incomplete, or stale map, or a matching full-run rule, produces a single `full_run_token` (`spec` for RSpec, `test/` for the Minitest preset, `__ALL_SPECS__` for the RSpec preset with [packs](#packs)). This Bash script preserves paths with spaces, skips an empty selection, and propagates errors.

```bash
#!/usr/bin/env bash
set -e
bundle exec rails-tia select > specs.txt
[ -s specs.txt ] || exit 0

specs=()
while IFS= read -r spec; do
  specs+=("$spec")
done < specs.txt
bundle exec rspec "${specs[@]}"
```

For Minitest, use `bundle exec ruby bin/rails test "${specs[@]}"` on the last line. If you customize `full_run_token`, use a value your runner accepts as one argument, or handle it in your script. Paths containing newlines are unsupported.

To run the full suite temporarily, set `RAILS_TIA_FORCE_FULL_RUN=1` or `true` in CI. Use `0`, `false`, or an empty value to resume selection. Other values raise an error.

`select` sends its summary to standard error and writes metrics to `tmp/rails_tia/metrics.json` by default. Use `--metrics PATH` to change the output file or `--junit-dir DIR` to estimate time savings from JUnit timings. See the [selection metrics](reports.md#selection-metrics) for field definitions.

### Packs

When `packs/*/spec` exists, the RSpec preset covers root and pack specs. A full run then needs both `spec` and `packs` as arguments, so the preset prints `__ALL_SPECS__` and your script replaces it.

```bash
#!/usr/bin/env bash
set -e
bundle exec rails-tia select > specs.txt
[ -s specs.txt ] || exit 0

specs=()
while IFS= read -r spec; do
  if [ "$spec" = '__ALL_SPECS__' ]; then
    specs+=(spec packs)
  else
    specs+=("$spec")
  fi
done < specs.txt
bundle exec rspec --pattern '**/*_spec.rb' "${specs[@]}"
```

Pass the same directories when you generate the map.

```bash
bundle exec ruby -rbundler/setup -rrails_tia/boot -S rspec \
  --require rails_tia/formatter --format RailsTia::Formatter \
  --pattern '**/*_spec.rb' spec packs
```

Keep `--pattern` if `spec_helper.rb` or `rails_helper.rb` sets `config.pattern`. When `.rspec` requires that helper, RSpec applies its pattern before it looks for files, so even a single path can run the whole suite. The command-line option takes precedence.

The preset covers packs directly under `packs/`. For deeper packs such as `packs/shop/cart`, `init` lists the specs that `spec_glob` does not match, and you need to extend the settings yourself. Widening `spec_glob` alone is not enough. Unless full runs and map collection also cover `packs`, they leave those specs out. This example adds packs one level deeper. Set the single values and append the list entries to the generated ones, and add the other generated conventions that those packs use.

```yaml
spec_glob: '{spec,packs/*/spec,packs/*/*/spec}/**/*_spec.rb'
full_run_token: '__ALL_SPECS__'

rails:
  app_dirs:
    - packs/{*,*/*}/app
    - packs/{*,*/*}/lib

full_run:
  paths:
    - packs/*/*/config/**/*
    - packs/*/*/spec/{support,factories,fixtures}/**/*

static_mapping:
  - source: 'packs/([^/]+/[^/]+)/app/(.+)\.rb'
    test: 'packs/%s/spec/%s_spec.rb'
  - source: 'packs/([^/]+/[^/]+)/lib/(.+)\.rb'
    test: 'packs/%s/spec/lib/%s_spec.rb'
```

Constant tracking does not index support files in deeper packs, so keep their `spec/support` in the full-run paths.

A project whose full suite runs with `rspec spec`, for example through the packs-rails RSpec integration, can set `full_run_token` back to `spec` and use the script above this section.

### Local Git and explicit changes

Outside GitLab, automatic adapter selection uses Git. The Git adapter cannot fetch maps, so generate one locally or copy a merged map to `map.path`. It compares `origin/master...HEAD` by default. Set `RAILS_TIA_DIFF_BASE` to use another base, such as `origin/main`. Fetch enough history to include the common ancestor.

To supply project-relative paths yourself, pass a newline-delimited file or use `-` for standard input.

```bash
bundle exec rails-tia select --changed-files-from changed-files.txt
```

Use `--base REV` to compare a commit directly with the checkout (`git diff REV HEAD`). Any local revision works, including a tag or `HEAD~3`. If a full SHA is missing, rails_tia fetches it from `origin`, preserving shallow clones. This comparison needs no common ancestor. Choose either `--base` or `--changed-files-from` per invocation.

For applications in a repository subdirectory, `--base` and the GitLab adapter restrict the diff to the project root (the working directory or `--root`) and return paths relative to it. The GitHub Actions and CircleCI adapters also return changes outside the project root, with paths from the top of the repository.

### Test files missing from the map

If the map does not list a test file that matches `spec_glob`, its dependencies are unknown. `select` therefore includes it whatever changed, names up to five such files on standard error, and records their number as `added_unmapped_spec_count`. A change that affects no other test, such as a README edit, then selects only these files.

A few files can be missing for a good reason, such as a test added after the map was generated. If the same files are selected every time, find out why the map job does not record them.

- If another job runs them, narrow `spec_glob` to the tests that this selection covers.
- If the map job leaves them out by accident, add them to its command.
- If tags or names filter out all of their examples, or the files contain none, running them costs little.

A map collected from part of the suite, for example on your machine, selects everything else. To select files missing from the map only through static mappings or their own changes, set `select_unmapped_specs: false`. Failures in the omitted files then appear only in full runs.

## CI integration

GitLab selects tests on `merge_request_event`, GitHub Actions on `pull_request`, and CircleCI on branches [with a pull request](circleci.md#which-pipelines-select-specs). Other events run the full suite. The Git adapter, `--changed-files-from`, and `--base` select tests regardless of event. For map publishing and retrieval, see the guide for your CI service.

- [GitLab CI](gitlab-ci.md)
- [GitHub Actions](github-actions.md)
- [CircleCI](circleci.md)

## Tracking and limitations

- **Ruby code.** Line coverage links tests to the code they execute. Constant tracking also links an executed reader, such as a method that reads `Config::LIMIT`, to the constant's definition. Reopened classes and unexecuted code can still need static rules.
- **Preloaded classes.** ActiveRecord events identify model definitions. On CRuby, allocating an object can also identify its class, such as a form with declarative validations. RSpec tracks each named `described_class` and its ancestors.
- **Views.** ActionView tracks rendered templates, partials, and layouts. Caches can hide nested renders. Disable caching during collection or cover those views with static mappings or full-run paths. New and unrendered templates also need rules.
- **Services and data files.** Add project files that affect external dependencies to `full_run.paths`.

Rails tracking starts automatically when Rails loads. See the [dependency tracking settings](configuration.md#dependency-tracking) for individual switches and collector limits.

## AI agent skill

The gem includes a [rails-tia skill](../skills/rails-tia/SKILL.md) for selecting tests, configuring map collection, and explaining selection results. Install it from your application root.

```bash
bundle exec rails-tia install-skill
```

The installer detects the agent from files at the project root. If both or neither match, pass `--agent`. To install for both agents, run both commands below.

| Agent | Project markers | Installation directory |
| --- | --- | --- |
| Codex | `AGENTS.md`, `.codex/`, or `.agents/` | `.agents/skills/rails-tia/` |
| Claude Code | `CLAUDE.md` or `.claude/` | `.claude/skills/rails-tia/` |

```bash
bundle exec rails-tia install-skill --agent codex
bundle exec rails-tia install-skill --agent claude-code
```

Rerun the installer after upgrading the gem. If `SKILL.md` differs, review local edits before using `--force` to replace it. Identical files need no update. The installer rejects symbolic links under the project root.

In Codex CLI, enter `$rails-tia Run the tests affected by my uncommitted changes`. In Claude Code, enter `/rails-tia Run the tests affected by my uncommitted changes`.
