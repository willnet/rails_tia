# CircleCI

Save a dependency map in the CircleCI cache on pushes to the target branch. Each pull request restores the map of the commit it branched from or, if there is none, the newest map. No API token is needed. Enable the adapter in the application's `.rails_tia.yml`.

```yaml
map:
  path: tmp/rails_tia/cache/map.json.gz

ci:
  adapter: circleci
  circleci:
    base_branch: main
```

Set `base_branch` to the branch that your pull requests target. CircleCI caches directories, so `map.path` gives the map a directory of its own.

This guide is for projects connected to GitHub or Bitbucket Cloud. CircleCI does not tell jobs about merge requests in projects connected to GitLab, so `select` always runs the full suite there.

## RSpec workflow

Save this as `.circleci/config.yml`. Replace `main` with your target branch, also in the cache keys, and choose an image with your Ruby version. The example uses the RSpec preset. Include any database or service setup your suite requires.

```yaml
version: 2.1

executors:
  ruby:
    docker:
      - image: cimg/ruby:3.4

jobs:
  map:
    executor: ruby
    retention:
      caches: 3d
    steps:
      - checkout
      - run: bundle install
      - run:
          name: Generate and merge the map
          command: |
            bundle exec ruby -rbundler/setup -rrails_tia/boot -S rspec \
              --require rails_tia/formatter --format RailsTia::Formatter
            bundle exec rails-tia map merge
      - run:
          name: Write the commit for the cache key
          command: git rev-parse HEAD > rails-tia-commit
      - save_cache:
          key: rails-tia-map-v1-main-{{ checksum "rails-tia-commit" }}-{{ epoch }}
          paths:
            - tmp/rails_tia/cache

  selected:
    executor: ruby
    steps:
      - checkout
      - run: bundle install
      - run:
          name: Write the base commit for the cache key
          command: |
            if [ -n "$CIRCLE_PULL_REQUEST" ]; then
              git merge-base origin/main HEAD > rails-tia-commit
            else
              echo "no pull request" > rails-tia-commit
            fi
      - restore_cache:
          keys:
            - rails-tia-map-v1-main-{{ checksum "rails-tia-commit" }}-
            - rails-tia-map-v1-main-
      - run:
          name: Run selected specs
          command: |
            bundle exec rails-tia select > specs.txt
            mapfile -t specs < specs.txt
            if (( ${#specs[@]} )); then
              bundle exec rspec "${specs[@]}"
            fi

workflows:
  rspec:
    jobs:
      - map:
          filters:
            branches:
              only: main
      - selected:
          filters:
            branches:
              ignore: main
```

The cache replaces `map fetch`, which this adapter does not support.

`select` needs the history of the pull request and the target branch. The `checkout` step provides it by default. A shallow checkout, for example from an orb, makes the job fail if Git cannot find the commit where the pull request branched. A branch without a pull request does not need that commit, because it runs the full suite. It may not even share history with the target branch, as is common for `gh-pages`.

`retention` deletes maps once they are too old to use. Keep it in line with [`map.max_age_days`](configuration.md#dependency-map), which is 3 by default. It applies to every cache that the job saves, so save your gem cache in another job.

If your specs also live in packs, use the collection command and selection script from [Packs](usage.md#packs) in these steps.

For Minitest, replace the RSpec collection step with the [Minitest command](usage.md#minitest) and run selected paths with `bundle exec ruby bin/rails test "${specs[@]}"`.

## Which pipelines select specs

`select` picks specs when CircleCI sets `CIRCLE_PULL_REQUEST` and the pipeline's branch is not `base_branch`. Other pipelines run the full suite.

- A push before the pull request is opened has no pull request yet. To avoid full runs for such pushes, limit builds to branches with pull requests in the CircleCI project settings.
- A pull request from `base_branch` into another branch, such as a release branch, runs the full suite.
- A pull request into another branch is compared with `base_branch` unless you [pass its target](#pull-requests-into-other-branches).

CircleCI does not give jobs the labels or title of a pull request. `full_run.labels` has no effect, and `select` warns if you set it. `full_run.tokens` checks only the message of the head commit. To force a full run, put a token in that message or set `RAILS_TIA_FORCE_FULL_RUN=1`.

### Pull requests into other branches

If your pull requests target several branches, comparing them with `base_branch` can leave out specs. Suppose that `main` changed `pricing.rb` after the `release` branch was cut. A pull request that starts from `main`, changes `feature.rb`, and targets `release` brings both changes into `release`. The selection covers only `feature.rb`.

`select` runs the full suite for such a pull request if it knows the target. CircleCI provides the target only in pipelines that a GitHub pull request event started, not in pipelines for pushes. If your project uses pull request events, add this to the job that runs `select`.

```yaml
environment:
  RAILS_TIA_PULL_REQUEST_BASE: << pipeline.event.pull_request.base.ref >>
```

Without the target, `select` cannot detect the difference. [Force a full run](#which-pipelines-select-specs) for pull requests into other branches, or run the full suite on those branches after the merge.

## Which map a pull request uses

`restore_cache` tries its keys in order. The first one matches maps of the commit where the pull request branched. The second one matches the newest map from the target branch. Selection runs the full suite if neither key matches or the restored map is [incomplete](usage.md#failed-and-interrupted-runs) or stale.

If the map comes from another commit, `select` also covers the files that differ between that commit and the one where the pull request branched.

- [Full-run rules](configuration.md#full-run-rules) apply to those files too.
- If the target branch gained a file after the map, the full suite runs, because the map cannot tell which specs use that file. A renamed file counts as a new one, and files outside the project directory count too. Specs and files matching [`unrelated_paths`](configuration.md#changed-files-without-tests) are exempt.
- If the target branch edited a file that specs read as data, such as a YAML list of classes to load, selection can miss a spec that gained a dependency through it. Coverage does not record such reads. Cover the file with a [static mapping](configuration.md#static-mappings) or a full-run path.

Set up the cache with these points in mind.

- Save the map only after the suite and `map merge` succeed, as in the examples in this guide. If a test fails, the job stops before it saves the map, and pull requests use a map of another commit. Do not save maps from failed jobs, for example with `when: always`. Such a map can be incomplete, and `restore_cache` cannot skip it.
- Save caches under this key prefix only from the target branch. A map from a pull request would be the newest one for all others.
- Keep `{{ epoch }}` in the key. CircleCI never overwrites a cache, so a second run for the same commit could not replace the map without it.
- Change `v1` in all keys to stop using the maps saved so far.
- Take care with forks. CircleCI shares caches with forked pull requests if you let it pass environment variables to them. Such a pull request can change the configuration and save a map that other pull requests then use.

## Collect a map in parallel containers

Under `jobs`, replace `map` with the two jobs below. Each container runs one RSpec process on its share of the specs, and its fragments reach the merge job through a workspace.

```yaml
map-shard:
  executor: ruby
  parallelism: 2
  steps:
    - checkout
    - run: bundle install
    - run:
        name: Run this container's specs with coverage
        command: |
          circleci tests glob "spec/**/*_spec.rb" | circleci tests split > specs.txt
          mapfile -t specs < specs.txt
          (( ${#specs[@]} )) || { echo "No spec files for container $CIRCLE_NODE_INDEX" >&2; exit 1; }
          bundle exec ruby -rbundler/setup -rrails_tia/boot -S rspec \
            --require rails_tia/formatter --format RailsTia::Formatter "${specs[@]}"
    - persist_to_workspace:
        root: .
        paths:
          - tmp/rails_tia/fragments

map-merge:
  executor: ruby
  retention:
    caches: 3d
  steps:
    - checkout
    - run: bundle install
    - attach_workspace:
        at: .
    - run:
        name: Merge the fragments of both containers
        command: |
          bundle exec rails-tia map merge --expect-nodes 0,1
          git rev-parse HEAD > rails-tia-commit
    - save_cache:
        key: rails-tia-map-v1-main-{{ checksum "rails-tia-commit" }}-{{ epoch }}
        paths:
          - tmp/rails_tia/cache
```

In the workflow, run them in order on the target branch.

```yaml
- map-shard:
    filters:
      branches:
        only: main
- map-merge:
    requires:
      - map-shard
    filters:
      branches:
        only: main
```

rails_tia takes the node of each fragment from `CIRCLE_NODE_INDEX`, which counts from 0. `--expect-nodes` must list every container, so update it when you change `parallelism`. To run several processes per container, for example with parallel_tests, pass the process count to `--expect-processes`. If several parallel jobs contribute fragments, set `CI_NODE_INDEX` to a distinct value such as `unit-0` or `system-0` in each container. It takes precedence over `CIRCLE_NODE_INDEX`.

If the merge reports duplicate fragments after you rerun a workflow from its failed jobs, rerun the workflow from the start.

## Run the selected specs in parallel containers

Run `select` once and share its output through a workspace. If each container restored a map, a map saved in the meantime could give them different selections to split. Under `jobs`, replace `selected` with these two jobs, and make `selected` require `select` in the workflow.

```yaml
select:
  executor: ruby
  steps:
    - checkout
    - run: bundle install
    - run:
        name: Write the base commit for the cache key
        command: |
          if [ -n "$CIRCLE_PULL_REQUEST" ]; then
            git merge-base origin/main HEAD > rails-tia-commit
          else
            echo "no pull request" > rails-tia-commit
          fi
    - restore_cache:
        keys:
          - rails-tia-map-v1-main-{{ checksum "rails-tia-commit" }}-
          - rails-tia-map-v1-main-
    - run:
        name: Select specs
        command: |
          bundle exec rails-tia select > selected.txt
          if [ "$(cat selected.txt)" = spec ]; then
            circleci tests glob "spec/**/*_spec.rb" > selected.txt
          fi
    - persist_to_workspace:
        root: .
        paths:
          - selected.txt

selected:
  executor: ruby
  parallelism: 2
  steps:
    - checkout
    - run: bundle install
    - attach_workspace:
        at: .
    - run:
        name: Run this container's share of the selected specs
        command: |
          circleci tests split < selected.txt > specs.txt
          mapfile -t specs < specs.txt
          if (( ${#specs[@]} )); then
            bundle exec rspec "${specs[@]}"
          fi
```

For a full run, `select` prints only the [`full_run_token`](configuration.md#test-discovery-and-output), which is `spec` in the RSpec preset. The job replaces it with the list of all specs so that the containers can split them. A container without specs succeeds without running any.
