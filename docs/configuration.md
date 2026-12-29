# Configuration reference

Generate `.rails_tia.yml` with `bundle exec rails-tia init` in the application root. The default preset is Minitest if `test/` exists and `spec/` does not, and RSpec otherwise. Override it with `--runner rspec` or `--runner minitest`.

For a custom configuration file, pass `--config PATH` to CLI commands and set `RAILS_TIA_CONFIG` to the same file during collection. Paths in the YAML are relative to the project root, even for a nested configuration file. The CLI uses the working directory as the root unless you pass `--root PATH`.

The tables give defaults for omitted keys, including when no file exists. Both generated presets supply `full_run.paths` and `static_mapping` rules and add the configuration file itself to the full-run paths if it is inside the project. The Minitest preset also sets `spec_glob` and `full_run_token`. See [Generated presets](#generated-presets) for the parts that depend on your project.

The tables use dots for nested keys. In YAML, write `map.max_age_days` like this.

```yaml
map:
  max_age_days: 7
```

## Generated presets

`init` starts from the [RSpec preset](../lib/rails_tia/templates/rspec.yml.erb) or [Minitest preset](../lib/rails_tia/templates/minitest.yml.erb) and adapts it to the project. It writes ordinary settings that you can edit, and it never changes an existing file.

- **Packs.** If any `packs/*/spec` directory exists, the RSpec preset sets `spec_glob` to `{spec,packs/*/spec}/**/*_spec.rb` and `rails.app_dirs` to `packs/*/app` and `packs/*/lib`. It repeats the full-run paths and naming rules for each pack. It also sets `full_run_token` to `__ALL_SPECS__`, which your selection script must [replace with the spec directories](usage.md#packs). `init` lists specs under `packs/` that `spec_glob` does not match. The Minitest preset has no pack settings.
- **Shakapacker.** Both presets map the `source_path` that `config/shakapacker.yml` sets for the `test` environment to the browser suites, unless it is inside `app/javascript/` or `app/assets/`. If `init` cannot read `source_path` from the YAML or the path is outside the project, it asks you to add the directory to `static_mapping` yourself.
- **dotenv.** Both presets run the full suite when `.env` or `.env.test` changes.

## Test discovery and output

| Key | Default | Purpose |
| --- | --- | --- |
| `spec_glob` | `spec/**/*_spec.rb` | Project-relative glob for discovering test files and selecting changed tests directly. A leading `./` is ignored so paths match the coverage map and Git diff. The Minitest preset uses `test/**/*_test.rb`, and the RSpec preset adds `packs/*/spec` when a project has it. |
| `full_run_token` | `spec` | Single line printed by `select` for a full run. Use a value your runner accepts as one argument, or handle it in your selection script. The Minitest preset uses `test/`, and the RSpec preset for packs uses `__ALL_SPECS__`. |
| `metrics_path` | `tmp/rails_tia/metrics.json` | Destination for JSON selection metrics. Override for one run with `select --metrics PATH`. |
| `select_unmapped_specs` | `true` | Select every test file that matches `spec_glob` but is missing from the map, whatever changed. Set to `false` to select such files only through static mappings or their own changes. See [test files missing from the map](usage.md#test-files-missing-from-the-map). |

## Dependency map

| Key | Default | Purpose |
| --- | --- | --- |
| `map.fragment_dir` | `tmp/rails_tia/fragments` | Directory where workers write fragments and `map merge` reads them. Start each collection with an empty directory. |
| `map.path` | `tmp/rails_tia/map.json.gz` | Merged map written by `map merge` or `map fetch` and read by `select`. |
| `map.max_age_days` | `3` | Maximum map age in days. A missing, empty, incomplete, or stale map triggers a full run at selection. |

## Full-run rules

Any matching rule makes `select` print `full_run_token`.

| Key | Default | Trigger |
| --- | --- | --- |
| `full_run.paths` | `[]` | A changed path matches any listed glob and no `full_run.exclude_paths` glob. Use project-relative paths such as `Gemfile.lock` or `config/**/*` for files at any depth under `config/`. |
| `full_run.exclude_paths` | `[]` | None. A changed path matching any listed glob does not trigger `full_run.paths`, for example `config/locales/**/*` under `config/**/*`. Other rules still apply. |
| `full_run.max_changed_files` | `300` | The number of changed files exceeds this limit. Set to `null` to disable the limit. |
| `full_run.labels` | `[]` | Any listed string exactly matches a merge or pull request label. The CircleCI adapter cannot read labels. |
| `full_run.tokens` | `[]` | The merge or pull request title or the commit message contains any listed string, for example `'[run all tests]'`. The Git and CircleCI adapters have no title and check only the commit message. The former name `commit_message_tokens` is rejected. |

Each list must contain only non-empty strings.

With the GitHub Actions, GitLab, and CircleCI adapters, `full_run.paths` and `full_run.max_changed_files` also cover files that differ between the map commit and the baseline of the pull or merge request. If the baseline has a file that the map commit lacks, the full suite runs unless the file matches `spec_glob` or [`unrelated_paths`](#changed-files-without-tests). See [Spec selection and full-run fallback](design.md#spec-selection-and-full-run-fallback) for the reason.

Title tokens apply until the title changes. Commit tokens apply only to pipelines for that commit. After a title or label change, CI may need a new pipeline to pick it up. See the [GitLab CI](gitlab-ci.md#merge-request-job), [GitHub Actions](github-actions.md#rspec-workflow), and [CircleCI](circleci.md#which-pipelines-select-specs) guides.

Excluding a file from `full_run.paths` leaves the map and static rules to select its tests. Ruby coverage cannot see locale YAML read as data. To run request specs when a locale changes, exclude `config/locales/**/*` from the preset's `config/**/*` rule using `full_run.exclude_paths`, then append this rule to `static_mapping`.

```yaml
- source: 'config/locales/.+'
  test_glob: 'spec/requests/**/*_spec.rb'
```

Set the environment variable `RAILS_TIA_FORCE_FULL_RUN` to `1` or `true` to force a full run without changing the configuration. `0`, `false`, and an empty value disable it, and other values make `select` fail.

`reason_code` reports the first matching condition in this order.

1. Pipeline and map availability — `not_merge_request`, `missing_map`, `incomplete_map`, `stale_map`.
2. Request metadata — `label`, `title`, `commit_message`.
3. Changed files — `changed_file_limit`, `path`, `added_since_map`.
4. Environment override — `forced`.

Pipeline and map availability failures leave the prediction null. For other full runs, the report records what the map would select, unless prediction fails.

## Static mappings

`static_mapping` is a list of rules (default `[]`) for dependencies that coverage can miss, including new files. Each rule needs a `source` and at least one of `test` and `test_glob`. All three keys accept a string or a list of strings.

| Rule key | Meaning |
| --- | --- |
| `source` | A regular expression matching the entire project-relative changed path. A list combines its patterns as alternatives in one expression. Capture groups are numbered across the whole list. |
| `test` | A project-relative test path template. Each `%s` uses the next capture group in order. Use separate rules when different source patterns each supply a value for the same placeholder. |
| `test_glob` | A fixed project-relative glob. Matches must resolve to files inside the project. Absolute paths and `..` components are invalid. |

Append these rules to `static_mapping` to select `spec/authorization/order_spec.rb` for a change to `app/policies/order_policy.rb`, or all system specs for a change under `frontend/`. Only existing tests are selected.

```yaml
- source: 'app/policies/(.+)_policy\.rb'
  test: 'spec/authorization/%s_spec.rb'
- source: 'frontend/.+'
  test_glob: 'spec/system/**/*_spec.rb'
```

## Changed files without tests

A changed file is unmatched when the prediction finds no existing test for it. Changed tests and effective full-run paths are exempt. A deleted source can be unmatched if none of its tests remain.

Standard error names the first five unmatched files. Metrics record `unmatched_file_count`, and the [selection report](reports.md#run-history) lists all `unmatched_files`. For a file with known consumers, add a static mapping. For suite-wide changes, use a full-run path. For files that need no tests, use `unrelated_paths`.

| Key | Default | Purpose |
| --- | --- | --- |
| `unrelated_paths` | `[]` | Project-relative globs for changed files that need no tests, matched like `full_run.paths`. For example, `'**/*.md'` matches Markdown files at any depth and `'*.md'` only at the project root. Matching files are left out of the list. Each entry must be a non-empty string. |

`unrelated_paths` affects this list and the full run for a [file added to the base branch after the map](#full-run-rules), which it prevents. It does not change which tests are selected, and matching files still count toward `full_run.max_changed_files` and can match other full-run rules.

## Dependency tracking

These settings apply during map collection.

| Key | Default | Purpose |
| --- | --- | --- |
| `rails.enabled` | `auto` | Enable Rails tracking when Rails is loaded. Set to `true` to enable available integrations explicitly or `false` to disable all Rails trackers. |
| `rails.active_record` | `true` | Track project model definitions identified by ActiveRecord query and instantiation events. |
| `rails.action_view` | `true` | Track project templates, partials, and layouts rendered through ActionView. |
| `rails.object_allocations` | `auto` | Track allocations on CRuby when Rails support is enabled. Set to `false` to disable the process-wide hook or `true` to require the native extension. |
| `rails.constant_reads` | `true` | Resolve constant reads such as `Config::LIMIT` to project assignments using the existing line coverage. Applies when Rails tracking is enabled. |
| `rails.app_dirs` | `[]` | Additional project-relative directories for allocation and constant tracking alongside `app/` and `lib/`, for example `[components, engines/billing]`. A glob such as `packs/*/app` expands to the matching directories when the configuration loads, so new packs need no edit. An entry that names an existing directory is used as is, even if it contains glob characters. A glob that matches nothing adds nothing, and a match that resolves outside the project is an error. |
| `described_class.enabled` | `true` | Track the definition files of an RSpec example's named `described_class` and its ancestors. Works independently of Rails. |

### Object allocations

Regenerate the map to record allocations. Creating an ordinary Ruby object or Struct links the active test to definitions of its named class and ancestors in the configured directories. Anonymous subclasses can contribute named ancestors. Other collectors use their own path rules.

Construction alone counts, so a shared mixin can gain many consumers. Suite-hook allocations apply to every test. Join background work before the test finishes because allocations belong to the active test or hook. For reused boot-time instances or other storage types, such as Hash subclasses, use static mappings for known consumers.

If the extension fails to load in auto mode on CRuby, map generation warns and marks the map incomplete for a full run. The legacy `rails.form_allocations` key is accepted with a deprecation warning when `rails.object_allocations` is omitted.

### Constant reads

At collection startup, Rubydex indexes Ruby files in application directories, tests matching `spec_glob`, helpers under `spec/support/` and `test/support/`, and the standard `spec_helper.rb`, `rails_helper.rb`, and `test_helper.rb` entry points. It also indexes the same helpers inside each `packs/*/` directory. Only assignments in application directories supply definition paths. Add directories with `rails.app_dirs` and regenerate the map after changing directories or enabling tracking. The preset covers `config/initializers/` with its `config/**/*` full-run rule.

A change to a constant can select tests that executed a method reading it, even if Rails preloaded the definition. Reads outside methods use file-level coverage.

Attribution requires a line count to advance. A preloaded single-line method (including an endless definition) can run without advancing its counters. Conversely, entering a method can record a dependency even if its constant read was skipped.

Rubydex resolves indexed namespaces and ancestors, including inherited constants. Dynamic lookups such as `const_get`, runtime replacements, unindexed ancestors, and values copied into constants during boot can need static rules. The collector skips class and module declarations, files added after startup, and syntax the parser cannot index. If Rubydex fails to load or build the index, collection warns and marks the fragment incomplete. Successful builds record `timings_seconds.constant_index` in worker reports.

## CI adapters

`ci.adapter` accepts `auto` (default), `gitlab`, `github_actions`, `circleci`, or `git`. Automatic selection uses GitLab in GitLab CI and falls back to Git in a Git checkout. Choose `github_actions` explicitly to fetch workflow artifacts, or `circleci` to use a map from the CircleCI cache. The Git adapter reads a locally generated or copied map.

### GitLab

Fetch requires GitLab Premium or Ultimate, version 18.3 or later, and uses `CI_JOB_TOKEN`. For candidate selection and required permissions, see the [GitLab CI guide](gitlab-ci.md).

| Key | Default | Purpose |
| --- | --- | --- |
| `ci.gitlab.map_ref` | `master` | Git ref that runs the map pipeline. Set to `main` for a pipeline on that branch. |
| `ci.gitlab.map_pipeline_source` | `schedule` | GitLab pipeline source used for map generation, for example `schedule` or `push`, or a non-empty list such as `[push, schedule]`. The latest 100 pipelines of each source are considered. |
| `ci.gitlab.map_pipeline_candidates` | `10` | Maximum number of matching pipelines to check, from 1 to 100. A merge request [starts with the pipelines nearest to its baseline](gitlab-ci.md#how-map-fetch-chooses-a-pipeline). Set to `1` to check only the first pipeline in that order, whatever its status. If that pipeline's map jobs have not all succeeded, for example because it is still running, selection runs the full suite. |
| `ci.gitlab.map_job_name` | `null` | Job name required for fetching. For numeric parallel jobs such as `rspec-map 1/4`, use the base name `rspec-map`. |
| `ci.gitlab.map_artifact_path` | `tmp/rails_tia/fragments` | Path inside each job's artifacts. A fixed `.json` or `.json.gz` path downloads just that file. A directory or glob downloads the archive and selects matching fragments. |

Use a relative artifact path. A leading `./` is ignored. Interior `.` or `..` segments are invalid. Omitting `map_artifact_path` uses the default above. Setting it to an empty value uses `map.fragment_dir`. The former key `map_artifact_glob` raises an error.

### GitHub Actions

`map fetch` looks through the workflow's runs on the PR target branch for a map of the diff's baseline commit or a nearby one. See the GitHub Actions guide for [workflow and artifact setup](github-actions.md) and [which map it uses](github-actions.md#which-map-a-pull-request-uses).

| Key | Default | Purpose |
| --- | --- | --- |
| `ci.github_actions.map_workflow` | `null` | Workflow filename (for example, `rspec.yml`) or numeric ID. Required for fetching. |
| `ci.github_actions.map_event` | `push` | Event that produces the map. Use `push` or `schedule`. |
| `ci.github_actions.map_artifact_name` | `rails-tia-map` | Exact name of the artifact containing the single merged `.json` or `.json.gz` map. |

### CircleCI

The workflow restores the map from the CircleCI cache, so there is no `map fetch`. See the [CircleCI guide](circleci.md) for the workflow and for [which pipelines select specs](circleci.md#which-pipelines-select-specs).

| Key | Default | Purpose |
| --- | --- | --- |
| `ci.circleci.base_branch` | `main` | Branch that pull requests target. The changed files start where the pull request branched from it, and its own pipelines run the full suite. See the guide if [pull requests also target other branches](circleci.md#pull-requests-into-other-branches). |
