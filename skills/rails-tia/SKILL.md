---
name: rails-tia
description: Use rails_tia in a Rails application to select or run RSpec or Minitest tests affected by a change, set up dependency map collection in CI, or diagnose an unexpected test selection.
---

# Use rails_tia in a Rails application

Work from the application root. Check its test command, `.rails_tia.yml`, and existing CI jobs for the runner, map location, and full-run token. Find the installed gem directory with `bundle info rails_tia --path`. Its `docs/usage.md` contains runner commands and `docs/configuration.md` describes settings for that version.

## Select tests for a change

Run `bundle exec rails-tia select` with the input that matches the user's change.

- For a pull or merge request in configured CI, use the existing map fetch step before selection. The adapter supplies changed files and event metadata, including labels.
- For committed branch changes with the Git adapter, set `RAILS_TIA_DIFF_BASE` to the target ref (default `origin/master`). The comparison is `base...HEAD` and requires the merge base locally. Git reads a local map and cannot fetch one.
- For working-tree edits or a specified set of files, pass a newline-delimited list of project-relative paths to `bundle exec rails-tia select --changed-files-from FILE` (or `-` for stdin). For uncommitted work, include staged, unstaged, and relevant untracked files. Include deleted paths and both sides of renames. Explicit input bypasses the adapter, including label, title, and commit-message overrides.
- To reproduce a selection from the changes between a commit and the checkout, pass `--base REV`. It compares the two commits directly, fetches a full SHA missing from the clone, and bypasses the adapter like `--changed-files-from`.

Keep stdout separate from stderr. Check the exit status before interpreting stdout. If selection or a required fetch fails, surface the error and stop. On success, interpret stdout as follows.

| Stdout | When asked to run tests |
| --- | --- |
| Empty | Skip the runner and report that no tests were selected. |
| A single configured `full_run_token` | Run the application's full suite. The RSpec preset emits `spec` and the Minitest preset emits `test/`. For projects with `packs/*/spec`, the RSpec preset emits `__ALL_SPECS__`, so run `bundle exec rspec --pattern '**/*_spec.rb' spec packs`. |
| Test paths | Pass each line as one argument to the runner, preserving spaces. Use `bundle exec rspec` or `bundle exec ruby bin/rails test` with those arguments. |

When asked which tests are affected, report the selection and any full-run reason from stderr.

## Set up map collection

For initial setup, add `rails_tia` to the test bundle, run `bundle install`, and generate a config with `bundle exec rails-tia init --runner rspec` or `--runner minitest`. Adapt existing configurations in place.

Collect from a full suite on the target branch, starting with an empty fragment directory. Load the collector before Rails and Bootsnap.

- RSpec: `bundle exec ruby -rbundler/setup -rrails_tia/boot -S rspec --require rails_tia/formatter --format RailsTia::Formatter`. If the project uses SimpleCov, start it with ordinary line coverage before loading `rails_tia/boot`. With specs in packs, append `--pattern '**/*_spec.rb' spec packs`.
- Minitest: `bundle exec ruby -rbundler/setup -rrails_tia/minitest bin/rails test test/`. Use one worker for thread-parallel suites. Disable SimpleCov during Minitest collection.

After all workers succeed, gather the fragments from every node and process. Give each CI node a distinct `CI_NODE_INDEX`. CircleCI jobs with `parallelism` already have one in `CIRCLE_NODE_INDEX`. For parallel collection, pass the nodes to `map merge --expect-nodes` and the processes per node to `--expect-processes` so a missing or duplicate fragment fails the merge.

- **GitHub Actions.** Run `bundle exec rails-tia map merge` with the expected nodes and processes, and publish the merged map. Set `ci.adapter` to `github_actions` and `ci.github_actions.map_workflow` to the producing workflow's filename or ID. Set `map_event` and `map_artifact_name` under `ci.github_actions` when they differ from `push` and `rails-tia-map`. Upload the map only after the suite and the merge succeed, because PRs can use it before the workflow finishes. The PR fetch step needs `GITHUB_TOKEN` with `actions: read` and `contents: read`. Run the fetch and `select` once in the same checkout and pass the result to parallel jobs. Use checkout depth 2 for the PR merge commit or 0 for the PR head. The installed gem's `docs/github-actions.md` has a complete workflow.
- **GitLab.** In each map job, run `bundle exec rails-tia map merge --output tmp/rails_tia/node-map.json.gz` after the suite and publish that file. Set `ci.gitlab.map_artifact_path` to the same path so the MR fetch downloads only that file from each node, and configure the map ref, pipeline source (one or a list), and job name. In MR pipelines, fetching prefers a map of the MR's baseline commit and otherwise uses the one closest to it in time. The map jobs must all have succeeded, but the pipeline can have been canceled or failed later. GitLab Premium or Ultimate, version 18.3 or later, is required; on lower plans `map fetch` fails with an error that says so. The MR job authenticates with its own `CI_JOB_TOKEN`, needs no access token, and must have the repository checked out so changed files can come from Git. The installed gem's `docs/gitlab-ci.md` has the full setup.
- **CircleCI.** Set `ci.adapter` to `circleci`, `ci.circleci.base_branch` to the branch that pull requests target, and `map.path` to a file in a directory of its own, such as `tmp/rails_tia/cache/map.json.gz`. On the target branch, run `bundle exec rails-tia map merge` after the suite and save that directory with `save_cache` under a key that contains the commit. In pull requests, restore it with `restore_cache` before `select`, trying the merge base first and then the newest map. The adapter needs no API token and does not support `map fetch`. Specs are selected only on branches with a pull request, and labels and titles are not available. If pull requests also target other branches, pass the target in `RAILS_TIA_PULL_REQUEST_BASE` as the guide describes, because comparing them with `base_branch` can leave out specs. Projects connected to GitLab always run the full suite. The installed gem's `docs/circleci.md` has a complete workflow.
- **Local Git.** Merge the fragments and keep the map at `map.path`.

With the GitHub Actions or GitLab adapter, run `bundle exec rails-tia map fetch` before selection in the PR or MR job.

## Explain a selection

Use the selection summary on stderr and `bundle exec rails-tia doctor` to check discovery, configuration, map freshness, and the adapter. A missing, incomplete, or stale map requests a full run. A map is incomplete if its test run was interrupted, a hook outside the examples failed, or any Minitest test failed. Specs that failed during an RSpec map run are selected every time until a newer map replaces it. `RAILS_TIA_FORCE_FULL_RUN=1` also forces one. For a full run in a merge request with a fresh map, whether forced or triggered by a rule, the summary also shows the prediction the map would have used. `metrics.json` records the rule as `reason_code` and the map's commit, generation time, and CI run as `map_commit_sha`, `map_generated_at`, and `map_run_id`. On GitHub Actions, the `map fetch` output names the workflow run and commit of the map. On CircleCI, the `restore_cache` step names the cache, and `map_commit_sha` is the commit. On GitHub Actions, GitLab, and CircleCI, if the map's commit is not the PR or MR diff baseline, selection also covers the files that differ between the two, listed as `changed_files_since_map` in the selection report. A non-spec file that the baseline has and the map commit lacks causes a full run with `reason_code` `added_since_map`, unless it matches `unrelated_paths`. On GitLab, the `map fetch` output names the pipeline it used and why it skipped newer candidates. If it found no usable map, selection reports `missing_map`. For a surprising subset, check the recorded dependencies, matching `static_mapping` rules, and changed test files. Changed files for which the prediction found no test appear on stderr and as `unmatched_files` in the selection report. Files that need no tests can be listed in `unrelated_paths`. Test files that the map does not list are counted by `doctor`, recorded as `unmapped_spec_count` in `metrics.json`, and listed as `unmapped_specs` in the selection report. Selection includes them whatever changed, unless `select_unmapped_specs` is `false`, and `added_unmapped_spec_count` records how many it added for this reason alone. If the same files appear every time, check whether the map job runs them and whether `spec_glob` covers tests from another job. Use naming rules for new files with predictable tests and `full_run.paths` for changes with suite-wide effects.

To investigate missed failures, save the selection and compare it with JUnit XML from a **full suite on the same commit**. Run `bundle exec rails-tia audit --predicted specs.txt --junit DIR`. For a full run with a selection report from `RAILS_TIA_REPORT_DIR`, use `--selection-report PATH --against prediction` to check the map's prediction instead of the full selection. Gather XML from every shard, including failures, into a fresh directory. Use a repeated `--expect-junit FILE` for known shard outputs. A failing testcase needs a project-relative `file` attribute. An error outside the testcases, such as in an `after(:context)` hook, makes the audit invalid, because the XML does not name its file. Find it in the test output. If CI retries failures, write the retry's XML to a separate, empty directory and pass it with `--retry-junit DIR`, but not if a timeout or a crash stopped the retry. Misses that passed there are marked but still count as missed. `--fail-on unresolved` limits exit status 1 to the other misses and invalid input.

To audit a failed full run on the default branch, select with `--base` set to the previous full run's commit and audit with `--selection-report PATH --against prediction`. Add `--baseline-junit DIR` with the previous full run's XML to exclude failures it also had, and `--ignore FILE` for known flaky tests. Use a map from the base commit or earlier. The audit report lists excluded files apart from missed failures.

To review the run history over a period, download the report directories and run `bundle exec rails-tia stats --reports DIR --since DATE`. It counts each CI run once and reports the full-run rate by reason, the share of the suite that ran and that the map predicted in merge requests, missed failures from valid audits, the maps that selections used, and the slowest map worker per run.
