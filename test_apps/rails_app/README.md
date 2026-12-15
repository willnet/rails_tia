# Rails mapping oracle

This Rails app checks which spec files use a source file and which specs a change should select.

The fixture uses the root bundle (Ruby 3.3+, Rails 7.2, RSpec 3.13, Minitest 5.27, and SQLite). Rack requests exercise routing, controllers, and ERB views without an HTTP server or `rspec-rails`. In-memory fragment and collection caches exercise warm renders. ActionView checks cover ERB on Rails 7.2.4.

From the repository root, install dependencies and run the integration specs or the full suite.

```sh
bundle install
bundle exec rspec spec/integration
bundle exec rspec
bundle exec rake spec
```

Default RSpec discovery covers only the repository's `spec/**/*_spec.rb`. The integration suite runs fixture tests in child processes. Its Minitest checks use `bin/rails test` in a temporary copy and cover serial execution, process workers, missing workers, and rejection of thread-parallel collection.

## Running the application specs directly

The following commands use a temporary copy, just like the integration runner.
Run them from the repository root in a POSIX shell:

```sh
repository="$PWD"
workdir="$(mktemp -d)"
cp -R test_apps/rails_app "$workdir/app"
(
  cd "$workdir/app" || exit 1
  unset RUBYOPT RSPEC_OPTS SPEC_OPTS RAILS_TIA_CONFIG RAILS_TIA_FRAGMENT_PATH RAILS_TIA_REPORT_DIR DATABASE_URL
  unset CI_NODE_INDEX CI_NODE_TOTAL TEST_ENV_NUMBER PARALLEL_TEST_GROUPS PARALLEL_PID_FILE
  export BUNDLE_GEMFILE="$repository/Gemfile"
  export RAILS_ENV=test FIXTURE_EAGER_LOAD=false
  bundle exec rspec --options .rspec --order defined
)
rm -rf "$workdir"
```

Set `FIXTURE_EAGER_LOAD=true` for eager loading. To collect a map, replace the
`bundle exec rspec` line with:

```sh
bundle exec ruby -I "$repository/lib" -rrails_tia/boot -S rspec \
  --options .rspec --order defined \
  --require rails_tia/formatter --format RailsTia::Formatter
```

The fixture preloads Account in every mode. Its validation declaration has no method body. Each process creates an in-memory schema, and each example starts with one named record. Raw SQL resets the data so setup alone creates no Account dependency.

## Cases and handwritten answers

Write expectations by hand using paths relative to the copied app. The checks compare sets, ignoring order and map timestamps.

| Cases | Dedicated source / behavior | Expected consumers |
| --- | --- | --- |
| M1 | `app/services/shared_value.rb` | `spec/services/first_spec.rb`, `second_spec.rb` |
| M2 | `app/services/unused_value.rb` | None, including after eager loading |
| M3/M4 | Preloaded `app/models/account.rb`; named SQL and instantiation | Both model specs with AR support; none without it |
| M5 | `context_before`, `context_after`, `nested_before`, `nested_after`, `all_before`, `all_after`, `second_group_value` services | Only `spec/hooks/context_spec.rb`; covers nested groups, aliases, and multiple top-level groups |
| M6 | `suite_before`, `suite_after` services | Every spec, discovered from files independently of the map |
| M7 | `shared_example_value` service | Both shared example consumers, never the support definition |
| M8 | Accounts template, shared navigation, cached collection item, application layout, partial layout | Accounts template/partial layout belong only to accounts; shared files belong to both request specs, including warm compiled/cache paths |
| M9 | Dedicated `tracking` partials rendered during boot, context/suite hooks, and shared examples | Boot has no consumers; context renders belong only to the hook spec; suite renders belong to all specs; shared examples belong to both runnable consumers |
| P1 | ERB template | Request spec via static mapping, even when runtime edges are removed |
| P2 | Added `future_value.rb`, absent from the baseline map | Existing `future_value_spec.rb` via naming convention |
| P3 | Changed spec | That spec itself |
| P4 | Changed `config/routes.rb` | Full run with the configured path reason |
| P5 | Shared partial or layout change | Both request specs through runtime edges, without a matching static rule |
| P6 | Newly added, unrendered accounts template | Existing request spec via the static view rule |
| V1 | Shared return value and model validation mutations | The specified assertion failures must be selected and fail again in a fresh selected run |
| V2 | Shared navigation mutation | Both request assertion failures must be selected without a matching static rule |

`expectations/mapping.yml` checks the exact consumers of each dedicated source. `predictions.yml` checks selection, including a template case with runtime edges removed to isolate its static rule.

The runner checks all applicable mapping cases in one process per combination of loading mode (normal or eager) and order (`defined`, `rand:12`, or `rand:97`). An extra eager run disables ActiveRecord and object allocation tracking for the model comparison.

The [ActionView integration spec](../../spec/integration/action_view_mapping_spec.rb) removes static rules to check normal Rails loading, independent ActiveRecord and ActionView switches, global Rails disablement, and prediction after saving, loading, and merging a map. Inline and external-file renders preserve coverage edges and exclude non-project files. Changing either an internal symlink or its target selects both request specs.

On a warm cache hit, the primary collection partial remains visible, but a nested partial can produce no notification. Disable rendering caches or use static mappings or full-run paths for those hidden dependencies.

## Mutations and adding cases

Each case in `expectations/mutations.yml` applies one unique replacement to a fresh copy of the passing baseline. The full and selected runs use separate processes and the pre-change map. Both RSpec JSON reports must identify the exact expected assertion failures. Boot, syntax, and hook errors, timeouts, and empty failure lists invalidate the check. The shared service mutation also checks that the unrelated service spec stays out of the selection.

To add a case:

1. Add a small source and runnable spec that make the dependency understandable.
   Keep the case reproducible without external services, fixed IDs, sleeps, or wall-clock assumptions.
   Assign dedicated sources to hook/shared-example cases to expose contamination.
2. Write an explanation and an `exact_specs` set in `mapping.yml`. Use `all` only
   for dependencies intended for every independently discovered spec. Add
   `exact_specs_without_ar` when the case needs the supplementation comparison.
3. For selection behavior, add changed files, expected `specs`, and optional
   `full_run` / `reason` to `predictions.yml`. `added_source` / `added_content`
   describe a file created only after collecting the baseline map. `static_only`
   checks selection with a fresh map containing specs but no runtime edges.
4. For a regression mutation, add its source, unique `before` / `after` literals,
   expected `failed_specs`, and optional `forbidden_specs` to `mutations.yml`.
5. Run `bundle exec rspec spec/integration` and the full repository suite.

The runner validates that referenced source/spec paths exist. Maps must contain
exactly the independently discovered fixture specs. Integration specs explicitly
require `spec/support/rails_app_runner.rb`; the parent helper does not autoload it.

## Artifacts and diagnostics

Integration runs use `Dir.mktmpdir` and remove the copies on exit. Each copy stores JSON reports and fragments under `tmp/run-N/`. SQLite stays in memory and Rails logs go to the null device. Direct collection uses `tmp/rails_tia/fragments/` in the copy.

The runner kills and reaps a child process group after 45 seconds. On failure it reports the mode, command, temporary root, output, and exit status when available. Mapping mismatches list missing and extra specs for the case, mode, and source. Invalid assertion failures include structured results. Clearing inherited runner, worker, and `RUBYOPT` settings isolates each run.

The cases above leave inheritance/STI, concerns, bodyless non-ActiveRecord classes, SQL-free model operations, and failed-hook map invalidation outside this fixture's scope. See the separate formatter hook and loading specs for related checks.

## Local ActionView comparison

On 2026-10-26, an eager-loaded run on macOS used Ruby 4.0.7 and Rails 7.2.4 (17 examples, 12 spec files, defined order). With static mappings removed, each configuration generated a fresh map before applying `V2_shared_partial`. The full run's verified assertion failures supplied the JUnit audit input.

| Measurement | Disabled | Enabled |
| --- | ---: | ---: |
| Total dependency edges | 63 | 102 |
| View dependency edges | 0 | 39 |
| Map-generation process wall time, including startup | 1.256 s | 1.299 s |
| Selected specs for the shared navigation change | 0 | 2 |
| Full-run failing specs | 2 | 2 |
| Audit missed failures | 2 | 0 |

Each column represents one local run. To measure the cost and coverage of ActionView tracking in your application, generate and audit its maps with tracking enabled and disabled.
