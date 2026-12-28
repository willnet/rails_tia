# GitHub Actions

Publish a dependency map on pushes to the target branch. Each pull request fetches the map for its diff baseline. Enable the adapter in the application's `.rails_tia.yml`.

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

Selection falls back to the full suite if no successful run matches the baseline or the map is missing, expired, or stale. Authentication errors, other API errors, and invalid maps fail the fetch step. For scheduled generation, set `map_event: schedule`. The exact-baseline requirement still applies.

If you supply a map of another commit without `map fetch`, `select` also covers the files that differ between that commit and the baseline. It fetches the map commit from `origin` if the clone lacks it, so a private repository needs Git credentials in that step. Such a map can still miss tests that depend on a file added between the two commits. See the [design notes](design.md#spec-selection-and-full-run-fallback).

For an application in a subdirectory of the repository, `select` uses paths relative to that directory. Changes outside it keep their paths from the top of the repository, so a full-run path such as `.github/workflows/**/*` matches the repository's workflows.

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
