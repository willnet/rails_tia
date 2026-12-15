# Design decisions

These notes explain why rails_tia works the way it does and which behaviors future changes need to preserve. See the [README](../README.md) for usage and configuration and the [contributor guidelines](../AGENTS.md) for instructions on changing the repository.

## Purpose and components

Rails applications are the project's focus. The RSpec and Minitest entry points use the application's test runner. Keeping both runners out of the gem's runtime dependencies lets users install the CLI independently.

A full test run on the default branch builds a dependency map at test file granularity. Each change pipeline uses that map to select the spec files affected by its changed files.

- `boot.rb` starts coverage before the application loads. `formatter.rb` writes spec and hook dependencies to map fragments.
- `rails_support.rb` supplements coverage with dependencies observed through Rails and ActiveRecord.
- `action_view_support.rb` records template dependencies from ActionView rendering notifications.
- `described_class_support.rb` records the files that define an executed example's described class and its ancestors.
- `map.rb` saves, loads, and merges maps and checks their freshness.
- `predictor.rb`, `static_mapping.rb`, and `fallback.rb` handle reverse dependency lookup, static mappings, and full-run decisions.
- The adapters in `ci/` retrieve change information and map fragments. The CLI connects these operations and handles input and output.
- `audit.rb`, `junit_report.rb`, and `metrics.rb` validate predictions and measure how much test execution a selection can save.

## Agent skill installation

The CLI copies the skill from the installed gem so its instructions match the application's bundled version and the team can commit the file without machine-specific paths. A gem upgrade can change the skill, but the installer cannot distinguish an older copy from local edits. It therefore requires explicit consent to replace different contents and refuses symbolic links that could point back into an installed gem.

## Coverage collection and granularity

Start line coverage before loading the application. The boot entry point reuses an active coverage session or calls `Coverage.start(lines: true)`. This lets an RSpec project's SimpleCov setup choose the measurement modes when loaded first, without adding a runtime dependency on SimpleCov.

The RSpec formatter reads `Coverage.peek_result` at suite start and at the existing spec and hook boundaries. It retains the previous line counts for project files. A changed array of cumulative counts means the file was executed in that interval, even if the same line ran in an earlier spec. For a newly observed file, at least one line must have a positive count. Branch counters can contribute to a SimpleCov report but do not enter the dependency map. This trades memory for the previous project line counts for the ability to collect a map without consuming another reporter's data.

Ruby builds each snapshot for all instrumented files, including gems. When branch coverage is enabled, the snapshot also contains branch data. Filtering project paths reduces the formatter's comparison work, but Ruby still pays the cost of collecting the full snapshot.

With `oneshot_lines`, Ruby records only the first hit on a line. Later specs that execute it would lose the dependency. RSpec collection requires ordinary line counts. SimpleCov 1.0 and later enable this mode through the `:oneshot_line` criterion or `coverage :line, oneshot: true`, so the formatter's error names those settings when it finds `oneshot_lines` counters.

On Ruby 3.4.12 with Bootsnap 1.21.1, loading `bootsnap/setup` after starting coverage causes initialization of the instruction sequence compile cache to fail. In Savanna's model, request, and system specs, disabling only the compile cache produced the same map as disabling Bootsnap entirely. The coverage entry point, `rails_tia/boot`, sets `DISABLE_BOOTSNAP_COMPILE_CACHE` so the load path cache remains available.

Reading coverage for every example would substantially increase the number of reads. An earlier README recorded a Rails run with 1,966 spec files. Collecting coverage per spec file took 25–31 ms per read and about 53 seconds in total. Those timings describe that particular environment.

## Hook attribution and startup dependencies

Group start and finish notifications let the formatter attribute `before/after(:context)` hooks, including their `:all` aliases, to the spec that runs the group. Dependencies from `before/after(:suite)` apply to every spec. If a test or hook fails, the formatter saves the map with a stale timestamp so prediction falls back to a full run.

The RSpec formatter takes its first snapshot after spec loading as a baseline. Hits from Rails eager loading still appear in the cumulative coverage report and do not become dependencies of the first spec.

## Minitest attribution and Rails process workers

The Minitest adapter switches files before each test method, so setup, teardown, ActiveRecord queries and rendered templates belong to the runnable test. During test loading a class trace records the test files that open each runnable class. A shared test can be included by any of those files. The collector attributes dependencies to all of them and links the files to each other so a selective run loads the same class. For generated classes it can also resolve the method or constant definition. The collector clears coverage at file or suite boundaries. Clearing does not re-arm one-shot line coverage, which records each line once per process, and the collector reads only line counts. Skipping files without line counts would save a fresh map that lacks their dependencies, so the adapter checks for line counts before running tests and fails without them. Clearing counters preserves file entries, so the adapter checks that a path from the initial snapshot remains present at each boundary. A restart can otherwise leave an empty snapshot or only library files and silently lose dependencies for already loaded code. The adapter loads before the application and registers an early `after_run` hook so later application hooks finish before the fragment is published.

Rails runs tests in forked workers but sends reporter notifications to the parent. Each worker collects locally and writes its map to a directory unique to that run after worker cleanup. The parent checks the actual pool size, including idle workers, before combining the worker maps into one CI fragment. A worker that encounters a collection error continues draining the Rails queue and returns from cleanup so Rails can deregister it. Its missing or invalid map fails collection in the parent. A stale placeholder protects against interrupted runs and coverage stopped by another tool before the final flush. Rails isolation forks again inside a test, beyond the worker collector, so an isolated test invalidates collection. Thread-parallel tests cannot be separated by clearing process-wide counters.

## ActiveRecord dependencies

A model can be used after loading without executing another line of its definition. Coverage alone can miss uses of a model such as this one:

```ruby
class Account < ApplicationRecord
  belongs_to :user
end
```

The collector subscribes to `sql.active_record` and `instantiation.active_record`. It resolves each model name to its definition file with `Module.const_source_location` and adds that dependency. In one Rails application measured in an earlier README, this increased the edge count from 402 to 594, about 48%. Rails tracking is enabled by default so an omitted setting does not silently drop model dependencies.

## ActionView dependencies

Issue #27 describes shared partials and layouts whose consumers are difficult to infer from filenames. The collector takes the `identifier` from an ActionView rendering notification and adds the template to the existing map for each spec that renders it. This uses the existing map format, predictor, and coverage granularity. The `rails.action_view` setting defaults to enabled and can be disabled independently of ActiveRecord tracking. Disabling Rails support turns off both subscriptions.

Rendering tests on Rails 7.2.4 confirmed the `render_template.action_view`, `render_partial.action_view`, `render_collection.action_view`, and `render_layout.action_view` notifications. Layouts specific to partials do not emit `render_layout`, so the collector also subscribes to `!render_template.action_view`, which fires when each template renders. Observing rendering lets later specs acquire dependencies even after compilation. The `layout` payload is a virtual name. The collector uses the absolute `identifier` to find the file, verifies that the file exists and resolves inside the project, and stores a root-relative path in a set. HAML and other Rails versions remain unverified.

When a template is rendered through an in-project symlink, the collector records both the identifier relative to the project root and the resolved target relative to the real root. A change to either the link or the target can affect its consumers. The set deduplicates the paths when they coincide. A symlink that points outside the project contributes neither path.

The formatter subscribes in `start`, after spec loading, discards dependencies accumulated during boot, and flushes notifications at the same boundaries as coverage. Context hooks and shared examples contribute to the consuming spec. Suite hooks contribute to every spec. The formatter retains the ActiveRecord and ActionView subscription tokens to prevent duplicate subscriptions. An `ensure` in `stop` unsubscribes even when saving the map fails.

On Rails 7.2.4, a collection cache hit still reports its primary partial's identifier. A fragment or collection cache hit can skip rendering a nested partial or its layout, so no rendering notification identifies those files. The rendering tests cover this limit. The collector does not copy dependencies from another spec that populated the cache. Applications that rely on nested dependencies can disable rendering caches during map generation, add static rules, or configure full-run paths. Static mappings still cover new or unrendered templates. Continue auditing selection against full-suite runs.

## Allocations of preloaded classes

A request can instantiate a preloaded form and use its declarative validations
without executing a line in the form definition. With `rails.object_allocations`
enabled, a CRuby extension subscribes to `RUBY_INTERNAL_EVENT_NEWOBJ` during
map generation. The callback records class identities for ordinary objects and
Structs in a native set. It avoids Ruby method calls while an object is being
allocated. The set pins its class keys during GC and compaction.

Recording each allocated class once per collection interval and deferring
definition file lookup until the interval ends follows the approach used by
[Datadog's allocation tracker in datadog-ci 1.44.1](https://github.com/DataDog/datadog-ci-rb/blob/d26370ed2de1077d0f558386aa6739cf5f38b864/ext/datadog_ci_native/datadog_cov.c#L254-L363).

Both runners drain the set at their existing spec and hook boundaries. The
definition resolver used for described classes identifies each named class and
its ancestors. For allocations, it checks each definition against `app/`,
`lib/`, and `rails.app_dirs`. This keeps preloaded
classes from a local bundle out of allocation-derived edges by default while
allowing projects to include code in engines or other directories. Line coverage
and RSpec described-class tracking keep their existing project-wide scope. Starting
after the boot baseline keeps startup allocations out of the first test. Each fork has its own copy of
the collector. The Rails parallel parent keeps collecting through suite hooks
such as Minitest's `after_run`, which contribute to every test file. Allocation tracking reuses the
coverage snapshots, map format and predictor.

This observes construction independently of the methods called on the object. It can select construction-only consumers and miss uses of an
instance allocated before the test. Anonymous subclasses contribute their named ancestors without being retained in the resolver cache. On CRuby, tracking starts by default when Rails support is enabled.
A missing extension in auto mode makes the map stale so an incomplete map cannot guide selection. Applications can opt
out to avoid the process-wide allocation hook. Other Ruby engines lack the required event.

## Constant reads

A scalar such as `Config::LIMIT` can affect a request without executing its assignment or allocating an instance of an application class. Rubydex indexes application directories, runnable tests and conventional test helpers at map startup. Rails Minitest process workers inherit the parent’s index at fork. Independently launched map processes each build their own. Its resolved references connect each constant assignment to its readers using lexical nesting and ancestor relationships. For example, a read of `ChildConfig::LIMIT` can depend on a definition of `BaseConfig::LIMIT`. The lookup does not execute application code. For each reader with a cross-file dependency, Prism provides the enclosing method and body line ranges. The collector keeps the resulting file and line-range index for the suite and releases the analysis graph.

The index groups matching definition files by reader file and method body line range. RSpec checks those ranges against cumulative line deltas. Minitest checks the counters cleared at its existing file boundaries. Reads outside a method use the touched reader file as the unit of attribution, since a class or block declaration can have a different coverage line than its constant expression. These edges use the same hook attribution, serialization, and selection paths as ordinary coverage. This one-hop index does not trace transitive initialization-time dependencies.

## Dependencies from `described_class`

Issue #26 describes classes that contain only constants or declarations. After the class has loaded, using it can leave its line counts unchanged. Plain Ruby classes and models used without SQL may also produce no ActiveRecord notifications. For each executed example, the collector reads the group's `described_class` and adds definition files for the named class or module and its `ancestors`. This works independently of Rails and is enabled by default. Set `described_class.enabled: false` to disable it.

At example start, the formatter completes the usual spec switch and coverage flush before calling `Map#add` for the runnable top-level group's spec. Shared examples contribute to the consuming spec, and contributions from multiple groups in one spec file form a union. The existing coverage reads, spec file granularity, and map format also serve this collector. Coverage tests continue to verify context hook attribution.

The collector resolves each part of the constant name without searching inherited constants. It stops if it encounters a registered autoload and checks that the final constant is the original object before looking up its definition with `const_source_location`. It records relative paths only for real files inside the project. Strings, anonymous objects, built-ins, removed constants, and external definitions contribute no paths.

Each formatter caches results by class object identity for its own lifetime. Repeated examples can reuse the ancestor list and definition lookups for a target, and different targets can reuse lookups for common ancestors. Redefining a class under the same name gives it a different object identity and a separate cache entry.

A missing, replaced, or autoload-pending constant can become resolvable after a test restores it. The resolver retries these lookups and only caches a complete ancestor result. The cache reflects the ancestors and definition locations at the first complete lookup. It can miss ancestors added later to the same object, definitions spread across files that reopen a class, and dynamic dependencies on paths that never execute. Continue using static mappings, ActiveRecord tracking, and full-suite audits alongside this collector.

## Spec selection and full-run fallback

The predictor takes the union of the map's reverse lookup, static mappings, and changed spec files themselves. It filters out spec paths that disappeared after a deletion or rename so RSpec receives existing paths.

A missing or stale map, a pipeline outside a merge request, a large change, or an explicit full-run request triggers the full suite. The consuming project configures full-run paths for changes such as gem dependencies, CI definitions, migrations, and external data. Static mappings can cover templates and new files.

A broad path rule such as `config/**/*` also matches files that selection could handle, such as locale files. `full_run.exclude_paths` narrows a path rule without listing every other file under the directory. An exclusion only removes a path from the path rule, so labels, tokens, and the changed-file limit still apply. Ruby coverage does not record files read as data, so an excluded file of that kind needs a static mapping to select any tests. Without one, a change to that file alone selects nothing.

Full-run tokens match the merge or pull request title as well as the commit message. A token in a commit message stops applying after the next push, so a request that must run the full suite on every pipeline would need the token in each commit. A token in the title stays until someone edits the title. The title is checked before the commit message so that `reason_code` names the setting that persists. The former key `full_run.commit_message_tokens` raises an error instead of being ignored, because ignoring it would silently stop its tokens from forcing full runs.

A single frontend change can select every system spec. Keeping a separate array of those specs for each changed file would multiply memory use by the number of files matching the same rule. The predictor counts matches as it processes each file and caches whether each candidate path exists for the duration of the prediction. The existing paths in that cache form the selection. This checks each path once, including missing targets, and lets the selection report retain counts without retaining the candidate arrays.

`select` lists the changed files for which the prediction found no test. A new source file without a static mapping, or a file that coverage cannot record, selects nothing, and before the list only the per-file counts in a run report showed it. The list shows those gaps on standard error and in the metrics of each merge request. A file counts as matched only when one of its candidate tests exists, since a static mapping that points to a missing test runs nothing. Changed test files are left out, because a test file is its own test and a deleted one leaves nothing to run. Full-run paths are left out too, because a change to one always runs the whole suite. The list needs a prediction, so it is null outside merge requests, for a missing or stale map, and when computing the prediction for a full run fails. `unrelated_paths` removes known noise, such as documentation, from the list. It does not affect selection or full-run rules, so marking a file as needing no tests cannot hide it from the changed-file limit or a full-run path.

`init` writes these project-level rules as an editable Rails preset. It includes conventional paths even when they do not yet exist, so adding the first migration or request spec later needs no setup change. The project directories select the initial runner preset. When both suites exist, RSpec remains the default for compatibility and `--runner` lets the user choose which suite the configuration describes. Keeping the preset in the generated file lets existing projects retain their selection policy across gem upgrades.

Selection matches changed files by their project-relative paths. When generating a full-run rule for the configuration itself, `init` resolves the project root and the configuration's parent directory so that a directory symlink produces the same rule as the tracked path. Glob mappings likewise check the resolved location of each spec, since an in-project symlink can point into a different checkout.

Ruby coverage cannot associate a JavaScript module or stylesheet with the browser scenarios that exercise it. The preset therefore maps frontend changes to the conventional browser suites for the chosen runner (`spec/system/` and `spec/features/` for RSpec, `test/system/` for Minitest). A separate `test_glob` field keeps source captures in existing `test` templates literal, including filenames that contain glob metacharacters. Glob results are shared across changed paths within one prediction and refreshed for the next prediction.

A full run still computes the prediction when the change comes from a merge request and the map is usable, and the selection report keeps it apart from the specs that run. Full-run rules match a large share of merge requests in some projects. In one GitLab project with 18 parallel nodes, applying them to three months of merges produced full runs for 39–46% of merge requests. Recording the prediction makes those runs, and a pre-adoption period of forced full runs, auditable on the same commit. It also shows whether a full-run path rule is still needed. The prediction is skipped outside merge requests and for a missing or stale map, since there is no diff to predict from or no trustworthy map. A failure while computing it is recorded and does not fail `select`, because every spec runs anyway. On the selective path, the same failure still propagates.

`RAILS_TIA_FORCE_FULL_RUN` lets CI variables turn selection off. Fallback checks it last, so `reason_code` keeps the rule that would apply without the override and the report records the override separately as `forced`. During a forced period, the reason codes still measure how often each rule triggers. An unrecognized value fails instead of being ignored, so a typo cannot leave selection enabled.

`metrics.json` and the selection report call the count of specs that run `selected_spec_count`, and the prediction's count is `prediction.spec_count`. The two differ only for a full run with a usable map.

A successful prediction can select zero specs. Authentication failures and errors retrieving diffs or artifacts must propagate as errors. Treating them as an empty change list could let a job succeed while skipping required tests.

## GitLab authentication and changed files

The GitLab adapter authenticates only with the job's `CI_JOB_TOKEN`. An access token stored in a CI/CD variable cannot be limited to protected branches when merge request branches need it, and it has to be issued, scoped, and renewed. Map discovery lists pipelines and jobs. The job token table in GitLab's documentation lists neither endpoint, but GitLab's source has accepted the job token on both since 18.3, the release in which fine-grained job token permissions became generally available. A job token reading its own project passes the permission check unless the project has restricted its own entry with fine-grained permissions. Artifact downloads accepted the job token earlier. GitLab 18.3 is therefore the minimum version. On older versions the listing endpoints ignore the job token and answer as for an anonymous request, so a rejection reports the version and the permissions rather than only the status.

The job token cannot read merge request diffs or compare commits, so changed files come from Git. A two-dot diff between the base commit and `CI_COMMIT_SHA` needs only those two commits, not their common ancestor, so it works in a shallow clone. The adapter fetches the base commit by SHA when it is missing, as GitLab's merge request pipeline documentation shows, and adds `--depth=1` only to an already shallow clone because a depth on a complete clone would make it shallow. GitLab documents that `CI_MERGE_REQUEST_DIFF_BASE_SHA` also covers changes merged into the target by other merge requests in merged results pipelines. The adapter prefers `CI_MERGE_REQUEST_PIPELINE_BASE_SHA`, which GitLab recommends but still ships behind a disabled feature flag, then `CI_MERGE_REQUEST_TARGET_BRANCH_SHA`, which is set only in merged results pipelines. It chooses by which variable has a value rather than by `CI_MERGE_REQUEST_EVENT_TYPE`. If a merged results pipeline lacks the target SHA, the diff base yields a superset of the changes, which can only select more tests. A failed fetch or diff is an error, never an empty change list.

## Parallel maps and artifact integrity

Each process saves its own fragment. The GitLab adapter enumerates fragments in the artifact ZIP so it can handle the filenames and process counts used by the job. Test jobs often archive logs and coverage beside the fragments. In a GitLab.com project with 18 parallel nodes, the artifacts were about 40 MB per node, so every merge request downloaded about 700 MB to read small maps. GitLab can extract one file from a job's artifacts on the server, but only for a known path. Merging each node's process fragments into a file at a fixed path in the same job makes that path known, so `map fetch` downloads only those files. Keeping the merge in each node, rather than in a separate merge job, avoids a merge job downloading every node's full artifacts and keeps the node completeness checks below. When the configuration names a directory or glob, the adapter streams the archive to a temporary file instead of holding it in memory. For numeric parallel jobs, it checks that all nodes succeeded, their indices are consecutive, and their fragments are present, valid, fresh, and from the same commit. `map merge` rejects fragments from different commits, because the merged map carries a single `commit_sha` that the fetch compares with the source pipeline. Without the check, a stale fragment left in the directory could be merged under the newer commit and pass that comparison. When generating a GitLab map, the merge checks each input against the job commit and the same completeness and freshness rules used during fetch. Once the fragments are combined, a valid sibling can hide an empty spec list or missing metadata. A merged map keeps the oldest generation time, so a fragment marked stale by a failed test makes the merged map stale too. A retrieval error preserves the existing merged map. When retrieval succeeds and no map is available, the adapter workflow removes the old map so selection falls back to the full suite.

The GitLab adapter chooses the map pipeline by the map jobs rather than the pipeline status. Projects that auto-cancel pipelines on new pushes rarely finish a pipeline successfully. In the GitLab.com project above, 64 of 100 recent push pipelines on the default branch were canceled and 7 failed. A pipeline canceled or failed after its map jobs finished still holds a complete map, so the adapter checks the newest `map_pipeline_candidates` pipelines in ID order and uses the first one whose map jobs pass the completeness checks and whose maps validate. The pipelines API accepts one `source` per request, so the adapter lists each configured source and merges the results.

Problems with a candidate's data move on to the next candidate: missing, failed, or duplicate map jobs, an empty, corrupt, stale, or wrong-commit map, and a missing artifact. GitLab lists a job's `artifacts_file` only while its archive can be downloaded, so expired artifacts are skipped before any download. A map is generated while its job runs, so a map job that finished before the freshness cutoff is skipped without downloading. The documentation does not state the response for a file missing from the artifacts. By the time the adapter requests the file, the same token has listed the pipelines and jobs and the job reports a downloadable archive, so a 404 or 410 is read as a missing file. Authentication failures, other HTTP errors, and transport errors still fail the fetch, since treating them as a missing map could hide an access problem. When no candidate is usable, the fetch succeeds with no map and selection runs the full suite, the same outcome as finding no pipeline. This keeps one bad map from stopping every merge request job. The cost is that a persistent configuration mistake shows up as full runs with warnings rather than as failures, so the run history's `missing_map` rate is the signal to watch.

For a GitHub Actions PR merge checkout, the first parent of the merge commit is the baseline for both the diff and the map. A direct PR head checkout uses its common ancestor with the target commit from the event. The target branch can advance while CI is running, so the adapter looks for a successful workflow run at that exact baseline commit.

The workflow that generates the map collects fragments from all workers and uploads one merged map. The fetching job validates that map and saves it in a subdirectory so a later `map merge` in the same workspace cannot mix it with newly generated fragments.

A missing successful run, a missing artifact, or a confirmed expiry triggers a full run. A download `404` can also indicate insufficient access, so the adapter lists artifacts again and falls back to the full suite only when that listing confirms the artifact is missing or expired.

The GitHub Actions adapter requires explicit configuration. Existing GitHub Actions workflows that use the generic Git adapter through `auto` can keep their checkout and diff settings.

GitLab and GitHub Actions can redirect artifact downloads to signed URLs. The HTTP client follows redirects and strips authentication headers when the origin changes, preventing the API token from reaching the signed URL's host. Error messages show only the original request URL to keep signed URLs out of CI logs.

## Ongoing validation

A test file that the map does not list can still be selected by a static mapping or its own change, but never through coverage. The map job may have filtered it out by tag or name, left it to a job that does not collect the map, or run before it was added, or the file may define no tests. `select` records these files as `unmapped_specs` and `doctor` counts them, so a gap in map generation shows up before audits reveal a miss. Changed test files are left out, since a new test cannot be in a map generated before it and its own change selects it. `map merge` does not report them, because a GitLab node merges only its own share of the suite and would list every other node's tests.

Selective runs cannot reveal failures in specs they omit. Use `audit` to compare predictions with JUnit results from full-suite runs on an ongoing basis. Auditing a full run against its recorded prediction turns each rule-triggered or forced full run into such a comparison without an extra pipeline. Before enabling selective execution, offline checks using historical lists of changed files can help estimate savings and evaluate missed failures.

A failed full run on the default branch can be audited after the fact against the selection that the changes since the previous full run would have produced. `select --base` lists those changes with a two-commit git diff, as the GitLab adapter does for merge requests. Both use `git diff --relative` from the project root so paths match the dependency map even when the application occupies a repository subdirectory. The diff needs no CI API, which GitLab's job token could not use for a comparison, and a two-dot diff needs only the base commit, even in a shallow clone. The diff always ends at the checkout, because the prediction checks the working tree for test files. A base that is not an ancestor of `HEAD` adds its own changes and widens the prediction. Checking ancestry needs history that a shallow clone lacks, so rails_tia leaves this check to the caller.

Failures that the previous full run also had are not misses of the new changes. The baseline comparison works per testcase rather than per file, because excluding a file that already failed would hide a new failure in it. JUnit identifies a testcase only by its classname and name. A renamed example therefore counts as a new failure, and so does a testcase without a name. Both report a miss rather than hiding one. Two testcases with the same name in one file cannot be told apart, so a new failure of one can be hidden by an old failure of the other. Unreadable baseline XML could only add misses, but it more likely means the wrong directory was passed, so it makes the audit invalid. Test files excluded by the baseline or by the ignore list are recorded apart from missed specs. Recursive discovery can include the current run in its own baseline and hide new failures. The audit rejects files shared by both inputs using device and inode numbers so links are detected. Separate runs can produce identical XML, so matching contents alone do not invalidate an audit.

## Regression tests with a Rails application

`test_apps/rails_app` is a small Rails application with dependency sets that can be checked by hand. Keeping it under `test_apps` rather than `spec/fixtures` keeps its specs out of default spec discovery. It shares the repository's root bundle and is excluded from the distributed gem.

To compare collectors, the fixture keeps separate handwritten expectations for the collected map and for the predictor's selected specs. Exact dependency sets for dedicated source files catch both missing consumers and unrelated specs added by mistake. For suite hooks, the expected set of all specs comes from the fixture's file list, independently of the map. Template selection also runs against a map with runtime dependencies removed to isolate the contribution of static rules.

The fixture loads its model before the suite starts. Comparing normal loading, eager loading, and runs with both ActiveRecord and object allocation tracking disabled shows which dependencies come from executing the model definition on first load and which come from the ActiveRecord collector. Shared data setup avoids SQL carrying a model name so setup alone cannot give every spec a model dependency.

Each child process runs a temporary copy with its own database, map fragments, and environment. Normal and eager-loading runs exercise definition order and fixed seeds. Each run checks several cases to limit startup costs. Mutation tests retain the map from the passing baseline, then check structured assertion failures in both the full and selected runs after the change. This ensures that a startup exception cannot count as detecting the injected fault. The fixture measures correctness. Performance needs to be evaluated separately.

## CI run history

When a job sets `RAILS_TIA_REPORT_DIR`, the formatter and CLI write a JSON report for each operation. The consuming CI workflow authenticates to its storage provider and transfers the files, so the gem needs no cloud SDK or CI artifact service. Each report has a UUID and is published by renaming a temporary file. Parallel jobs can upload to the same destination without filename collisions, and retrying an upload reuses the same key.

The SHA-256 digest of the uncompressed map JSON identifies the map used for prediction. Maps from the same commit can differ in their dependencies or generation time. Hashing the JSON also works with existing maps and preserves their IDs across recompression. A merge archives the map under its ID and records the IDs of its fragments so a prediction can be traced back to the workers' timings and tracking settings. Timings use a monotonic clock and follow the coverage reads at runner boundaries.

`metrics.json` records `reason_code` and identifies the map that `select` read by its ID, commit, generation time, and CI run. A project can keep `metrics.json` as a job artifact without collecting run reports and still tell which rule caused a full run and which map run produced a selection. `select` therefore computes the map ID even when run reports are disabled. Each map fragment records the CI run that generated it (`GITHUB_RUN_ID` or `CI_PIPELINE_ID`). A merged map keeps the run only when every fragment names the same one. A map combined from several runs, or with fragments collected outside CI, has no single run to trace. The map format version stays 1, because the reader ignores fields it does not know and a map without the field loads with no run.

Passing the selection report to `audit` carries the prediction's UUID into the audit record. Two predictions can select the same specs from different changed files or maps and still be evaluated separately. A plain list of predicted paths carries no prediction ID.

For parallel suites, the caller can supply the expected XML paths relative to the JUnit directory. Audit records whether every expected file could be parsed as JUnit and whether the inputs identify the spec for every failure. All shards can arrive even when a failing testcase has no file path. Without an expected file list, completeness is unknown. Invalid audit inputs produce a null list of missed specs so they can be excluded from missed-failure counts.

If saving optional history fails, rails_tia warns on standard error so other RSpec formatters can finish writing JUnit and each command can return its primary result. Failure to save the working map or read a prediction supplied as audit input still fails the operation.

`stats` counts CI runs rather than reports. Parallel nodes can each run `select`, and retried jobs write again, so counting reports would make the rates depend on the number of nodes and retries. The latest report of a run is the decision the pipeline used. Selections in one run are told apart by their changes, since a job can evaluate several commits with `--base` or `--changed-files-from`. A run belongs to the period of its latest report, so nodes that finish on both sides of a boundary count in one period only. Selections from `--base` and `--changed-files-from` count as merge requests, so they are summarized apart from the adapter's. Runs outside merge requests always run the full suite, and including them would make the full-run rate follow the mix of pipelines. The executed distribution counts a full run as 100% to show the actual savings. The predicted distribution shows what the map would select without full-run rules, which is what a period of forced full runs or a review of `full_run.paths` needs. Auditing a full run against its selection cannot find a miss, so audits are summarized per comparison target.

An audit links to a selection through `prediction_id`. A retry can write a new selection with a new ID, and a single job can audit several different changes. To preserve misses from each change while counting retries once, `stats` looks up the selection's grouping key across the entire history, including selections recorded before the audit period. Without the selection report, distinct IDs stay separate because there is no evidence that they represent retries.

Reports are validated before grouping so an incomplete retry cannot replace a usable result. A missing `full_run` flag would lower the full-run rate. An audit with `valid: true` needs an explicit list of missed files because an absent list cannot establish that the audit found no misses. An audit with `valid: false` still counts as invalid even though its list is null.

Merge reports alone cannot show how the map changes. Per-node merges record partial maps, and every `map fetch` records the full map again. Selections record the ID of the map they used, computed the same way as the merge's, so the summary follows those maps and looks up their merge reports regardless of when they were recorded. Map generation uses the slowest worker of each run, since it sets how long the run takes. The text output uses only plain lines and lists, so it can be pasted into chat or a Markdown comment without relying on how either renders tables or headings. Sections are separated by blank lines because Markdown would otherwise continue the previous list item with the next section's first line.
