# GitLab CI

Publish a dependency map from a full-suite pipeline on the target branch. Merge request jobs fetch that map before selecting tests. Configure the map job in the application's `.rails_tia.yml`.

```yaml
ci:
  adapter: gitlab
  gitlab:
    map_ref: main  # Defaults to master.
    map_pipeline_source: [push, schedule]  # A source or a list of sources.
    map_job_name: rspec-map
    map_artifact_path: tmp/rails_tia/node-map.json.gz
```

## Requirements

The adapter requires GitLab Premium or Ultimate, version 18.3 or later. On lower plans, GitLab does not let jobs [download artifacts](https://docs.gitlab.com/api/job_artifacts/) with `CI_JOB_TOKEN`, so `map fetch` fails with an error that names the required plan.

No access token is needed, because the adapter authenticates with the job's `CI_JOB_TOKEN`. If the project restricts its job token with [fine-grained permissions](https://docs.gitlab.com/ci/jobs/fine_grained_permissions/), allow `READ_PIPELINES` and `READ_JOBS`. `RAILS_TIA_GITLAB_TOKEN` is no longer read.

Merge request pipelines that run in a fork are unsupported, because the fork's job token cannot read the parent project's map pipelines. Run them in the parent project instead.

## Map job

Run the full suite with coverage, merge the fragments of the job's processes into one file, and publish it at the path set in `map_artifact_path`. Use a single job or numeric parallel jobs such as `rspec-map 1/4`.

```yaml
rspec-map:
  parallel: 4
  script:
    # Run this node's share of the suite with your existing split.
    - bundle exec ruby -rbundler/setup -rrails_tia/boot -S rspec --require rails_tia/formatter --format RailsTia::Formatter ...
    - bundle exec rails-tia map merge --output tmp/rails_tia/node-map.json.gz
  artifacts:
    paths:
      - tmp/rails_tia/node-map.json.gz
      # Logs, coverage, and other reports can share the artifacts.
```

`map merge` validates every fragment before writing the node map. Each fragment must be complete, contain at least one test file, be no older than `map.max_age_days`, and match `CI_COMMIT_SHA`. An empty worker fragment fails the merge even if other workers recorded tests. If a node runs several processes, for example with parallel_tests, pass the process count to `--expect-processes` so a process that wrote no fragment also fails the merge. GitLab sets `CI_NODE_INDEX` in numeric parallel jobs, so also pass `--expect-nodes "$CI_NODE_INDEX"` there. See [merging the fragments](usage.md#merge-the-fragments) for the checks.

A fixed `.json` or `.json.gz` path lets GitLab serve a single file per node. With a directory or glob (including the default `tmp/rails_tia/fragments`), fetch downloads each node's archive and reads all matching fragments.

Keep the artifacts for at least `map.max_age_days`. If `expire_in` is shorter and a merge request has an old baseline, the artifacts of all pipelines that `map fetch` checks can have expired. The full suite then runs, even if a newer pipeline has a usable map.

### Separate merge job

To merge all fragments in one job, upload each node's fragments with distinct filenames. Give the merge job `needs: [rspec-map]`, run `bundle exec rails-tia map merge`, and publish `tmp/rails_tia/map.json.gz`. Set `map_job_name` to this job and `map_artifact_path` to its published file. See the [matrix example](github-actions.md#collect-a-map-across-a-matrix).

`map fetch` sees only the merge job, so it cannot check that every node's fragments reached it. List every node in `--expect-nodes`, such as `--expect-nodes 1,2,3,4` for `parallel: 4`, so the merge fails instead of publishing a map without a node's fragments. Keep the merge job's default `when: on_success` so it does not run after a failed node.

## Merge request job

The adapter selects individual tests only in `merge_request_event` pipelines. Other pipelines run the full suite unless you pass `--changed-files-from` or `--base`. Run `bundle exec rails-tia map fetch` before `select`, and stop the job if it fails.

`select` reads labels from `CI_MERGE_REQUEST_LABELS` and tokens from `CI_MERGE_REQUEST_TITLE` and `CI_COMMIT_MESSAGE`. GitLab starts a merge request pipeline when you open the request or push a commit. After editing labels or the title, select **Run pipeline** in the request's **Pipelines** tab or push a commit to apply the change.

The job token cannot read merge request diffs, so `select` gets changed files from Git. The job's image needs `git`, and the repository must be checked out, so do not use `GIT_STRATEGY: none` or `empty`. If the job runs as a user other than the checkout's owner, add the build directory to Git's `safe.directory`.

`select` compares `CI_COMMIT_SHA` with the first set value of `CI_MERGE_REQUEST_PIPELINE_BASE_SHA`, `CI_MERGE_REQUEST_TARGET_BRANCH_SHA`, and `CI_MERGE_REQUEST_DIFF_BASE_SHA`. In merged results pipelines, this excludes changes other merge requests merged into the target branch. If the base commit is missing, `select` fetches it from `origin`. A shallow clone (`GIT_DEPTH`) fetches that commit alone and stays shallow. Renames count as changes to both paths, and deleted paths are included.

For an application in a subdirectory of the repository, paths are relative to that directory. Changes outside it keep their paths from the top of the repository, so a full-run path such as `.gitlab-ci.yml` matches the repository's file.

### Changes since the map

If the map comes from another commit than the baseline, `select` also covers the files that differ between the two.

- [Full-run rules](configuration.md#full-run-rules) apply to those files too.
- If the baseline has a file that the map commit lacks, the full suite runs, because the map cannot tell which specs use that file. A renamed file counts as a new one, and files outside the project directory count too. Specs and files matching [`unrelated_paths`](configuration.md#changed-files-without-tests) are exempt, so list the parts of the repository that your tests never use, such as `docs/**/*` or another application.
- If the target branch edited a file that specs read as data, such as a YAML list of classes to load, selection can miss a spec that gained a dependency through it. Cover the file with a [static mapping](configuration.md#static-mappings) or a full-run path.
- `--changed-files-from` and `--base` skip this comparison.

The more commits separate the map from the baseline, the more often the full suite runs. Generate a map for every push to the target branch if you can, and not only on a schedule. The [selection metrics](reports.md#selection-metrics) show which runs these changes caused.

`select` fetches the map commit from `origin` if the clone lacks it. If it cannot, `select` fails unless another rule, such as a full-run label, already requires the full suite. In that case it requests the full run without a prediction and records the reason in [`prediction_error`](reports.md#run-history).

To split the selected specs across parallel jobs, run `map fetch` and `select` in one job and pass its output to the others. Otherwise the jobs could use different maps and split different selections.

## How `map fetch` chooses a pipeline

`map fetch` looks at the latest 100 pipelines of each configured source on `map_ref`, except those created more than `map.max_age_days` ago. In a merge request pipeline, it tries pipelines of the baseline commit first, then the others by how close in time to that commit they were created. In any other pipeline, it tries the newest first.

Fetch checks up to `map_pipeline_candidates` pipelines (default 10) in that order. It uses the first whose map jobs all succeeded and whose maps validate, even if the pipeline later failed or was canceled. Standard error names the pipeline and its commit. Selection records the source pipeline ID as `map_run_id` in the [selection metrics](reports.md#selection-metrics).

The time of the baseline comes from Git, which fetches the commit from `origin` if the clone lacks it. If that fails, for example in a job without a checkout, fetch prints a warning and tries the newest pipelines after those of the baseline. The map can then be farther from the baseline, which makes a full run more likely.

Fetch skips a candidate and prints the reason on standard error if any of the following apply.

- its map jobs are missing, incomplete, or not all successful,
- their artifacts have expired or lack the configured file, or
- a map is empty, corrupt, incomplete, stale, or from another commit.

If no candidate is usable, `map fetch` removes the local map and succeeds, so selection runs the full suite with `reason_code` `missing_map`. Track that reason in the [run history](reports.md#run-history) to notice a map that is never usable, for example after a configuration mistake.

Authentication failures, errors listing pipelines or jobs, artifact download errors other than HTTP 404 and 410, and transport errors fail the fetch and keep the existing map. When GitLab rejects the job token, the message names the required GitLab version and permissions. An HTTP 404 also fails the fetch if it means that the project's plan does not allow the download.

## Auditing a failed full run

To [audit a failed full run](audit.md#audit-a-failed-full-run) in its map pipeline, use an audit job with `when: on_failure`. Supply the previous full run's SHA and JUnit XML, then run `map fetch`, `select --base`, and `audit`.

Check the pipeline ID in the fetch output. Failed map jobs disqualify the current pipeline, but successful map jobs can supply the current commit's map even if another job failed. A newer pipeline can also qualify by the time the audit runs. Use a map from the base commit or earlier for the comparison.
