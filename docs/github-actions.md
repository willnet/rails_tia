# GitHub Actions

Publish a dependency map on pushes to the target branch. Each pull request fetches a map of its diff baseline or, if there is none, of a nearby commit. Enable the adapter in the application's `.rails_tia.yml`.

```yaml
ci:
  adapter: github_actions
  github_actions:
    map_workflow: rspec.yml
    map_event: push
    map_artifact_name: rails-tia-map
```

## RSpec workflow

Save this as `.github/workflows/rspec.yml`. Replace `main` with your target branch. The example uses the application's `.ruby-version`, the default map paths, and the RSpec preset. Include any database or service setup your suite requires.

```yaml
name: RSpec

on:
  push:
    branches: [main]
  pull_request:
    types: [opened, synchronize, reopened, labeled, unlabeled]

permissions:
  contents: read

jobs:
  map:
    if: github.event_name == 'push'
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: ruby/setup-ruby@v1
        with:
          bundler-cache: true
      - name: Generate and merge the map
        run: |
          bundle exec ruby -rbundler/setup -rrails_tia/boot -S rspec \
            --require rails_tia/formatter --format RailsTia::Formatter
          bundle exec rails-tia map merge
      - uses: actions/upload-artifact@v4
        with:
          name: rails-tia-map
          path: tmp/rails_tia/map.json.gz
          if-no-files-found: error
          overwrite: true

  selected:
    if: github.event_name == 'pull_request'
    runs-on: ubuntu-latest
    permissions:
      contents: read
      actions: read
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 2
          persist-credentials: false
      - uses: ruby/setup-ruby@v1
        with:
          bundler-cache: true
      - name: Fetch the map
        env:
          GITHUB_TOKEN: ${{ github.token }}
        run: bundle exec rails-tia map fetch
      - name: Run selected specs
        shell: bash
        run: |
          bundle exec rails-tia select > specs.txt
          mapfile -t specs < specs.txt
          if (( ${#specs[@]} )); then
            bundle exec rspec "${specs[@]}"
          fi
```

The default PR checkout needs `fetch-depth: 2` for the merge commit's parents. If you check out the PR head directly, use `fetch-depth: 0` so Git can find the merge base.

The `labeled` and `unlabeled` events pick up full-run label changes. Add `edited` to rerun selection after a title token changes. Body and base branch edits also trigger that event.

If your specs also live in packs, use the collection command and selection script from [Packs](usage.md#packs) in these steps.

For Minitest, replace the RSpec collection step with the [Minitest command](usage.md#minitest) and run selected paths with `bundle exec ruby bin/rails test "${specs[@]}"`.

For scheduled map generation, set `map_event: schedule`.

For an application in a subdirectory of the repository, `select` uses paths relative to that directory. Changes outside it keep their paths from the top of the repository, so a full-run path such as `.github/workflows/**/*` matches the repository's workflows.

## Which map a pull request uses

`map fetch` looks at the latest 100 runs of `map_workflow` that `map_event` started on the target branch. It prefers a map of the baseline commit, then the map whose run started closest in time to that commit. The run does not have to finish or succeed, so pull requests can use a map as soon as its artifact is uploaded. Standard error names the run and the commit.

If the map comes from another commit, `select` also covers the files that differ between that commit and the baseline.

- [Full-run rules](configuration.md#full-run-rules) apply to those files too.
- If the base branch gained a file after the map, the full suite runs, because the map cannot tell which specs use that file. A renamed file counts as a new one, and files outside the project directory count too. Specs and files matching [`unrelated_paths`](configuration.md#changed-files-without-tests) are exempt, so list the parts of the repository that your tests never use, such as `docs/**/*` or another application.
- If the base branch edited a file that specs read as data, such as a YAML list of classes to load, selection can miss a spec that gained a dependency through it. Coverage does not record such reads. Cover the file with a [static mapping](configuration.md#static-mappings) or a full-run path, which a pull request that edits the file needs as well.
- `--changed-files-from` and `--base` skip this comparison.

Selection falls back to the full suite if every map is missing, expired, incomplete, or stale. Authentication errors, other API errors, and invalid maps fail the fetch step. See the [design notes](design.md#spec-selection-and-full-run-fallback) for the reasons.

Set up the workflow with these points in mind.

- Upload the map only after `map merge` succeeds. The examples in this guide also require the suite to pass. To use maps from runs with failing tests, see [below](#publish-a-map-when-tests-fail). Do not add `if: always()` to the upload step.
- Use the artifact name only for these maps. `map fetch` reads the latest 100 artifacts with that name in the repository, so artifacts from pull requests would crowd out the maps.
- Run `map fetch` and `select` in the same checkout. `map fetch` uses `GITHUB_TOKEN` to fetch the map commit with Git, which needs `contents: read` and Git 2.31 or later. In another checkout, `select` fetches the commit from `origin`, so a private repository needs Git credentials there.
- To split the selected specs across parallel jobs, run both commands in one job and pass its output to the others. If each job fetched a map, they could use maps of different commits and split different selections.

## Collect a map across a matrix

Under `jobs`, replace `map` with the two jobs below. Each worker runs one RSpec process on its share of `spec/**/*_spec.rb`. Adapt the splitter if your suite uses another pattern. For packs, add `packs/*/spec/**/*_spec.rb` to `files` and pass `--pattern '**/*_spec.rb'` to RSpec. Give every shard a distinct `CI_NODE_INDEX` and artifact name so the merge job receives every fragment and can check that none is missing. See the [artifact transfer example](https://github.com/actions/download-artifact/blob/v4/README.md#download-multiple-filtered-artifacts-to-the-same-directory).

```yaml
map-shard:
  if: github.event_name == 'push'
  runs-on: ubuntu-latest
  strategy:
    matrix:
      shard: [0, 1]
  steps:
    - uses: actions/checkout@v4
    - uses: ruby/setup-ruby@v1
      with:
        bundler-cache: true
    - name: Run this shard with coverage
      shell: bash
      env:
        CI_NODE_INDEX: ${{ matrix.shard }}
        SHARD_COUNT: ${{ strategy.job-total }}
      run: |
        shopt -s globstar nullglob
        files=(spec/**/*_spec.rb)
        specs=()
        for ((i = CI_NODE_INDEX; i < ${#files[@]}; i += SHARD_COUNT)); do
          specs+=("${files[i]}")
        done
        (( ${#specs[@]} )) || { echo "No spec files for shard $CI_NODE_INDEX" >&2; exit 1; }
        bundle exec ruby -rbundler/setup -rrails_tia/boot -S rspec \
          --require rails_tia/formatter --format RailsTia::Formatter "${specs[@]}"
    - uses: actions/upload-artifact@v4
      with:
        name: rails-tia-fragments-${{ matrix.shard }}
        path: tmp/rails_tia/fragments/map-*.json.gz
        if-no-files-found: error
        overwrite: true

map-merge:
  needs: map-shard
  runs-on: ubuntu-latest
  steps:
    - uses: actions/checkout@v4
    - uses: ruby/setup-ruby@v1
      with:
        bundler-cache: true
    - uses: actions/download-artifact@v4
      with:
        pattern: rails-tia-fragments-*
        path: tmp/rails_tia/fragments
        merge-multiple: true
    - name: Merge both shards
      run: bundle exec rails-tia map merge --expect-nodes 0,1
    - uses: actions/upload-artifact@v4
      with:
        name: rails-tia-map
        path: tmp/rails_tia/map.json.gz
        if-no-files-found: error
        overwrite: true
```

The merge job runs after every shard succeeds. `--expect-nodes` must list every `CI_NODE_INDEX` in the matrix, so update it when you change the shards. To run several processes per shard, for example with parallel_tests, give each process a distinct `TEST_ENV_NUMBER` and pass the process count to `--expect-processes`. Processes in different shards can share a `TEST_ENV_NUMBER`, because fragment names include a random part. If several matrices contribute fragments, give their nodes distinct values such as `unit-0` and `system-0`, and keep any numeric index your splitter needs in another variable. Only the final artifact uses the configured `map_artifact_name` and contains a single merged map.

## Publish a map when tests fail

A map stays usable when only some examples fail, because [every selection includes the spec files that failed](usage.md#failed-and-interrupted-runs). In the examples above, a failing test stops the job before the upload, and pull requests fall back to a map of a nearby commit. To publish the map anyway, replace the collection and upload steps of the `map` job. The job still fails.

```yaml
- name: Generate the map
  run: |
    bundle exec ruby -rbundler/setup -rrails_tia/boot -S rspec \
      --require rails_tia/formatter --format RailsTia::Formatter
- name: Merge the map
  id: merge
  if: ${{ !cancelled() }}
  run: bundle exec rails-tia map merge
- uses: actions/upload-artifact@v4
  if: ${{ !cancelled() && steps.merge.outcome == 'success' }}
  with:
    name: rails-tia-map
    path: tmp/rails_tia/map.json.gz
    if-no-files-found: error
    overwrite: true
```

With a matrix, make these changes instead.

- Set `strategy.fail-fast: false` in `map-shard`. By default, GitHub cancels the other shards when one fails, and their fragments would be missing.
- Add `if: ${{ !cancelled() }}` to the upload step of `map-shard`.
- Add `if: ${{ !cancelled() && github.event_name == 'push' }}` to the `map-merge` job.

`--expect-nodes` still fails the merge if a shard crashed before it wrote its fragment.
