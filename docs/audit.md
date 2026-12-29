# Auditing test selection

Save the [selected test paths](usage.md#select-and-run-tests) in `specs.txt`, then run the full suite on the same commit. Compare its JUnit results with the saved prediction to find failures the selection missed.

```bash
bundle exec rails-tia audit --predicted specs.txt --junit tmp/junit
```

Collect XML from every shard, including failed jobs, in a fresh directory. Each failing testcase needs a project-relative `file` attribute. Pass `--expect-junit FILE` once per expected XML file, relative to that directory, to detect missing shards. Audit exits with status 1 for a missed failure or invalid input.

An error outside the testcases also invalidates the audit, for example in an `after(:context)` hook or while RSpec loads a test file. JUnit XML only counts such errors and does not name the test file, so the prediction may have missed it. Check the test output for the error. The audit still prints the missed failures it found in the other results.

Use only XML from test processes that finished. If a timeout or a crash stops RSpec, the formatter writes the test that was running as if it had passed, and `audit` cannot tell the difference.

A merge request that runs the full suite can also serve as an audit. With a usable map, rails_tia still predicts which tests it would select when a configured rule triggers a full run or `RAILS_TIA_FORCE_FULL_RUN=1` forces one. Set `RAILS_TIA_REPORT_DIR` before running `select` to save that prediction. Pass the [selection report](reports.md#run-history) to `audit` with `--against prediction` and the full run's JUnit results.

## Mark failures that passed on retry

If CI retries failed tests, write the retry's JUnit XML to a separate directory and pass that directory to `--retry-junit`.

```bash
bundle exec rspec --only-failures --format RspecJunitFormatter --out tmp/junit-retry/rspec.xml
bundle exec rails-tia audit --predicted specs.txt --junit tmp/junit --retry-junit tmp/junit-retry
```

`--only-failures` needs RSpec's `example_status_persistence_file_path` setting. Write to an empty directory, so that no XML of an earlier run remains. As with the full run, do not pass XML from a retry that a timeout or a crash stopped.

```text
[rails_tia] Prediction missed 2 failing specs, 1 of which passed on retry:
  - spec/models/order_spec.rb
  - spec/system/checkout_spec.rb (passed on retry)
```

A file that passed on retry still counts as missed, because the change itself can make a test unstable. The audit therefore exits with status 1. With `--fail-on unresolved`, it does so only for misses that did not pass on retry and for invalid input.

A test file is marked only if every testcase that failed in the full run passed on retry and no other testcase in the file failed there. Testcases are matched by `file`, `classname`, and `name`. These testcases do not count as passed:

- Testcases that the retry skipped or did not run.
- Testcases without a name, and those that share a name with another testcase of the file in either run. A testcase that appears in several retry attempts is one of these.
- One-liners such as `it { is_expected.to be_valid }` that failed before their last expectation, for example in the subject or a `before` hook, because RSpec gives them another name when they pass.

You can always pass `--retry-junit`, even if there was nothing to retry. Without XML files in the directory, or if any of them reports an error outside its testcases, no miss is marked, and the audit says so. An unreadable XML file, or one that `--junit` or `--baseline-junit` also includes, invalidates the audit.

## Audit a failed full run

To audit a default-branch failure, supply the previous full run's SHA and JUnit XML. Use a fresh report directory so the glob below matches one selection report. Compare failures with the prediction, since changes between runs may trigger a full-run rule.

```bash
export RAILS_TIA_REPORT_DIR=tmp/rails_tia/reports
bundle exec rails-tia select --base "$PREVIOUS_FULL_RUN_SHA" > /dev/null
bundle exec rails-tia audit --selection-report tmp/rails_tia/reports/select-*.json --against prediction \
  --junit tmp/junit --baseline-junit tmp/previous-junit --ignore .rails_tia_flaky
```

- `--baseline-junit DIR` excludes an unpredicted file only if every failing testcase also failed in the baseline, matched by `classname` and `name`. A new, renamed, or unnamed failure still counts as a miss. Both XML directories are searched recursively. Invalid baseline XML or a file shared by both inputs (including links) invalidates the audit. An error outside the baseline's testcases does not. `--expect-junit` applies only to the current run.
- `--ignore FILE` excludes known flaky tests. List one project-relative path or glob per line, using the same syntax as `full_run.paths`. Blank lines and lines starting with `#` are skipped. Repeat the option for additional files.

The summary counts the excluded test files, and the [audit report](reports.md#run-history) lists them apart from missed failures.

Choose an ancestor of `HEAD` as the base. A divergent base widens the diff and can hide a miss. Use a map from the base commit or earlier so it reflects dependencies known before the change. Check which pipeline supplied it on [GitLab CI](gitlab-ci.md#auditing-a-failed-full-run).

Map age is measured at audit time. If the map exceeds `map.max_age_days`, there is no prediction to audit. For an older base, pass a configuration with a longer limit to both `map fetch` and `select` using `--config`.
