# Configuration reference

Run `bundle exec rails-tia init` from your application root to generate `.rails_tia.yml`. It chooses Minitest when `test/` exists and `spec/` does not, and RSpec otherwise. Use `--runner rspec` or `--runner minitest` to choose explicitly.

For a custom file, pass `--config PATH` to CLI commands and set `RAILS_TIA_CONFIG` to the same file during collection. Relative paths in the YAML resolve from the project root even when the configuration lives in a subdirectory. The project root defaults to the working directory. Use `--root PATH` to override it for CLI commands.

The defaults below apply when a key is omitted, including when there is no configuration file. The generated presets populate `full_run.paths` and `static_mapping`, and the Minitest preset also sets `spec_glob` and `full_run_token`. Both presets add the generated configuration file to the full-run paths when it is inside the project. See the [RSpec preset](../lib/rails_tia/templates/rspec.yml) and [Minitest preset](../lib/rails_tia/templates/minitest.yml) for the rules.

Dots in the tables indicate nested YAML keys. For example, configure `map.max_age_days` as follows.

```yaml
map:
  max_age_days: 7
```

## Test discovery and output

| Key | Default | Purpose |
| --- | --- | --- |
| `spec_glob` | `spec/**/*_spec.rb` | Project-relative glob for discovering test files and selecting changed tests directly. A leading `./` is ignored so paths match the coverage map and Git diff. The Minitest preset uses `test/**/*_test.rb`. |
| `full_run_token` | `spec` | Single line printed by `select` for a full run. Use a value your runner accepts as one argument, or handle it in your selection script. The Minitest preset uses `test/`. |
| `metrics_path` | `tmp/rails_tia/metrics.json` | Destination for JSON selection metrics. Override for one run with `select --metrics PATH`. |

## Dependency map

| Key | Default | Purpose |
| --- | --- | --- |
| `map.fragment_dir` | `tmp/rails_tia/fragments` | Directory where workers write fragments and `map merge` reads them. Start each collection with an empty directory. |
| `map.path` | `tmp/rails_tia/map.json.gz` | Merged map written by `map merge` or `map fetch` and read by `select`. |
| `map.max_age_days` | `3` | Maximum map age in days. A missing, empty, or stale map triggers a full run at selection. |

## Full-run rules

Any matching rule makes `select` print `full_run_token`.

| Key | Default | Trigger |
| --- | --- | --- |
| `full_run.paths` | `[]` | A changed path matches any listed glob and no `full_run.exclude_paths` glob. Use project-relative paths such as `Gemfile.lock` or `config/**/*` for files at any depth under `config/`. |
| `full_run.exclude_paths` | `[]` | None. A changed path matching any listed glob does not trigger `full_run.paths`, for example `config/locales/**/*` under `config/**/*`. Other rules still apply. |
| `full_run.max_changed_files` | `300` | The number of changed files exceeds this limit. Set to `null` to disable the limit. |
| `full_run.labels` | `[]` | Any listed string exactly matches a merge or pull request label. |
| `full_run.tokens` | `[]` | The merge or pull request title or the commit message contains any listed string, for example `'[run all tests]'`. The Git adapter has no title and checks only the commit message. The former name `commit_message_tokens` is rejected. |

Each list must contain only non-empty strings.

A token in the title applies to each new pipeline until the title changes, while a token in a commit message applies only to pipelines for that commit. Whether changing the labels or the title starts a new pipeline depends on the CI service. See the [GitLab CI](gitlab-ci.md#merge-request-job) and [GitHub Actions](github-actions.md#rspec-workflow) guides.

Excluding a path from `full_run.paths` makes selection depend on the map and static mappings for that path. Ruby coverage does not record files that are read as data, such as locale YAML files, so an excluded file of that kind selects no tests unless a static mapping covers it. The generated presets list `config/**/*` in `full_run.paths`. For example, to run the request specs instead of the full suite for a locale change in an RSpec application, add `config/locales/**/*` to `full_run.exclude_paths` and append this rule to the generated `static_mapping` list.

```yaml
- source: 'config/locales/.+'
  test_glob: 'spec/requests/**/*_spec.rb'
```

Set the environment variable `RAILS_TIA_FORCE_FULL_RUN` to `1` or `true` to force a full run without changing the configuration. `0`, `false`, and an empty value disable it, and other values make `select` fail.

`select` checks the conditions in this order and reports the first match as `reason_code`: `not_merge_request`, `missing_map`, `stale_map`, `label`, `title`, `commit_message`, `changed_file_limit`, `path`, and `forced`. A forced run therefore reports `forced` only when no rule applies. For a full run with any other reason, the selection report still records the map's prediction for auditing, as it does for a selection. The prediction is `null` for the first three reasons and when computing it fails.

## Static mappings

`static_mapping` is a list of rules (default `[]`) for dependencies that coverage can miss, including new files. Each rule needs a `source` and at least one of `test` and `test_glob`. All three keys accept a string or a list of strings.

| Rule key | Meaning |
| --- | --- |
| `source` | A regular expression matching the entire project-relative changed path. A list combines its patterns as alternatives in one expression. Capture groups are numbered across the whole list. |
| `test` | A project-relative test path template. Each `%s` uses the next capture group in order. Use separate rules when different source patterns each supply a value for the same placeholder. |
| `test_glob` | A fixed project-relative glob. Matches must resolve to files inside the project. Absolute paths and `..` components are invalid. |

For example, append these rules to the generated `static_mapping` list to cover policy classes and browser code. If `app/policies/order_policy.rb` changes, the first rule selects `spec/authorization/order_spec.rb` when it exists. The second selects all existing system specs for a change under `frontend/`.

```yaml
- source: 'app/policies/(.+)_policy\.rb'
  test: 'spec/authorization/%s_spec.rb'
- source: 'frontend/.+'
  test_glob: 'spec/system/**/*_spec.rb'
```

## Changed files without tests

When `select` computes a prediction, it lists the changed files for which the prediction found no test in the map, static mappings, or the file itself. Standard error names the first five, the metrics file records `unmatched_file_count`, and the [selection report](../README.md#run-history) lists them as `unmatched_files`. Changed test files and files matching `full_run.paths` are never listed. A deleted file is listed when none of its tests remain. For any other listed file, add a static mapping when tests exercise it, a full-run path when its change can affect the whole suite, or an `unrelated_paths` entry when it needs no tests.

| Key | Default | Purpose |
| --- | --- | --- |
| `unrelated_paths` | `[]` | Project-relative globs for changed files that need no tests, matched like `full_run.paths`. For example, `'**/*.md'` matches Markdown files at any depth and `'*.md'` only at the project root. Matching files are left out of the list. Each entry must be a non-empty string. |

`unrelated_paths` affects only this list. It does not change the selection, and matching files still count toward `full_run.max_changed_files` and can match other full-run rules.

## Dependency tracking

These settings apply during map collection.

| Key | Default | Purpose |
| --- | --- | --- |
| `rails.enabled` | `auto` | Enable Rails tracking when Rails is loaded. Set to `true` to enable available integrations explicitly or `false` to disable all Rails trackers. |
| `rails.active_record` | `true` | Track project model definitions identified by ActiveRecord query and instantiation events. |
| `rails.action_view` | `true` | Track project templates, partials, and layouts rendered through ActionView. |
| `rails.object_allocations` | `auto` | Track allocations on CRuby when Rails support is enabled. Set to `false` to disable the process-wide hook or `true` to require the native extension. |
| `rails.constant_reads` | `true` | Resolve constant reads such as `Config::LIMIT` to project assignments using the existing line coverage. Applies when Rails tracking is enabled. |
| `rails.app_dirs` | `[]` | Additional project-relative directories for allocation and constant tracking alongside `app/` and `lib/`, for example `[components, engines/billing]`. |
| `described_class.enabled` | `true` | Track the definition files of an RSpec example's named `described_class` and its ancestors. Works independently of Rails. |

Regenerate the map to record allocation dependencies. Creating an ordinary Ruby object or Struct links its test file to the definitions of its named class and ancestors under the configured directories. This includes named ancestors of anonymous subclasses. Other collectors keep their own path rules.

Construction counts even if the test never uses the object. Shared mixins can have many consumers, and suite-hook allocations apply to every test. Background-thread allocations belong to the test or hook active at the time, so join asynchronous work before the test finishes. Reusing an instance created during boot or allocating other storage types such as Hash subclasses can leave dependencies unrecorded. Use static mappings for known consumers.

If the extension fails to load in auto mode on CRuby, map generation warns and marks the map stale for a full run. The legacy `rails.form_allocations` key is accepted with a deprecation warning when `rails.object_allocations` is omitted.

Constant tracking indexes Ruby files in the application directories and runnable test files matching `spec_glob`, Ruby helpers under `spec/support/` and `test/support/`, and the standard `spec_helper.rb`, `rails_helper.rb`, and `test_helper.rb` entry points when map collection starts. Only assignments inside application directories supply definition paths. For example, constants in `config/initializers/` are covered by the generated full-run rule for `config/**/*`. Add custom application directories through `rails.app_dirs`. A change to an indexed constant assignment can select a test that executed the referencing method, even when Rails preloaded the definition. A read outside a method uses file-level coverage. Regenerate the map after enabling tracking or changing the directories.

Attribution requires a line counter to advance. Calling a preloaded single-line method (including an endless definition) can leave its line counters unchanged and the consumer unmapped. A method can also execute without reaching every read in it. Rubydex resolves names using the indexed namespaces and ancestors, including constants inherited from a parent class. Dynamic lookups such as `const_get`, constants replaced at runtime, ancestors outside the index, and values copied into another constant during boot can still need static mappings. Class and module declarations, files added after collection starts, and syntax the parser cannot index are outside this collector’s scope. If loading Rubydex or constructing the index raises an error, collection warns and marks the fragment stale for a full run. Map worker reports include successful index construction time in `timings_seconds.constant_index`.

## CI adapters

`ci.adapter` accepts `auto` (default), `gitlab`, `github_actions`, or `git`. Automatic selection uses GitLab in GitLab CI and falls back to Git in a Git checkout. Choose `github_actions` explicitly to fetch workflow artifacts. The Git adapter reads a locally generated or copied map.

### GitLab

`map fetch` checks the newest pipelines matching the configured ref and sources, whatever their status, and uses the newest one whose map jobs all succeeded and whose maps are valid. See the [GitLab CI guide](gitlab-ci.md) for the rules and for authentication with `CI_JOB_TOKEN`, which requires GitLab 18.3 or later.

| Key | Default | Purpose |
| --- | --- | --- |
| `ci.gitlab.map_ref` | `master` | Git ref that runs the map pipeline. Set to `main` for a pipeline on that branch. |
| `ci.gitlab.map_pipeline_source` | `schedule` | GitLab pipeline source used for map generation, for example `schedule` or `push`, or a non-empty list such as `[push, schedule]`. Each source is listed separately and the pipelines are merged newest first. |
| `ci.gitlab.map_pipeline_candidates` | `10` | Maximum number of the newest matching pipelines to check, from 1 to 100. Set to `1` to check only the newest pipeline of any status. If that pipeline's map jobs have not all succeeded, for example because it is still running, selection runs the full suite. |
| `ci.gitlab.map_job_name` | `null` | Job name required for fetching. For numeric parallel jobs such as `rspec-map 1/4`, use the base name `rspec-map`. |
| `ci.gitlab.map_artifact_path` | `tmp/rails_tia/fragments` | File, directory, or glob inside each job artifact used to locate `.json` or `.json.gz` fragments. A path without wildcards that ends in `.json` or `.json.gz` is downloaded on its own from each job. Any other value is a directory or glob, and the whole artifact archive is downloaded. The path must be relative and must not contain `.` or `..` segments. A leading `./` is ignored. Match the paths actually archived by the job. Omitting the key keeps the default artifact directory. Setting it to an empty value uses `map.fragment_dir`. The former name `map_artifact_glob` is rejected. |

### GitHub Actions

`map fetch` looks for a successful workflow run on the PR target branch at the diff's baseline commit. See the [GitHub Actions guide](github-actions.md) for workflow and artifact setup.

| Key | Default | Purpose |
| --- | --- | --- |
| `ci.github_actions.map_workflow` | `null` | Workflow filename (for example, `rspec.yml`) or numeric ID. Required for fetching. |
| `ci.github_actions.map_event` | `push` | Event that produces the map. Use `push` or `schedule`. |
| `ci.github_actions.map_artifact_name` | `rails-tia-map` | Exact name of the artifact containing the single merged `.json` or `.json.gz` map. |
