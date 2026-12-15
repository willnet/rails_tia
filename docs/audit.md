# Auditing test selection

Save the [selected test paths](usage.md#select-and-run-tests) in `specs.txt`, then run the full suite on the same commit. Compare its JUnit results with the saved prediction to find failures the selection missed.

```bash
bundle exec rails-tia audit --predicted specs.txt --junit tmp/junit
```

Collect XML from every shard, including failed jobs, in a fresh directory. Each failing testcase needs a project-relative `file` attribute. Pass `--expect-junit FILE` once per expected XML file, relative to that directory, to detect missing shards. Audit exits with status 1 for a missed failure or invalid input.

A merge request that runs the full suite can also serve as an audit. With a usable map, rails_tia still predicts which tests it would select when a configured rule triggers a full run or `RAILS_TIA_FORCE_FULL_RUN=1` forces one. Set `RAILS_TIA_REPORT_DIR` before running `select` to save that prediction. Pass the [selection report](reports.md#run-history) to `audit` with `--against prediction` and the full run's JUnit results.

## Audit a failed full run

To audit a default-branch failure, supply the previous full run's SHA and JUnit XML. Use a fresh report directory so the glob below matches one selection report. Compare failures with the prediction, since changes between runs may trigger a full-run rule.

```bash
export RAILS_TIA_REPORT_DIR=tmp/rails_tia/reports
bundle exec rails-tia select --base "$PREVIOUS_FULL_RUN_SHA" > /dev/null
bundle exec rails-tia audit --selection-report tmp/rails_tia/reports/select-*.json --against prediction \
  --junit tmp/junit --baseline-junit tmp/previous-junit --ignore .rails_tia_flaky
```

- `--baseline-junit DIR` excludes an unpredicted file only if every failing testcase also failed in the baseline, matched by `classname` and `name`. A new, renamed, or unnamed failure still counts as a miss. Both XML directories are searched recursively. Invalid baseline XML or a file shared by both inputs (including links) invalidates the audit. `--expect-junit` applies only to the current run.
- `--ignore FILE` excludes known flaky tests. List one project-relative path or glob per line, using the same syntax as `full_run.paths`. Blank lines and lines starting with `#` are skipped. Repeat the option for additional files.

The summary counts the excluded test files, and the [audit report](reports.md#run-history) lists them apart from missed failures.

Choose an ancestor of `HEAD` as the base. A divergent base widens the diff and can hide a miss. Use a map from the base commit or earlier so it reflects dependencies known before the change. Check which pipeline supplied it on [GitLab CI](gitlab-ci.md#auditing-a-failed-full-run).

Map age is measured at audit time. If the map exceeds `map.max_age_days`, there is no prediction to audit. For an older base, pass a configuration with a longer limit to both `map fetch` and `select` using `--config`.
