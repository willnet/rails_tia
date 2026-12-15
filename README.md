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

The gem includes a [rails-tia skill](skills/rails-tia/SKILL.md) for selecting tests, configuring map collection, and explaining selection results. Install it from your application root.

```bash
bundle exec rails-tia install-skill
```

The command checks the project root for the markers below. If both agents match or neither matches, specify the target with `--agent`. To install for both, run each command once.

| Agent | Project markers | Installation directory |
| --- | --- | --- |
| Codex | `AGENTS.md`, `.codex/`, or `.agents/` | `.agents/skills/rails-tia/` |
| Claude Code | `CLAUDE.md` or `.claude/` | `.claude/skills/rails-tia/` |

```bash
bundle exec rails-tia install-skill --agent codex
bundle exec rails-tia install-skill --agent claude-code
```

After upgrading the gem, rerun the same command. It leaves an identical `SKILL.md` untouched. If the contents differ, review any local edits before adding `--force` to replace the file. The installer refuses to write through symbolic links under the project root.

In Codex, ask “Use rails-tia to run the tests affected by my uncommitted changes.” In Claude Code, enter `/rails-tia Run the tests affected by my uncommitted changes`.

## Configuration

Review the generated `.rails_tia.yml` for your application's layout. Use `full_run.paths` for changes that affect the whole suite and `static_mapping` for files you can match to tests by name. The [configuration reference](docs/configuration.md) covers every setting, its default, and the rules generated for each runner.

If your tests live outside the default directory, set `spec_glob` relative to the project root. For example, `./checks/**/*_spec.rb` and `checks/**/*_spec.rb` select and report the same paths.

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

Map collection supports serial execution and Rails process workers. For thread-parallel suites, set `PARALLEL_WORKERS=1` during collection. Disable SimpleCov and any other tool that stops coverage before Minitest finishes or starts it without line counts, such as one-shot line coverage. Missing line counts fail collection before tests run. Stopping or restarting coverage during collection also invalidates the map. Tests using `ActiveSupport::Testing::Isolation` cause collection to fail.

### Merge the fragments

After a successful run, gather the fragments from every node and process in `map.fragment_dir` and merge them into `tmp/rails_tia/map.json.gz` (the default `map.path`).

```bash
bundle exec rails-tia map merge
```

Fragment names use `CI_NODE_INDEX` and `TEST_ENV_NUMBER` when set. To customize paths, set `RAILS_TIA_FRAGMENT_PATH` per worker or pass `--fragments DIR` and `--output PATH` to `map merge`. Fragments recorded at different commits fail the merge. A failed test or hook marks the map stale and triggers a full run at selection.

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
| `reason_code` | `not_merge_request`, `missing_map`, `stale_map`, `label`, `title`, `commit_message`, `changed_file_limit`, `path`, or `forced` for a full run, otherwise `null`. |
| `changed_file_count` | Number of changed files used for selection. |
| `unmatched_file_count` | Number of changed files for which the prediction found no test, or `null` without a prediction. See [changed files without tests](docs/configuration.md#changed-files-without-tests). |
| `selected_spec_count` | Number of test files that run. A full run counts every discovered test file. |
| `total_spec_count` | Number of test files matching `spec_glob`. |
| `unmapped_spec_count` | Number of test files matching `spec_glob` that the map does not list, apart from changed test files, or `null` when the map is missing or empty. |
| `spec_ratio` | `selected_spec_count` divided by `total_spec_count`. |
| `map_id` | SHA-256 digest of the uncompressed JSON of the map at `map.path`, or `null` when no file exists there. The [run history](#run-history) archives merged maps under this ID. |
| `map_commit_sha` | The commit the map was generated for, or `null` when no file exists at `map.path` or the map was generated outside CI. |
| `map_generated_at` | When the map was generated, taking the oldest of its fragments, or `null` when no file exists at `map.path` or the map has no generation time. |
| `map_run_id` | The CI run that generated the map (`GITHUB_RUN_ID` or `CI_PIPELINE_ID`), or `null` when no file exists at `map.path`, the map was generated outside CI, or its fragments come from different runs. |
| `estimated_seconds`, `total_estimated_seconds`, `time_ratio` | JUnit-based durations of the tests that run and of all tests, and their ratio. Present only with `--junit-dir`. |

### Local Git and explicit changes

Outside GitLab, automatic adapter selection uses Git. The Git adapter cannot fetch maps, so generate one locally or copy a merged map to `map.path`. It compares `origin/master...HEAD` by default. Set `RAILS_TIA_DIFF_BASE` to use another base, such as `origin/main`. Fetch enough history to include the common ancestor.

To supply project-relative paths yourself, pass a newline-delimited file or use `-` for standard input.

```bash
bundle exec rails-tia select --changed-files-from changed-files.txt
```

To use the files changed between a commit and the checkout, pass `--base REV`, for example to reproduce a selection when [auditing a failed full run](#audit-a-failed-full-run). `select` compares the two commits directly (`git diff REV HEAD`), so it needs no common ancestor. For projects in a repository subdirectory, both `--base` and the GitLab adapter limit changes to the project root (the working directory or `--root`) and report paths relative to it. Any revision that resolves locally works, such as `HEAD~3` or a tag. A full commit SHA missing from the clone is fetched from `origin`, and a shallow clone stays shallow. `--base` cannot be combined with `--changed-files-from`.

## CI integration

When the GitLab or GitHub Actions adapter supplies the changed files, selection runs individual tests only for `merge_request_event` and `pull_request` events, respectively. Other events trigger a full run. `--changed-files-from`, `--base`, and the Git adapter select tests regardless of the event. Each guide covers publishing the map from a full-suite job and fetching it before selection.

- [GitLab CI](docs/gitlab-ci.md)
- [GitHub Actions](docs/github-actions.md)

## Audit and diagnostics

Periodically run the full suite on the same commit as a selection. Compare its JUnit results with the saved prediction to find failures the selection missed.

A full run is also an audit opportunity. When a merge request runs the full suite because of a full-run rule or `RAILS_TIA_FORCE_FULL_RUN`, and the map is present and fresh, the selection report still records the specs the map would have selected. Audit against them with `--against prediction` (see [Run history](#run-history)). Before enabling selection, you can force full runs in merge requests and audit each one this way.

```bash
bundle exec rails-tia audit --predicted specs.txt --junit tmp/junit
```

Collect XML from every shard, including failed jobs, in a fresh directory. Each failing testcase needs a project-relative `file` attribute. Pass `--expect-junit FILE` once per expected XML file, relative to that directory, to detect missing shards. Audit exits with status 1 for a missed failure or invalid input.

Run `bundle exec rails-tia doctor` to check configuration, test discovery, map freshness, the CI adapter, and static mappings. The coverage map line also counts discovered test files that the map does not list and names the first five, without failing the check.

### Audit a failed full run

When a full run on the default branch fails, check whether selection would have run the failing tests. Reproduce the selection from the changes since the previous full run, then audit the failed run against its prediction. Use a fresh report directory so the glob matches one selection report.

```bash
export RAILS_TIA_REPORT_DIR=tmp/rails_tia/reports
bundle exec rails-tia select --base "$PREVIOUS_FULL_RUN_SHA" > /dev/null
bundle exec rails-tia audit --selection-report tmp/rails_tia/reports/select-*.json --against prediction \
  --junit tmp/junit --baseline-junit tmp/previous-junit --ignore .rails_tia_flaky
```

The changes since the previous full run often trigger a full-run rule, so audit against the prediction rather than the selection. Provide the previous full run's commit and JUnit XML yourself. rails_tia does not look them up.

- `--baseline-junit DIR` reads JUnit XML from the previous full run. An unpredicted failing test file is not a missed failure when each of its failing testcases, identified by `classname` and `name`, also failed there. A new failure in a file that already failed is still missed, and so are a renamed example and a testcase without a name. Both directories are searched recursively. The audit is invalid if the baseline XML is invalid or if both inputs include the same XML file, even through a link. `--expect-junit` applies only to `--junit`.
- `--ignore FILE` excludes known flaky tests. Write one project-relative path or glob per line, matched like `full_run.paths`. Blank lines and lines starting with `#` are skipped. Repeat the option to read several files.

The summary counts the excluded test files, and the [audit report](#run-history) lists them apart from missed failures.

The base must be an ancestor of `HEAD`. Otherwise its own changes count as changed files and widen the prediction, which can hide a miss. Use a map from the base commit or earlier. A map from the failed commit or a later one already includes the dependencies the changes added. With GitLab, see [Auditing a failed full run](docs/gitlab-ci.md#auditing-a-failed-full-run) for which map `map fetch` chooses. Map age counts from the time of the audit, so a map older than `map.max_age_days` leaves no prediction, and the audit is invalid. To audit an old base, pass a configuration with a larger `map.max_age_days` through `--config` to `map fetch` and `select`.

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
| `forced` | Whether `RAILS_TIA_FORCE_FULL_RUN` forced a full run (`1` or `true`). `reason_code` reports another rule when one also applies. |
| `prediction` | The map's selection ignoring full-run rules: `specs`, `spec_count`, `spec_ratio`, and `time_ratio` with `--junit-dir`. It matches `selected_specs` for a selection and is `null` when the map is missing or stale, outside merge requests, or when computing it failed. |
| `prediction_error` | Why computing the prediction failed during a full run, otherwise `null`. The full run proceeds. |
| `matches` | Per changed file, how many of the prediction's specs came from the map, static mappings, or the file itself. Present when `prediction` is present. |
| `unmatched_files` | Changed files for which the prediction found no test, excluding test files, `full_run.paths`, and `unrelated_paths`. `null` without a prediction. |
| `unmapped_specs` | Test files matching `spec_glob` that the map does not list, apart from changed test files. The prediction selects them only through static mappings or their own changes. `null` when the map is missing or empty. |
| `changed_files_source` | `ci` when the CI adapter supplied the changed files, `file` for `--changed-files-from`, or `base` for `--base`. |
| `base_sha` | The full SHA that `--base` resolved to, otherwise `null`. |

`--against selection` (the default) compares failures with `selected_specs`, so a full run never misses a failure. `--against prediction` compares them with `prediction.specs`. A report without a prediction makes the audit invalid.

With the [exclusion options](#audit-a-failed-full-run), the audit report's `missed_specs` leaves out the excluded test files, and these fields list them.

| Field | Meaning |
| --- | --- |
| `baseline_excluded_specs` | Unpredicted failing test files whose failing testcases all failed in `--baseline-junit`. `null` without that option or when the audit is invalid. |
| `ignored_specs` | Unpredicted failing test files that match an `--ignore` pattern and are not in `baseline_excluded_specs`. `null` without that option or when the audit is invalid. |
| `ignore_patterns` | The patterns read from the `--ignore` files, or `null`. |
| `baseline_junit_file_count` | Number of XML files parsed from `--baseline-junit`, or `null`. |

### Summarize the run history

`stats` reads the reports in one or more directories, including their subdirectories, and summarizes a period.

```bash
bundle exec rails-tia stats --reports history --since 2026-12-05 --until 2026-12-12
```

`--since` includes reports recorded at that time and `--until` excludes them. Give a date, read as midnight UTC, or a time with an offset. A CI run belongs to the period of its latest report. The default text output uses only plain lines and `- ` lists, with a blank line between sections, so it can be pasted into chat or a Markdown comment. `--format json` prints the same summary with the maps and map generation runs listed one by one. Files that are not valid reports are skipped with a warning on standard error. Repeat `--reports` for each directory.

- Selections are grouped by `changed_files_source`. Selections of the same changes in one CI run count once, with the latest report, however many parallel nodes selected and however many times the job was retried. Reports without a run ID count once each. Runs outside merge requests are counted but left out of the rates. For merge requests, the summary shows the full-run rate by `reason_code`, forced runs, prediction errors, and two distributions of `spec_ratio` and `time_ratio`. The executed distribution covers every run and counts a full run as 100%. The predicted distribution covers the runs with a prediction. Percentiles use the nearest rank. The executed mean is the average share per run, which approximates the overall share of the suite that ran when the suite size stays about the same.
- Audits are grouped by `against`. Within a CI run, audits of different changes count separately and only the latest audit of the same changes counts. Include the selection reports so `stats` can recognize retries even when the selection ID changes. If a selection report is missing, `stats` distinguishes audits by `prediction_id`. Audits without an ID count once per commit and comparison target in the run. Misses come only from valid audits. A report marked valid must include a `missed_specs` array, even when empty.
- Maps are those used by the selections in the period, looked up by `map_id` in every merge report in the directories, whenever it was recorded. Per-node merges and `map fetch` also write merge reports, so the merge reports alone would mix partial maps and repeated copies of a map.
- Map generation takes the slowest worker of each CI run, after replacing retried workers. Workers are told apart by job, `CI_NODE_INDEX`, and `TEST_ENV_NUMBER`. GitHub Actions gives every matrix job the same job name, so set `CI_NODE_INDEX` per matrix entry as in the [GitHub Actions guide](docs/github-actions.md#collect-a-map-across-a-matrix).

Summarize each application separately. Two applications in one repository record the same CI run, so their selections of the same changes would count as one.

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
