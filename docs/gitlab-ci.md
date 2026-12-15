# GitLab CI

Run the full suite in a map pipeline on the target branch and publish its dependency map. Merge request jobs fetch the map from a recent map pipeline and use it to select tests. Enable the adapter in the application's `.rails_tia.yml`.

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

The adapter requires GitLab 18.3 or later. It authenticates with the job's `CI_JOB_TOKEN`, so no access token is needed. If the project restricts its job token with [fine-grained permissions](https://docs.gitlab.com/ci/jobs/fine_grained_permissions/), allow `READ_PIPELINES` and `READ_JOBS`. `RAILS_TIA_GITLAB_TOKEN` is no longer read.

Merge request pipelines that run in a fork are unsupported, because the fork's job token cannot read the parent project's map pipelines. Run them in the parent project instead.

## Map job

Run the full suite with coverage, merge the fragments of the job's processes into one file, and publish it at the path set in `map_artifact_path`. Use a single job or numeric parallel jobs such as `rspec-map 1/4`.

```yaml
rspec-map:
  parallel: 4
  script:
    # Run this node's share of the suite with your existing split.
    - bundle exec ruby -rrails_tia/boot -S rspec --require rails_tia/formatter --format RailsTia::Formatter ...
    - bundle exec rails-tia map merge --output tmp/rails_tia/node-map.json.gz
  artifacts:
    paths:
      - tmp/rails_tia/node-map.json.gz
      # Logs, coverage, and other reports can share the artifacts.
```

`map merge` validates every fragment before writing the node map. Each fragment must contain at least one test file, be no older than `map.max_age_days`, and match `CI_COMMIT_SHA`. An empty worker fragment fails the merge even if other workers recorded tests.

When `map_artifact_path` is a `.json` or `.json.gz` file without wildcards, `map fetch` downloads only that file from each node, not the rest of the artifacts. If it is a directory or glob, such as the default `tmp/rails_tia/fragments`, `map fetch` downloads each node's whole artifact archive and reads every matching fragment.

### Separate merge job

You can instead merge all nodes' fragments in a later job, as in the [GitHub Actions matrix example](github-actions.md#collect-a-map-across-a-matrix). Publish each node's fragment directory with distinct fragment names, run `bundle exec rails-tia map merge` in a job with `needs: [rspec-map]`, and publish `tmp/rails_tia/map.json.gz`. Set `map_job_name` to the merge job and `map_artifact_path` to `tmp/rails_tia/map.json.gz`.

rails_tia sees only the merge job, so it cannot check that every node's fragments reached it. Keep the merge job's default `when: on_success`. A merge job that runs after a failed node can publish an incomplete map that `map fetch` accepts.

## Merge request job

The adapter selects individual tests only in `merge_request_event` pipelines. Other pipelines run the full suite unless you pass `--changed-files-from` or `--base`. Run `bundle exec rails-tia map fetch` before `select`, and stop the job if it fails.

`select` reads full-run labels from `CI_MERGE_REQUEST_LABELS` and full-run tokens from `CI_MERGE_REQUEST_TITLE` and `CI_COMMIT_MESSAGE`. GitLab starts merge request pipelines when the merge request is created, when a commit is pushed to the source branch, and when you select **Run pipeline**. After changing the labels or the title, run a new pipeline from the merge request's **Pipelines** tab with **Run pipeline**, or push a commit.

The job token cannot read merge request diffs, so `select` gets changed files from Git. The job's image needs `git`, and the repository must be checked out, so do not use `GIT_STRATEGY: none` or `empty`. If the job runs as a user other than the checkout's owner, add the build directory to Git's `safe.directory`.

`select` compares `CI_COMMIT_SHA` with the first set value of `CI_MERGE_REQUEST_PIPELINE_BASE_SHA`, `CI_MERGE_REQUEST_TARGET_BRANCH_SHA`, and `CI_MERGE_REQUEST_DIFF_BASE_SHA`. In merged results pipelines, this excludes changes other merge requests merged into the target branch. If the base commit is missing, `select` fetches it from `origin`. A shallow clone (`GIT_DEPTH`) fetches that commit alone and stays shallow. Renames count as changes to both paths, and deleted paths are included.

## How `map fetch` chooses a pipeline

`map fetch` checks up to `map_pipeline_candidates` (default 10) of the newest pipelines for the configured ref and sources, whatever their status. It uses the newest one whose map jobs all succeeded and whose maps are valid. A pipeline canceled or failed after its map jobs finished still provides a map, which matters when new pushes often cancel running pipelines. `select` records the ID of the pipeline that generated the map as `map_run_id` in the [metrics file](../README.md#select-and-run-tests).

It skips a candidate, printing the reason on standard error, when:

- its map jobs are missing, incomplete, or not all successful,
- their artifacts have expired or lack the configured file,
- a job finished more than `map.max_age_days` ago, or
- a map is empty, corrupt, stale, or from another commit.

If no candidate is usable, `map fetch` removes the local map and succeeds, so selection runs the full suite with `reason_code` `missing_map`. Track that reason in the [run history](../README.md#run-history) to notice a map that is never usable, for example after a configuration mistake.

Authentication failures, errors listing pipelines or jobs, artifact download errors other than HTTP 404 and 410, and transport errors fail the fetch and keep the existing map. When GitLab rejects the job token, the message names the required GitLab version and permissions.

## Auditing a failed full run

To [audit a failed full run](../README.md#audit-a-failed-full-run) in the map pipeline itself, add a job that runs after the suite fails (`when: on_failure`) and runs `map fetch`, `select --base`, and `audit`. The job has to obtain the previous full run's commit SHA and JUnit XML itself.

`map fetch` uses the newest candidate pipeline whose map jobs all succeeded, with no upper bound on the commit. If the map jobs are the failed full-suite jobs, it skips the current pipeline. If the map jobs succeeded and another job failed, it uses the current commit's map. A later push's pipeline can also finish its map jobs first, for example when the audit job is retried. The `map fetch` output names the pipeline it used. If that pipeline is not the base commit's or an earlier one, run the audit with a map from the base commit or earlier instead.
