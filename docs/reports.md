# Metrics and run history

## Selection metrics

If no map exists at `map.path`, all four `map_*` fields are `null`.

| Field | Meaning |
| --- | --- |
| `full_run` | Whether `select` printed `full_run_token`. |
| `reason` | Why the full suite runs, or `null` for a selection. |
| `reason_code` | `not_merge_request`, `missing_map`, `incomplete_map`, `stale_map`, `label`, `title`, `commit_message`, `changed_file_limit`, `path`, `added_since_map`, or `forced` for a full run, otherwise `null`. |
| `own_reason_code` | The `reason_code` that the merge or pull request's own changes would give, ignoring `RAILS_TIA_FORCE_FULL_RUN`. `null` if no rule matches them on their own. If `reason_code` is `path` or `changed_file_limit` and this is `null`, the rule would not have matched without the changes between the map commit and the base commit. `added_since_map` depends only on those changes, so it never appears here. |
| `changed_file_count` | Number of changed files, without those in `changed_file_since_map_count`. |
| `changed_file_since_map_count` | Number of other files that differ between the map commit and the base commit. Selection and full-run rules cover them too. `null` when the commits were not compared. Only the GitHub Actions, GitLab, and CircleCI adapters compare them, and only for a usable map that records its commit. Also `null` if the comparison failed during a full run. |
| `unmatched_file_count` | Number of changed files for which the prediction found no test, or `null` without a prediction. See [changed files without tests](configuration.md#changed-files-without-tests). |
| `selected_spec_count` | Number of test files that run. A full run counts every discovered test file. |
| `total_spec_count` | Number of test files matching `spec_glob`. |
| `unmapped_spec_count` | Number of test files matching `spec_glob` that the map does not list, apart from changed test files, or `null` when the map is missing or empty. |
| `added_unmapped_spec_count` | Number of test files that the prediction includes only because the map does not list them, or `null` without a prediction. `0` when `select_unmapped_specs` is `false`. |
| `added_failed_spec_count` | Number of test files that the prediction includes only because they [failed when the map was generated](usage.md#failed-and-interrupted-runs), or `null` without a prediction. |
| `spec_ratio` | `selected_spec_count` divided by `total_spec_count`. |
| `map_id` | SHA-256 digest of the uncompressed map JSON. The [run history](#run-history) archives merged maps under this ID. |
| `map_commit_sha` | Commit used to generate the map, or `null` outside CI at generation time. |
| `map_generated_at` | Oldest fragment generation time, or `null` if unavailable. |
| `map_run_id` | Generating CI run (`GITHUB_RUN_ID`, `CI_PIPELINE_ID`, or `CIRCLE_PIPELINE_ID`), or `null` unless all fragments identify the same run. |
| `estimated_seconds`, `total_estimated_seconds`, `time_ratio` | JUnit-based durations of the tests that run and of all tests, and their ratio. Present only with `--junit-dir`. |

## Run history

Set `RAILS_TIA_REPORT_DIR` (for example, `tmp/rails_tia/reports`) to record map generation timings, merge statistics, selection reasons, and audit results as JSON. Use a fresh directory per job outside `map.fragment_dir` and save it as a CI artifact or upload it to private storage, even when tests fail. The merge also saves the map under `maps/<map_id>.json.gz`.

Pass the `select-<report_id>.json` file from the commit under test to `--selection-report`. This example assumes the job's report directory contains exactly one selection report.

```bash
bundle exec rails-tia audit --selection-report tmp/rails_tia/reports/select-*.json --junit tmp/junit --against prediction
```

Selection reports include the [selection metrics](#selection-metrics) and the following fields.

| Field | Meaning |
| --- | --- |
| `selected_specs` | Test files that run. A full run lists every discovered test file. |
| `changed_files` | The files counted by `changed_file_count`. |
| `changed_files_since_map` | The files counted by `changed_file_since_map_count`, or `null`. |
| `added_files_since_map` | Files in the base commit that the map commit lacks, including any in `changed_files`. `null` when `changed_files_since_map` is. |
| `forced` | Whether `RAILS_TIA_FORCE_FULL_RUN` forced a full run (`1` or `true`). `reason_code` reports another rule when one also applies. |
| `prediction` | The map's selection ignoring full-run rules: `specs`, `spec_count`, `spec_ratio`, and `time_ratio` with `--junit-dir`. It matches `selected_specs` for a selection and is `null` when the map is missing, incomplete, or stale, outside merge requests, or when computing it failed. |
| `prediction_error` | Why computing the prediction, or comparing the map commit with the base commit for it, failed during a full run, otherwise `null`. The full run proceeds. |
| `matches` | Per changed file, including `changed_files_since_map`, how many of the prediction's specs came from the map, static mappings, or the file itself. Present when `prediction` is present. |
| `unmatched_files` | Files in `changed_files` for which the prediction found no test, excluding test files, `full_run.paths`, and `unrelated_paths`. `null` without a prediction. |
| `unmapped_specs` | Test files matching `spec_glob` that the map does not list, apart from changed test files. The prediction includes all of them unless `select_unmapped_specs` is `false`. `null` when the map is missing or empty. |
| `added_failed_specs` | The test files counted by `added_failed_spec_count`, or `null`. |
| `changed_files_source` | `ci` when the CI adapter supplied the changed files, `file` for `--changed-files-from`, or `base` for `--base`. |
| `base_sha` | The commit that `changed_files` starts from: the full SHA that `--base` resolved to, or the pull or merge request's baseline with the GitHub Actions, GitLab, or CircleCI adapter. Otherwise `null`. |

The default, `--against selection`, checks failures against `selected_specs`, which includes every test file on a full run. Use `--against prediction` to audit `prediction.specs`. This comparison requires a recorded prediction.

The audit lists [excluded failures](audit.md#audit-a-failed-full-run) separately from `missed_specs`.

| Field | Meaning |
| --- | --- |
| `baseline_excluded_specs` | Unpredicted failing test files whose failing testcases all failed in `--baseline-junit`. `null` without that option or when the audit is invalid. |
| `ignored_specs` | Unpredicted failing test files that match an `--ignore` pattern and are not in `baseline_excluded_specs`. `null` without that option or when the audit is invalid. |
| `ignore_patterns` | The patterns read from the `--ignore` files, or `null`. |
| `baseline_junit_file_count` | Number of XML files parsed from `--baseline-junit`, or `null`. |
| `retry_passed_specs` | The files in `missed_specs` that [passed on retry](audit.md#mark-failures-that-passed-on-retry). `null` without `--retry-junit` or when the audit is invalid. |
| `retry_junit_file_count` | Number of XML files parsed from `--retry-junit`, or `null`. |
| `fail_on` | Which misses give exit status 1: `missed` for all of them, or `unresolved` for those not in `retry_passed_specs`. |

## Summarize the run history

Use `stats` to summarize reports for one application. Repeat `--reports` to include additional directories. Each is searched recursively.

```bash
bundle exec rails-tia stats --reports history --since 2026-12-05 --until 2026-12-12
```

The period includes `--since` and excludes `--until`, using each CI run's latest report time. Supply a date (midnight UTC) or a timestamp with an offset. Text output is ready to paste into Markdown. Use `--format json` for individual maps and generation runs. Invalid report files produce warnings on standard error.

| Summary | How to read it |
| --- | --- |
| Selections | Grouped by `changed_files_source`. Only the latest selection of the same changes in a CI run counts, including retries and parallel jobs. Each report without a run ID counts separately. Runs outside merge requests contribute to counts only. |
| Merge request rates | Full runs by `reason_code`, forced runs, and prediction errors. Executed `spec_ratio` and `time_ratio` count a full run as 100%. Predicted ratios cover runs with a prediction. Percentiles use nearest rank. The executed mean approximates the overall share run when suite size is stable. |
| Audits | Grouped by `against`. Each run counts the latest audit per change. Include selection reports to identify retries across selection IDs. Without them, `stats` uses `prediction_id`, or commit and comparison target if the ID is missing. Only valid audits with a `missed_specs` array contribute misses. For each missed file, the summary also shows in how many audits it passed on retry. |
| Maps | Selections in the period identify the maps used. `stats` looks up each `map_id` across all merge reports, including older ones, to avoid counting partial or repeated merges. |
| Generation time | The slowest worker per CI run after retries. Workers are identified by job, [node](usage.md#merge-the-fragments), and `TEST_ENV_NUMBER`. Set a distinct `CI_NODE_INDEX` for each [GitHub Actions matrix entry](github-actions.md#collect-a-map-across-a-matrix). |

Keep reports for applications sharing a repository in separate directories. Their selections can share both a CI run ID and a change set and would count as one.
