# rails_tia

rails_tia uses coverage from a full RSpec or Minitest run on your default branch to map Rails project files to tests. For each pull or merge request, it selects tests that match the map or a naming rule, plus any changed test files.

> rails_tia is under active development. Its command-line interface and configuration options may change between releases.

## Installation

Use Ruby 3.3 or later with Minitest or `rspec-core` (`~> 3.9`). Add rails_tia to your application's Gemfile.

```ruby
gem 'rails_tia', group: :test
```

Bundler installs Rubydex for constant tracking even when the collector is disabled. If a precompiled Rubydex gem is unavailable, its source build also requires a Rust toolchain. See the [Rubydex platform packages](https://rubygems.org/gems/rubydex/versions/0.4.4).

Installing the source gem requires make and, on CRuby, a C compiler. For a local path dependency, run `bundle install` and `bundle exec rake compile` in the gem checkout using the Ruby that generates the map.

Run these commands from the application root to install dependencies and generate `.rails_tia.yml`.

```bash
bundle install
bundle exec rails-tia init
```

`init` chooses Minitest when `test/` exists and `spec/` does not. Otherwise it chooses RSpec. Use `--runner minitest` or `--runner rspec` to choose explicitly.

### AI agent skill

The gem includes a [rails-tia skill](skills/rails-tia/SKILL.md) for selecting tests, configuring map collection, and explaining selection results. From the application root, copy the skill into the project directory for your agent. Repeat the copy after upgrading the gem to pick up skill updates.

**Codex**

```bash
mkdir -p .agents/skills
cp -R "$(bundle info rails_tia --path)/skills/rails-tia" .agents/skills/
```

For example, ask “Use rails-tia to run the tests affected by my uncommitted changes.”

**Claude Code**

```bash
mkdir -p .claude/skills
cp -R "$(bundle info rails_tia --path)/skills/rails-tia" .claude/skills/
```

In Claude Code, enter `/rails-tia Run the tests affected by my uncommitted changes` to invoke the skill directly.

## Configuration

Review the generated `.rails_tia.yml` for your application's layout. Use `full_run.paths` for changes that affect the whole suite and `static_mapping` for files you can match to tests by name. The [configuration reference](docs/configuration.md) covers every setting, its default, and the rules generated for each runner.

## Generate a map

From the project root, run the full suite with an empty fragment directory (`tmp/rails_tia/fragments` by default). Load the collector before Rails and `bootsnap/setup` so it can start coverage and disable Bootsnap's compile cache. If you call `Bootsnap.setup` directly, pass `compile_cache_iseq: false` and `compile_cache_yaml: false` during collection.

### RSpec

```bash
bundle exec ruby -rrails_tia/boot -S rspec \
  --require rails_tia/formatter --format RailsTia::Formatter
```

To generate a SimpleCov report in the same run, put `require 'simplecov'` and `SimpleCov.start` in `spec/coverage_setup.rb` and pass `-r./spec/coverage_setup` before `-rrails_tia/boot`. If `rails_helper.rb` starts SimpleCov, move that setup into the shared file and use `require_relative 'coverage_setup'` in the helper. Keep ordinary line coverage enabled, with optional branch coverage. One-shot line coverage is unsupported.

### Minitest

With the Minitest preset, pass `test/` to include system tests.

```bash
bundle exec ruby -rrails_tia/minitest bin/rails test test/
```

Map collection supports serial execution and Rails process workers. For thread-parallel suites, set `PARALLEL_WORKERS=1` during collection. Disable SimpleCov and any other tool that stops coverage before Minitest finishes. Tests using `ActiveSupport::Testing::Isolation` cause collection to fail.

### Merge the fragments

After a successful run, gather the fragments from every node and process in `map.fragment_dir` and merge them into `tmp/rails_tia/map.json.gz` (the default `map.path`).

```bash
bundle exec rails-tia map merge
```

Fragment names use `CI_NODE_INDEX` and `TEST_ENV_NUMBER` when set. To customize paths, set `RAILS_TIA_FRAGMENT_PATH` per worker or pass `--fragments DIR` and `--output PATH` to `map merge`. A failed test or hook marks the map stale and triggers a full run at selection.

## Select and run tests

`select` prints one path per line or nothing when no tests match. A missing or stale map, or a matching full-run rule, produces a single `full_run_token` (`spec` for RSpec, `test/` for the Minitest preset). This Bash script preserves paths with spaces, skips an empty selection, and propagates errors.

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

Set `RAILS_TIA_FORCE_FULL_RUN=1` (or `true`) to make `select` print `full_run_token` for every change, for example from a CI/CD variable to turn selection off without editing the pipeline. `0`, `false`, or an empty value leaves selection on. Any other value is an error.

`select` sends its summary to standard error and writes metrics to `tmp/rails_tia/metrics.json` by default. Use `--metrics PATH` to change the output file or `--junit-dir DIR` to estimate time savings from JUnit timings.

The metrics file contains these fields.

| Field | Meaning |
| --- | --- |
| `full_run` | Whether `select` printed `full_run_token`. |
| `reason` | Why the full suite runs, or `null` for a selection. |
| `changed_file_count` | Number of changed files used for selection. |
| `selected_spec_count` | Number of test files that run. A full run counts every discovered test file. |
| `total_spec_count` | Number of test files matching `spec_glob`. |
| `spec_ratio` | `selected_spec_count` divided by `total_spec_count`. |
| `estimated_seconds`, `total_estimated_seconds`, `time_ratio` | JUnit-based durations of the tests that run and of all tests, and their ratio. Present only with `--junit-dir`. |

### Local Git and explicit changes

Outside GitLab, automatic adapter selection uses Git. The Git adapter cannot fetch maps, so generate one locally or copy a merged map to `map.path`. It compares `origin/master...HEAD` by default. Set `RAILS_TIA_DIFF_BASE` to use another base, such as `origin/main`. Fetch enough history to include the common ancestor.

To supply project-relative paths yourself, pass a newline-delimited file or use `-` for standard input.

```bash
bundle exec rails-tia select --changed-files-from changed-files.txt
```

## CI integration

When using CI event data, the GitLab and GitHub Actions adapters select individual tests only for `merge_request_event` and `pull_request`, respectively. Other events trigger a full run.

### GitLab CI

The adapter targets GitLab 18.3 or later and needs no access token. It authenticates with the `CI_JOB_TOKEN` that GitLab gives every job, which can list the project's pipelines and jobs from GitLab 18.3 and download job artifacts. If the project limits its own job token with [fine-grained permissions](https://docs.gitlab.com/ci/jobs/fine_grained_permissions/), allow `READ_PIPELINES` and `READ_JOBS`. The `RAILS_TIA_GITLAB_TOKEN` variable is no longer read.

The job token cannot read merge request diffs, so `select` gets changed files from Git. It compares `CI_COMMIT_SHA` with the first of `CI_MERGE_REQUEST_PIPELINE_BASE_SHA`, `CI_MERGE_REQUEST_TARGET_BRANCH_SHA`, and `CI_MERGE_REQUEST_DIFF_BASE_SHA` that has a value. In merged results pipelines, this excludes changes that other merge requests merged into the target branch. If the base commit is missing from the clone, `select` fetches it from `origin`. In a shallow clone (`GIT_DEPTH`) it fetches that commit alone, and the clone stays shallow. Run `select` in a job whose image has `git` and whose repository is checked out, not with `GIT_STRATEGY: none` or `empty`. If the job runs as a user other than the checkout's owner, add the build directory to Git's `safe.directory`. A rename counts as a change to both its old and new paths, and deleted paths are included.

Merge request pipelines that run in a fork project are unsupported. rails_tia looks for map pipelines in the project that runs the pipeline, and the fork's job token cannot read the parent project. Run merge request pipelines from forks in the parent project instead.

Configure the map pipeline in `.rails_tia.yml`.

```yaml
ci:
  adapter: gitlab
  gitlab:
    map_ref: main  # Defaults to master.
    map_pipeline_source: [push, schedule]  # A source or a list of sources.
    map_job_name: rspec-map
    map_artifact_path: tmp/rails_tia/node-map.json.gz
```

In the map job, run the full suite with coverage, then merge the fragments of that job's processes into one file at a fixed path and publish it. Use a single job or GitLab's numeric parallel jobs (e.g. `rspec-map 1/4`).

```yaml
rspec-map:
  parallel: 4
  script:
    # Run this node's share of the suite with the rails_tia formatter, using your existing split.
    - bundle exec ruby -rrails_tia/boot -S rspec --require rails_tia/formatter --format RailsTia::Formatter ...
    - bundle exec rails-tia map merge --output tmp/rails_tia/node-map.json.gz
  artifacts:
    paths:
      - tmp/rails_tia/node-map.json.gz
      # Logs, coverage, and other reports can stay in the same artifacts.
```

When `map_artifact_path` names a `.json` or `.json.gz` file without wildcards, `map fetch` asks GitLab for that file alone from each node, so logs and coverage in the same artifacts are not downloaded. It still checks that every node succeeded and that each node's map is valid, fresh, and from the pipeline's commit.

`map_artifact_path` can instead name a directory or a glob, such as the default `tmp/rails_tia/fragments`. `map fetch` then downloads each node's whole artifact archive and reads every matching fragment, which can transfer far more than the maps when the artifacts also contain logs or coverage.

You can also add a job that runs after all nodes and only merges their fragments, as in the [GitHub Actions guide](docs/github-actions.md). Publish the fragment directory from each node with distinct fragment names, run `bundle exec rails-tia map merge` in a job with `needs: [rspec-map]`, publish `tmp/rails_tia/map.json.gz`, and set `map_job_name` to that job and `map_artifact_path` to `tmp/rails_tia/map.json.gz`. GitLab downloads the full artifacts of every needed job into the merge job, and rails_tia sees only the merge job, so it cannot check that every node's fragments reached the merge. Keep the merge job's default `when: on_success` so it runs only after every node succeeded. A merge job that also runs after a failed node can publish an incomplete map that `map fetch` accepts.

In GitLab CI, `map merge` checks every input before writing the node map. Each fragment must contain at least one test file, have a timestamp within `map.max_age_days`, and match `CI_COMMIT_SHA`. An empty worker fragment fails the merge even if another worker recorded tests. Outside GitLab CI, fragments with different recorded commits still fail the merge.

In merge request jobs, run `bundle exec rails-tia map fetch` before selection. It checks up to `map_pipeline_candidates` (default 10) of the newest pipelines for the configured ref and sources, whatever their status, and uses the newest one whose map jobs all succeeded and whose maps are valid. A pipeline that was canceled or failed after its map jobs finished therefore still provides a map, which matters when new pushes often cancel running pipelines.

`map fetch` skips a candidate and prints the reason on standard error when its map jobs are missing, incomplete, or not all successful, when their artifacts have expired or lack the configured file, when a job finished longer ago than `map.max_age_days`, or when a map is empty, corrupt, stale, or from another commit. If no candidate is usable, it removes the local map and succeeds, so selection runs the full suite with `reason_code` `missing_map`. Track that reason in the [run history](#run-history) to notice a map that is never usable, such as after a configuration mistake. Authentication failures, errors listing pipelines or jobs, HTTP errors other than 404 and 410 on artifact downloads, and transport errors fail the fetch and preserve the existing map. When GitLab rejects the job token, the message names the GitLab version and the permissions it needs. Stop the job if fetching fails.

### GitHub Actions

Set `ci.adapter` to `github_actions` so pull request jobs can fetch the map published by your full-suite workflow. The [GitHub Actions guide](docs/github-actions.md) includes a complete RSpec workflow and a matrix example for parallel collection.

## Audit and diagnostics

Periodically run the full suite on the same commit as a selection. Compare its JUnit results with the saved prediction to find failures the selection missed.

A full run is also an audit opportunity. When a merge request runs the full suite because of a full-run rule or `RAILS_TIA_FORCE_FULL_RUN`, and the map is present and fresh, the selection report still records the specs the map would have selected. Audit against them with `--against prediction` (see [Run history](#run-history)). Before enabling selection, you can force full runs in merge requests and audit each one this way.

```bash
bundle exec rails-tia audit --predicted specs.txt --junit tmp/junit
```

Collect XML from every shard, including failed jobs, in a fresh directory. Each failing testcase needs a project-relative `file` attribute. Pass `--expect-junit FILE` once per expected XML file, relative to that directory, to detect missing shards. Audit exits with status 1 for a missed failure or invalid input.

Run `bundle exec rails-tia doctor` to check configuration, test discovery, map freshness, the CI adapter, and static mappings.

### Run history

Set `RAILS_TIA_REPORT_DIR` (for example, `tmp/rails_tia/reports`) to record map generation timings, merge statistics, selection reasons, and audit results as JSON. Use a fresh directory per job outside `map.fragment_dir` and save it as a CI artifact or upload it to private storage, even when tests fail. The merge also saves the map under `maps/<map_id>.json.gz`.

To link an audit to its prediction, replace `--predicted specs.txt` with `--selection-report PATH`, using the `select-<report_id>.json` file from the commit under test.

```bash
bundle exec rails-tia audit --selection-report history/select-<report_id>.json --junit tmp/junit --against prediction
```

The selection report contains the metrics fields and these fields.

| Field | Meaning |
| --- | --- |
| `selected_specs` | Test files that run. A full run lists every discovered test file. |
| `reason_code` | `not_merge_request`, `missing_map`, `stale_map`, `label`, `commit_message`, `changed_file_limit`, `path`, or `forced` for a full run, otherwise `null`. |
| `forced` | Whether `RAILS_TIA_FORCE_FULL_RUN` forced a full run (`1` or `true`). `reason_code` reports another rule when one also applies. |
| `prediction` | The map's selection ignoring full-run rules: `specs`, `spec_count`, `spec_ratio`, and `time_ratio` with `--junit-dir`. It matches `selected_specs` for a selection and is `null` when the map is missing or stale, outside merge requests, or when computing it failed. |
| `prediction_error` | Why computing the prediction failed during a full run, otherwise `null`. The full run proceeds. |
| `matches` | Per changed file, how many of the prediction's specs came from the map, static mappings, or the file itself. Present when `prediction` is present. |

`--against selection` (the default) compares failures with `selected_specs`, so a full run never misses a failure. `--against prediction` compares them with `prediction.specs`. A report without a prediction makes the audit invalid.

## Tracking and limitations

- **Ruby and ActiveRecord.** Line coverage records code exercised by the suite. Rails tracking adds model definitions observed through ActiveRecord. On CRuby, creating an object of a preloaded application class can also link the test to its definition, for example when a request instantiates a form with declarative validations. See the [allocation tracking settings](docs/configuration.md#dependency-tracking). Reads such as `Config::LIMIT` can link a test that executes the referencing method to the file defining the constant. RSpec also tracks definition files for each named `described_class` and its ancestors, even when an example executes no lines in those files. Reopened classes and unexecuted code can still need static rules.
- **Views.** ActionView records rendered templates, partials, and layouts inside the project. Fragment and collection caching can hide nested renders. Disable caching during collection or cover those views with static mappings or full-run paths. New and unrendered templates also need rules.
- **External dependencies.** Coverage cannot see dependencies on services or data files. Add project files that affect them to `full_run.paths`.

Rails tracking starts automatically when Rails is loaded. Disable individual trackers with `rails.active_record: false`, `rails.action_view: false`, or `described_class.enabled: false`.

## Development

- [Design decisions and architecture](docs/design.md)
- [Rails test fixture](test_apps/rails_app/README.md)
- [Contributor guidelines](AGENTS.md)

## License

[MIT](LICENSE.txt)
