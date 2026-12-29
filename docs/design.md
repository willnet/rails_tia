# Design decisions

For setup and usage, see the [README](../README.md). For development and verification, see the [contributor guidelines](../AGENTS.md).

## Purpose and components

rails_tia uses the Rails application's RSpec or Minitest installation. Keeping both runners out of the runtime dependencies lets users install the CLI independently.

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

At suite start and at spec and hook boundaries, the formatter reads `Coverage.peek_result` and retains the previous line counts for project files. A change in cumulative counts identifies a file exercised in that interval, even if an earlier spec ran the same line. Newly observed files need at least one positive count. Retaining counts costs memory but leaves SimpleCov's data intact. Branch counts contribute only to the SimpleCov report.

Ruby builds each snapshot for all instrumented files, including gems. When branch coverage is enabled, the snapshot also contains branch data. Filtering project paths reduces the formatter's comparison work, but Ruby still pays the cost of collecting the full snapshot.

With `oneshot_lines`, Ruby records only the first hit on a line. Later specs that execute it would lose the dependency. RSpec collection requires ordinary line counts. SimpleCov 1.0 and later enable this mode through the `:oneshot_line` criterion or `coverage :line, oneshot: true`, so the formatter's error names those settings when it finds `oneshot_lines` counters.

On Ruby 3.4.12 with Bootsnap 1.21.1, loading `bootsnap/setup` after starting coverage causes initialization of the instruction sequence compile cache to fail. In Savanna's model, request, and system specs, disabling only the compile cache produced the same map as disabling Bootsnap entirely. The coverage entry point, `rails_tia/boot`, sets `DISABLE_BOOTSNAP_COMPILE_CACHE` so the load path cache remains available.

File boundaries limit snapshot overhead. In one Rails run with 1,966 spec files, reads took 25–31 ms each and about 53 seconds altogether. Per-example collection would require a read for every example.

## Hook attribution and startup dependencies

Group start and finish notifications let the formatter attribute `before/after(:context)` hooks, including their `:all` aliases, to the spec that runs the group. Dependencies from `before/after(:suite)` apply to every spec.

The RSpec formatter takes its first snapshot after spec loading as a baseline. Hits from Rails eager loading still appear in the cumulative coverage report and do not become dependencies of the first spec.

## Failed and interrupted runs

A failing example only limits what the map knows about its own spec. The example records no dependencies beyond the failure, so the map lists the spec in `failed_specs` and every selection includes it. Discarding the whole map for one flaky example would cost every pull request based on that commit an exact map. Maps of other commits run the full suite more often, because the base branch may have added files since. Merging keeps every failed spec, even if another fragment has the same spec without a failure. That fragment can come from a retry that ran only some of its examples.

In an incomplete map, any spec can lack dependencies, so selection cannot use it. The formatter marks a map as incomplete if RSpec stopped early, a file failed to load, or a hook outside the examples failed. Such a hook can leave state behind that changes what later specs run.

- When `before(:context)` fails, RSpec reports the examples of the group as ordinary failures without running them. The formatter recognizes them because RSpec never made them the current example.
- RSpec sends `stop` even while a signal or `exit` ends the process, so the formatter also checks for an exception in progress.
- The number of examples does not show whether a run finished. Queue runners announce zero examples at the start or, in every worker, the whole queue.

Minitest collection marks the map as incomplete after any failure.

The map records `complete` apart from `generated_at`, so `reason_code` distinguishes an incomplete map from an old one. Format version 2 introduced `complete` and `failed_specs`. Readers of version 1 ignore unknown fields and would trust an incomplete map, so the version number makes them reject it. The current reader accepts both. Version 1 marked a failed run with a generation time of 1970, which still makes the map stale.

## Minitest attribution and Rails process workers

Before each test method, the adapter switches to the runnable test's file so setup, teardown, queries, and renders share its attribution. A class trace during loading records every test file that opens a runnable class. Any of those files can include a shared test, so the collector attributes dependencies to all of them and links the files to each other. A selective run can then load the whole class. For generated classes, the collector can also resolve the method or constant definition.

Minitest clears coverage counters at file or suite boundaries. It requires ordinary line counts before tests start because clearing one-shot coverage cannot re-arm a line. Clearing preserves file entries, so the adapter checks for a path from the initial snapshot at every boundary. Its disappearance signals a coverage restart that could lose dependencies on loaded code. The adapter loads before the application and registers its `after_run` hook early so application hooks finish before it publishes the fragment.

Rails runs tests in forked workers and sends reporter notifications to the parent. After cleanup, each worker writes a map to a run-specific directory. The parent requires one map for every worker in the actual pool, including idle workers, before merging a CI fragment.

A worker with a collection error keeps draining the queue and returns from cleanup so Rails can deregister it. Its missing or invalid map fails collection in the parent. An incomplete placeholder covers interruptions and tools that stop coverage before the final flush. Rails isolation forks again outside the worker collector, invalidating collection. Thread-parallel tests share counters and cannot be attributed separately.

## ActiveRecord dependencies

A model can be used after loading without executing another line of its definition. Coverage alone can miss uses of a model such as this one:

```ruby
class Account < ApplicationRecord
  belongs_to :user
end
```

The collector resolves model names from `sql.active_record` and `instantiation.active_record` events with `Module.const_source_location`. In one Rails application, adding these model files increased the dependency count from 402 to 594 (48%). Rails tracking defaults to enabled when Rails loads so projects record these dependencies without extra configuration.

## ActionView dependencies

Shared partials and layouts often have consumers that filenames alone cannot identify (issue #27). The collector adds the template from each ActionView notification to the rendering spec's dependency set. This fits the existing map format and predictor. `rails.action_view` defaults to enabled and works independently of ActiveRecord tracking. Disabling Rails support turns off both.

Rails 7.2.4 emits `render_template.action_view`, `render_partial.action_view`, `render_collection.action_view`, and `render_layout.action_view`. Partial-specific layouts omit the layout event, so the collector also listens for `!render_template.action_view`, which fires on each render, even after compilation. The `layout` payload contains a virtual name. The absolute `identifier` locates the file. The collector verifies it exists inside the project and stores its relative path. Tests cover ERB on Rails 7.2.4. HAML and other Rails versions remain unverified.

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

Both runners drain the set at their existing spec and hook boundaries. The described-class resolver finds each named class and its ancestors. Allocation tracking limits definitions to `app/`, `lib/`, and `rails.app_dirs` so a local bundle stays outside the map by default and projects can opt in engines. Line coverage and RSpec described classes retain project-wide scope.

`rails.app_dirs` accepts globs instead of reading the autoload paths from Zeitwerk. `Rails.autoloaders.main.dirs` can include engine roots that a project does not want to track, and code outside autoloading, such as a `lib/` that is not autoloaded, can still need tracking. A glob such as `packs/*/app` includes new packs while keeping the tracked directories visible in the configuration. Listing `packs` itself would also treat each pack's specs and other Ruby files as definitions. The configuration expands globs once at load time, so constant and allocation tracking search the same directories. An entry that names an existing directory is never expanded, because a directory such as `packs/billing[v1]` would not match itself as a glob and would silently go untracked. Like absolute paths and `..`, matches that resolve outside the project are rejected so definitions stay within the project.

Tracking starts after the boot baseline to exclude startup allocations. Each fork inherits its own collector. The Rails parallel parent continues collecting through suite hooks, including Minitest's `after_run`, whose dependencies apply to every test file. Allocation tracking reuses the existing coverage boundaries, map format, and predictor.

Construction alone records a dependency. Using an instance allocated before the test can go undetected. Anonymous subclasses contribute named ancestors without entering the resolver cache. CRuby enables tracking by default with Rails support. If the extension is missing in auto mode, collection marks the map incomplete. Projects can disable the process-wide hook. Other Ruby engines lack the required event.

## Constant reads

A request can read `Config::LIMIT` without executing its assignment or allocating an application object. At collection startup, Rubydex indexes application directories, runnable tests, and conventional helpers. Forked Rails workers inherit the index. Independently launched processes build their own.

Rubydex resolves references using lexical nesting and ancestors without executing application code. For example, `ChildConfig::LIMIT` can depend on `BaseConfig::LIMIT`. For each cross-file reference, Prism supplies the enclosing method and body line range. The collector retains the file and line-range index and releases the analysis graph.

The index groups matching definition files by reader file and method body line range. RSpec checks those ranges against cumulative line deltas. Minitest checks the counters cleared at its existing file boundaries. Reads outside a method use the touched reader file as the unit of attribution, since a class or block declaration can have a different coverage line than its constant expression. These edges use the same hook attribution, serialization, and selection paths as ordinary coverage. This one-hop index does not trace transitive initialization-time dependencies.

## Dependencies from `described_class`

Issue #26 describes classes that contain only constants or declarations. After the class has loaded, using it can leave its line counts unchanged. Plain Ruby classes and models used without SQL may also produce no ActiveRecord notifications. For each executed example, the collector reads the group's `described_class` and adds definition files for the named class or module and its `ancestors`. This works independently of Rails and is enabled by default. Set `described_class.enabled: false` to disable it.

At example start, the formatter completes the usual spec switch and coverage flush before calling `Map#add` for the runnable top-level group's spec. Shared examples contribute to the consuming spec, and contributions from multiple groups in one spec file form a union. The existing coverage reads, spec file granularity, and map format also serve this collector. Coverage tests continue to verify context hook attribution.

The collector resolves each part of the constant name without searching inherited constants. It stops if it encounters a registered autoload and checks that the final constant is the original object before looking up its definition with `const_source_location`. It records relative paths only for real files inside the project. Strings, anonymous objects, built-ins, removed constants, and external definitions contribute no paths.

Each formatter caches results by class object identity for its own lifetime. Repeated examples can reuse the ancestor list and definition lookups for a target, and different targets can reuse lookups for common ancestors. Redefining a class under the same name gives it a different object identity and a separate cache entry.

A missing, replaced, or autoload-pending constant can become resolvable after a test restores it. The resolver retries these lookups and only caches a complete ancestor result. The cache reflects the ancestors and definition locations at the first complete lookup. It can miss ancestors added later to the same object, definitions spread across files that reopen a class, and dynamic dependencies on paths that never execute. Continue using static mappings, ActiveRecord tracking, and full-suite audits alongside this collector.

## Spec selection and full-run fallback

The predictor takes the union of the map's reverse lookup, static mappings, changed spec files themselves, and discovered specs that the map does not list. It filters out spec paths that disappeared after a deletion or rename so RSpec receives existing paths.

A missing, incomplete, or stale map, a pipeline outside a merge request, a large change, or an explicit full-run request triggers the full suite. The consuming project configures full-run paths for changes such as gem dependencies, CI definitions, migrations, and external data. Static mappings can cover templates and new files.

Use `full_run.exclude_paths` to narrow a broad rule such as `config/**/*`. Exclusions apply only to path matching. Labels, tokens, and the changed-file limit still apply. Data files such as locale YAML have no Ruby coverage, so an excluded locale change alone selects nothing unless a static mapping covers it.

A full-run token in a request title applies across pushes until the title changes. A token in a commit message applies to pipelines for that commit. Checking the title first makes `reason_code` identify the persistent trigger. The former key `full_run.commit_message_tokens` raises an error because silently ignoring it would disable those full-run requests.

A single frontend change can select every system spec. Keeping a separate array of those specs for each changed file would multiply memory use by the number of files matching the same rule. The predictor counts matches as it processes each file and caches whether each candidate path exists for the duration of the prediction. The existing paths in that cache form the selection. This checks each path once, including missing targets, and lets the selection report retain counts without retaining the candidate arrays.

A changed source file can have no recorded consumers or static mapping. `select` reports unmatched paths on standard error, lists them in the selection report, and records their count in metrics. A candidate counts only if the test file exists. Changed tests and effective full-run paths are exempt. `unrelated_paths` suppresses diagnostics for known cases such as documentation, while all full-run rules and the changed-file limit still apply. The list is null whenever no prediction is available.

`init` writes these project-level rules as an editable Rails preset. It includes conventional paths even when they do not yet exist, so adding the first migration or request spec later needs no setup change. The project directories select the initial runner preset. When both suites exist, RSpec remains the default for compatibility and `--runner` lets the user choose which suite the configuration describes. Keeping the preset in the generated file lets existing projects retain their selection policy across gem upgrades.

The RSpec preset repeats its rules inside packs when a `packs/*/spec` directory exists. A lockfile that lists Packwerk or packs-rails does not show where the specs live, so `init` looks at the directories. With RSpec's default pattern, a full run of `spec` would leave out every pack spec without an error, and a token such as `spec packs` would reach RSpec as one argument. The preset therefore prints `__ALL_SPECS__`, which is not a path. A script that does not handle it fails instead of running part of the suite. `init` also reports specs under `packs/` that the generated `spec_glob` misses, because selection would ignore changes to them. Packs deeper than `packs/*/` get this notice instead of generated rules, because their depth varies between projects and a wrong guess would look like complete coverage. If only deeper packs have specs, the notice also covers the full-run token and map collection. Widening `spec_glob` alone would count those specs while full runs still left them out.

`init` reads `config/shakapacker.yml` the way Shakapacker does. Both parse plain YAML without evaluating ERB and fall back from the `test` section to `production` and then to `app/javascript`, so the generated rule covers the directory that Shakapacker compiles. When `init` cannot use the path, it prints a notice and still writes the file, since the remaining rules do not depend on it. The dotenv files need no detection because a full-run path for a file that does not exist has no effect.

Selection matches changed files by their project-relative paths. When generating a full-run rule for the configuration itself, `init` resolves the project root and the configuration's parent directory so that a directory symlink produces the same rule as the tracked path. Glob mappings likewise check the resolved location of each spec, since an in-project symlink can point into a different checkout.

Ruby coverage cannot associate a JavaScript module or stylesheet with the browser scenarios that exercise it. The preset therefore maps frontend changes to the conventional browser suites for the chosen runner (`spec/system/` and `spec/features/` for RSpec, `test/system/` for Minitest). A separate `test_glob` field keeps source captures in existing `test` templates literal, including filenames that contain glob metacharacters. Glob results are shared across changed paths within one prediction and refreshed for the next prediction.

Full-run rules can affect enough merge requests to make their predictions worth auditing. In one GitLab project with 18 parallel nodes, the rules would have run the full suite for 39–46% of merge requests over three months. Recording what the map would select lets projects audit forced runs before adoption and reassess broad full-run rules.

With a usable map and a merge request diff, a full run records its prediction separately from the tests that run. A prediction error is recorded and the full run proceeds. During selective execution that error propagates. Outside merge requests or with a missing, incomplete, or stale map, the report records a null prediction.

`RAILS_TIA_FORCE_FULL_RUN` lets CI variables turn selection off. Fallback checks it last, so `reason_code` keeps the rule that would apply without the override and the report records the override separately as `forced`. During a forced period, the reason codes still measure how often each rule triggers. An unrecognized value fails instead of being ignored, so a typo cannot leave selection enabled.

`metrics.json` and the selection report call the count of specs that run `selected_spec_count`, and the prediction's count is `prediction.spec_count`. The two differ only for a full run with a usable map.

A map describes the code at its own commit. If the base of a pull request is a different commit, a spec can have gained a dependency in between. The map does not list it, so selecting from the pull request's changes alone could miss that spec. The GitHub Actions, GitLab, and CircleCI adapters therefore also list the files that differ between the map commit and the base. If the spec gained the dependency through a file that it already ran, that file appears in one of the two lists. The lists stay separate because comparing the map commit with the checkout directly would hide a file that the base branch changed and the pull request changed back. The comparison looks only at the contents of the two commits, so the map commit does not need to be an ancestor of the base.

A file added on the base branch can bring in a dependency without changing any file that a spec ran, for example when code loads every file in a directory. The comparison lists the added file, but neither the map nor the comparison tells which specs use it. The full suite therefore runs with the reason code `added_since_map`, even if the pull request also changed or removed that file. A static mapping does not prevent this, because it names the specs that test a file and not every spec that loads it. An added spec does not trigger the rule, since selection includes it and other specs do not load it. Neither does a file matching `unrelated_paths`, which the project has declared to need no tests.

A file that the pull request itself adds can cause the same gap, even with a map of the base commit. The rule leaves those files out, because most pull requests that add code would otherwise run everything. `select` names such a file when it finds no specs for it, and the author can add a static mapping. The rule is checked after the others, so its reason code counts only the runs that no other rule would have made full. A project can use that count to weigh its cost.

Editing a file that specs read as data has the same effect as adding one, for example when a YAML file lists the classes to load. The comparison lists the edited file, but coverage did not record who reads it. No rule covers this, because the map cannot tell such a file from any other file without coverage, and running everything for each of them would include every script and stylesheet. Static mappings and full-run paths for the data file close the gap, since both apply to the changes since the map. A pull request that edits the file needs them anyway. The generated preset already runs everything for changes under `config/`.

Full-run rules apply to both lists. After a lockfile or shared setup change on the base branch, the recorded dependencies may no longer describe the suite. A pull request can therefore run the full suite because of changes that it did not make. The reason text names those files as changes between the map and the base, and `own_reason_code` is null for such a run, so a project can measure how often it happens. `RAILS_TIA_FORCE_FULL_RUN` does not affect `own_reason_code`, because projects also measure during a forced trial. `unmatched_files` lists only the pull request's own files, because its author cannot act on the others.

With a missing, incomplete, or stale map, every spec runs whatever changed, so the commits are not compared. If another rule already requires a full run, a failed comparison does not stop it. The report then has no prediction, because one made without the changes since the map could look like a missed failure in an audit. During selective execution, a failed comparison is an error. A map without a recorded commit cannot be compared, and `changed_files_since_map` is then null.

A successful prediction can select zero specs. Authentication failures and errors retrieving diffs or artifacts must propagate as errors. Treating them as an empty change list could let a job succeed while skipping required tests.

## GitLab authentication and changed files

The GitLab adapter uses the job's `CI_JOB_TOKEN`. An access token for merge request branches would need provisioning and renewal and could not be restricted to protected branches. Map discovery needs the pipeline and job listing endpoints. GitLab has accepted job tokens on both since 18.3, when fine-grained job token permissions became generally available. Earlier versions accept job tokens for artifact downloads but treat these listing requests as anonymous. Authentication errors therefore name the minimum version and required permissions. A project's own job token can read it unless its fine-grained settings restrict access.

The adapter requires GitLab Premium or Ultimate, because GitLab accepts job tokens for artifact downloads only on these plans. On a lower plan, GitLab answers the download as if the project did not exist, although the same token has just listed the project's jobs. The adapter recognizes this answer and fails. If it treated the answer as a missing artifact, it would skip every pipeline, and each merge request would run the full suite without a visible cause.

The job token cannot read merge request diffs or compare commits. A two-commit Git diff needs only the base and `CI_COMMIT_SHA`, so it works in a shallow clone. The adapter fetches a missing base or map commit by SHA. It adds `--depth=1` only for an already shallow clone to preserve the checkout's history.

The adapter chooses the first available base in this order.

1. `CI_MERGE_REQUEST_PIPELINE_BASE_SHA` identifies the pipeline base when the GitLab feature is enabled.
2. `CI_MERGE_REQUEST_TARGET_BRANCH_SHA` identifies the target commit in merged results pipelines.
3. `CI_MERGE_REQUEST_DIFF_BASE_SHA` can include other changes merged into the target branch. That wider diff can select extra tests.

Choosing by value handles missing variables across pipeline types. A failed fetch or diff propagates as an error.

In every pipeline type, `CI_COMMIT_SHA` contains the chosen base plus the merge request's changes. The [comparison with the map commit](#spec-selection-and-full-run-fallback) is therefore complete, even in a merge train, whose base is not on the target branch.

`select` fetches the map commit from `origin`, while the [GitHub Actions adapter](#parallel-maps-and-artifact-integrity) fetches it in `map fetch`. GitLab Runner leaves credentials for `origin` usable for the whole job, and `select` already needs them for the base. Fetching in `map fetch` would require handing the job token to Git and would break jobs that fetch the map without a checkout. The adapter leaves Git's handling of redirects alone, because Git does not send the runner's credentials to another host, unlike the extra header that the GitHub Actions adapter uses.

## CircleCI maps and pull requests

On CircleCI, the workflow passes the map from the target branch to pull requests through the cache. Workspaces do not reach other pipelines, and downloading an artifact through the API takes a personal token. Such a token acts for one person, expires within a year, and would have to be available to every pull request job. The cache steps need no token. `map fetch` fails with a hint about `restore_cache` instead of reporting that no map is available, because an empty fetch deletes the map that the cache restored.

The cache key contains the commit of the map, so a pull request can ask for its own baseline first and accept the newest map otherwise. The newest map can be older or newer than the baseline. `select` therefore compares the contents of the two commits, with the same code and the same [limitation for files that specs read as data](circleci.md#which-map-a-pull-request-uses) as on GitHub Actions and GitLab. Apart from that limitation, a distant map only makes the selection larger. An evicted cache leaves no map and causes a full run.

CircleCI names the pull request in `CIRCLE_PULL_REQUEST` but not its target branch, so the target comes from `ci.circleci.base_branch`. The adapter selects specs only when it can tell that the pipeline belongs to a pull request from another branch, and runs the full suite otherwise. This includes pipelines that started before the pull request was opened. The baseline is the merge base with the configured branch. That diff can be too small if a pull request targets another branch, because the head can contain commits of the configured branch that the target lacks. CircleCI has the target only as a pipeline value of pull request events, which a job cannot read by itself. The workflow can pass it in `RAILS_TIA_PULL_REQUEST_BASE`, and a target other than the configured branch then runs the full suite. Pipelines for pushes have no such value. Running the full suite whenever the target is unknown would disable selection for projects that build on pushes, so the adapter assumes the configured branch there and the guide describes the limitation.

Labels are not available to the job. The adapter warns if `full_run.labels` is set, because a label that is supposed to force a full run would otherwise do nothing without any sign.

The CircleCI adapter requires explicit configuration. Existing CircleCI projects that use the generic Git adapter through `auto` can keep their settings.

## Parallel maps and artifact integrity

Each process writes a fragment. Downloading whole GitLab job archives to read them can be expensive. In one project with 18 nodes, each archive included about 40 MB of logs and coverage, totaling about 700 MB per merge request. Merging fragments within each node gives GitLab a fixed file path to serve directly and preserves per-node completeness checks. For a directory or glob, the adapter streams the archive to a temporary file and finds matching fragments in the ZIP.

For numeric parallel jobs, the adapter requires successful nodes with consecutive indices and valid, fresh fragments from the pipeline commit. A merged map carries one `commit_sha`, so `map merge` rejects mixed commits. In a GitLab map job, it also validates each input against the job commit and the fetch-time completeness and freshness rules. This catches empty spec lists or missing metadata before other fragments mask them. The merged map keeps the oldest generation time, and one incomplete fragment makes the whole map incomplete.

`CI_NODE_INDEX` and `TEST_ENV_NUMBER` do not identify a worker across containers. When each container of a matrix runs parallel_tests, every container has a process with `TEST_ENV_NUMBER` 2, and process IDs also repeat between containers. If names repeated, downloading all artifacts into one directory would keep one fragment per name, and the merged map would lose dependencies while still looking fresh. Each collector therefore ends its fragment name with a random part and records its node and process inside the fragment. `map merge --expect-nodes --expect-processes` compares those identities with the workers the CI configuration started. CircleCI numbers its containers itself, so `CIRCLE_NODE_INDEX` is the node unless `CI_NODE_INDEX` is set. It also numbers the only container of a job without `parallelism`. That one gets no node, so merging its fragment needs no `--expect-nodes`, as on other CI services. Comparing only a count would let a missing fragment and a duplicate cancel out. The check also rejects empty fragments, fragments without a worker, and fragments from different commits or runs, which `Map#merge!` accepts for local use. In CI, it compares each fragment with the merging job's commit and run instead of only with the other fragments. Otherwise a complete set left over from an earlier run, for example in a reused workspace, would pass when the current workers write nothing. A set from another commit would publish a map whose commit differs from its workflow run, and fetching that map fails. Outside CI, such as when merging downloaded artifacts locally, there is no current run to compare with. Incomplete and stale fragments pass the check. The merged map then triggers a full run at selection, so failing the merge would only add a failed job. The GitLab map job checks run alongside the worker check and still reject these fragments, so adding the worker check never relaxes an existing check. Merged maps omit the worker key to keep their JSON and map IDs unchanged. Readers ignore the key, so adding it did not need a new format version.

GitLab projects that cancel superseded pipelines may rarely finish a whole pipeline. In the project above, 64 of 100 recent default-branch push pipelines were canceled and seven failed. Completed map jobs still provide a usable map. The adapter therefore considers pipelines in any state and uses the first with complete jobs and valid maps. It lists each configured source separately because the pipelines API takes one source per request.

In a merge request pipeline, the GitLab adapter tries maps in the same order as the GitHub Actions adapter described below: those of the baseline commit, then the others by their distance in time from it. Unless a project uses merged results pipelines, the baseline is where the branch forked, so it can be days old. The newest map would then be far from it, and the changes in between would often cause a full run. `select` compares the contents of the two commits, so the order does not affect which failures selection can miss.

Pipelines older than `map.max_age_days` are dropped before `map_pipeline_candidates` applies. With an old baseline, they would be the nearest ones and could use up the limit while a usable map exists. The limit remains because each candidate takes another request for its jobs. The pipeline list does not show when the map jobs ran, so the pipeline's creation time decides, whereas GitHub lists the creation time of each artifact. A map from a job that was retried in an older pipeline is therefore not used.

The pipeline list does not show whether a map can be downloaded either, so pipelines without one count toward the limit. The GitHub Actions adapter lists the artifacts themselves and leaves out expired ones first. On GitLab, artifacts that expire before `map.max_age_days` can therefore use up the limit near an old baseline. The guide asks projects to keep them that long, because checking more pipelines would cost more requests whenever no map is usable.

The time of the baseline comes from Git, because GitLab 18.3 does not document the commits API as open to job tokens. A job that only fetches the map may lack Git or a checkout. Since only the order depends on the time, the adapter then warns and tries the newest maps after those of the baseline instead of failing. The GitHub Actions adapter does not need this, because it already reads the baseline from the checkout.

Pipelines outside merge requests have no baseline, so the newest map comes first. The [audit of a failed full run](gitlab-ci.md#auditing-a-failed-full-run) fetches its map in such a pipeline, while the GitHub Actions adapter fetches maps only for pull requests.

Missing, duplicate, or unsuccessful map jobs and empty, corrupt, incomplete, stale, or wrong-commit maps disqualify a candidate. The adapter skips jobs past the freshness cutoff and archives without downloadable artifacts before attempting a download. Since older pipelines are already dropped, the cutoff for jobs matters only when a pipeline's creation time cannot be read. After the token has listed a job with a downloadable archive, an artifact response of 404 or 410 counts as a missing file.

If all candidates fail these checks, fetch removes the old local map and succeeds, triggering a full run. Repeated `missing_map` reasons can signal a persistent configuration error. Authentication, other HTTP errors, and transport failures instead fail retrieval and preserve the existing map.

For a GitHub Actions PR merge checkout, the first parent of the merge commit is the baseline for both the diff and the map. A direct PR head checkout uses its common ancestor with the target commit from the event. The target branch can advance while CI is running, so the adapter prefers a map of that exact baseline commit. Paths in the diff are relative to the project root to match the map. Files outside the project keep their paths from the top of the repository, because full-run paths can name them and an unmatched file should stay visible. If the project has a file with the same path, the two count as separate changes, and the selection covers that path.

The workflow that generates the map collects fragments from all workers and uploads one merged map. The fetching job validates that map and saves it in a subdirectory so a later `map merge` in the same workspace cannot mix it with newly generated fragments.

A map of the baseline is often missing. Concurrency settings cancel superseded runs on a busy branch, a run can fail in a job unrelated to the map, and a pull request can start before the run finishes. The adapter therefore lists the latest runs in any state and the artifacts with the configured name, matches them by run ID, and tries up to ten maps in order of their distance in time from the baseline. Matching by run ID leaves out artifacts that forks, other workflows, and other events uploaded under the same name. Two list requests cover all candidates, because the limit on `GITHUB_TOKEN` requests applies to the whole repository. `select` compares the contents of the two commits, so a poor order only makes the selection larger. The state of the run does not matter for safety either. A failed collection marks its map as incomplete, and `map merge` can check that no fragment is missing.

A missing, expired, incomplete, or stale map moves on to the next candidate, and a full run follows if none is usable. A download `404` can also indicate insufficient access, so the adapter lists artifacts again and moves on only when that listing confirms the artifact is missing or expired. It lists the artifacts of the run, since newer uploads can push an existing artifact out of the repository-wide list. An invalid map, or one whose commit differs from its run's commit, is an error, because it points to a broken workflow that skipping would hide.

The comparison needs the map commit, which a shallow checkout lacks. `map fetch` fetches it, because the documented workflow keeps no checkout credentials and only this step has the token. The URL comes from the workflow's repository, so the token does not go wherever `origin` points. Git receives the token through environment variables that it reads as configuration, which keeps it out of process lists and `.git/config`. The same variables clear the header that actions/checkout may have saved, since Git would otherwise send both. They also make Git treat redirects as errors, because Git would send the token to the host that a redirect leads to.

The GitHub Actions adapter requires explicit configuration. Existing GitHub Actions workflows that use the generic Git adapter through `auto` can keep their checkout and diff settings.

GitLab and GitHub Actions can redirect artifact downloads to signed URLs. The HTTP client follows redirects and strips authentication headers when the origin changes, preventing the API token from reaching the signed URL's host. Error messages show only the original request URL to keep signed URLs out of CI logs.

## Ongoing validation

A test file missing from the map might be new, empty, filtered by tag or name, or assigned to a job without map collection. Its dependencies are unknown, so leaving it out of a selection could hide a failure without any sign. The predictor includes it in every selection and prediction, and `added_unmapped_spec_count` records the cost. Projects that relied on the earlier behavior can set `select_unmapped_specs: false`. This covers only files that the map does not name. A file whose dependencies were partly collected looks complete, which is why `map merge` checks for missing fragments. A missing or empty map still triggers a full run. `select` records files missing from the map as `unmapped_specs`, and `doctor` counts them. The selection report excludes changed tests because they select themselves. Reporting at merge time would flag every other node's tests in a parallel GitLab job.

Selective runs cannot reveal failures in specs they omit. Use `audit` to compare predictions with JUnit results from full-suite runs on an ongoing basis. Auditing a full run against its recorded prediction turns each rule-triggered or forced full run into such a comparison without an extra pipeline. Before enabling selective execution, offline checks using historical lists of changed files can help estimate savings and evaluate missed failures.

A failed full run on the default branch can be audited after the fact against the selection that the changes since the previous full run would have produced. `select --base` lists those changes with a two-commit git diff, as the CI adapters do. It uses `git diff --relative` from the project root so paths match the dependency map even when the application occupies a repository subdirectory. The diff needs no CI API, which GitLab's job token could not use for a comparison, and a two-dot diff needs only the base commit, even in a shallow clone. The diff always ends at the checkout, because the prediction checks the working tree for test files. A base that is not an ancestor of `HEAD` adds its own changes and widens the prediction. Checking ancestry needs history that a shallow clone lacks, so rails_tia leaves this check to the caller.

A baseline failure counts as pre-existing only if its testcase also failed in the previous full run. Comparing whole files could hide a new failure in an already failing file. JUnit identifies testcases by classname and name. Renamed or unnamed failures count as new. Identically named testcases in one file can mask each other's failures.

Unreadable baseline XML invalidates the audit because it may indicate the wrong directory. Recursive discovery can also include the current run in its own baseline. The audit rejects overlapping files by device and inode to detect links, while allowing independent runs with identical contents. Baseline and ignore-list exclusions are recorded separately from misses.

A pass on retry does not show that the change is unrelated to a failure, because the change itself can make a test unstable. The audit marks such a miss but keeps it in `missed_specs` and in the exit status. Projects that judge by the retry opt in with `--fail-on unresolved`. The retry is a separate input, because file names and modification times do not reliably tell which run came first. RSpec's example status file cannot replace it, because the file carries over results from earlier runs.

A wrong match would make a missed failure look resolved, so each name must identify exactly one testcase in both runs. Anything uncertain stays unresolved. For the same reason, missing retry results do not invalidate the audit. A run without failures has nothing to retry, and CI may skip the retry when many tests fail. Unreadable retry XML does invalidate it, as with the baseline.

## Regression tests with a Rails application

The [Rails fixture](../test_apps/rails_app/README.md) shares the root bundle and lives under `test_apps/` to keep its tests outside default RSpec discovery and the distributed gem.

Handwritten expectations for dedicated sources catch both missing and unrelated consumers. Suite-hook expectations use the fixture's own file list, so a missing spec cannot shrink the expected set. Template prediction also runs with runtime edges removed to isolate static rules.

The fixture loads its model before the suite starts. Comparing normal loading, eager loading, and runs with both ActiveRecord and object allocation tracking disabled shows which dependencies come from executing the model definition on first load and which come from the ActiveRecord collector. Shared data setup avoids SQL carrying a model name so setup alone cannot give every spec a model dependency.

Temporary copies isolate each run's database, fragments, and environment. Defined order and fixed seeds exercise attribution in normal and eager-loading modes. Checking several cases per run limits startup costs. Mutation tests use the passing baseline map and require structured assertion failures in full and selective runs, so a startup exception cannot count as detection.

## CI run history

When a job sets `RAILS_TIA_REPORT_DIR`, the formatter and CLI write a JSON report for each operation. The consuming CI workflow authenticates to its storage provider and transfers the files, so the gem needs no cloud SDK or CI artifact service. Each report has a UUID and is published by renaming a temporary file. Parallel jobs can upload to the same destination without filename collisions, and retrying an upload reuses the same key.

The SHA-256 digest of the uncompressed map JSON identifies the map used for prediction. Maps from the same commit can differ in their dependencies or generation time. Hashing the JSON also works with existing maps and preserves their IDs across recompression. A merge archives the map under its ID and records the IDs of its fragments so a prediction can be traced back to the workers' timings and tracking settings. Timings use a monotonic clock and follow the coverage reads at runner boundaries.

`metrics.json` records `reason_code` and identifies the map that `select` read by its ID, commit, generation time, and CI run. A project can keep `metrics.json` as a job artifact without collecting run reports and still tell which rule caused a full run and which map run produced a selection. `select` therefore computes the map ID even when run reports are disabled. Each map fragment records the CI run that generated it (`GITHUB_RUN_ID`, `CI_PIPELINE_ID`, or `CIRCLE_PIPELINE_ID`). On CircleCI this is the pipeline, because rerunning failed jobs starts another workflow and would give the fragments of one map different workflow IDs. A merged map keeps the run only when every fragment names the same one. A map combined from several runs, or with fragments collected outside CI, has no single run to trace. Adding this field did not need a new map format version, because the reader ignores fields it does not know and a map without the field loads with no run.

Passing the selection report to `audit` carries the prediction's UUID into the audit record. Two predictions can select the same specs from different changed files or maps and still be evaluated separately. A plain list of predicted paths carries no prediction ID.

For parallel suites, the caller can supply the expected XML paths relative to the JUnit directory. Audit records whether every expected file could be parsed as JUnit and whether the inputs identify the spec for every failure. All shards can arrive even when a failing testcase has no file path. An error outside the testcases, such as in an `after(:context)` hook, has none either and appears only in the counts of the suite. Audit rejects both, because the failing spec may be one that the prediction missed. In a baseline, such an error can only leave a miss in the report. In a retry, it may come from any of the retried specs, so no failure counts as passed. Neither invalidates the audit. Without an expected file list, completeness is unknown. Invalid audit inputs produce a null list of missed specs so they can be excluded from missed-failure counts.

If saving optional history fails, rails_tia warns on standard error so other RSpec formatters can finish writing JUnit and each command can return its primary result. Failure to save the working map or read a prediction supplied as audit input still fails the operation.

Counting every report would make selection rates depend on the number of nodes and retries. Within a CI run, `stats` keeps the latest selection for each change set. The latest report determines the period, so nodes finishing on opposite sides of a boundary count together. Explicit changes (`--base` and `--changed-files-from`) are treated as merge requests and grouped separately from adapter selections.

Merge request rates exclude other pipeline types, which always run the full suite. Executed ratios include full runs at 100% to show actual savings. Predicted ratios show how the map would perform without full-run rules. Audits are grouped by comparison target because auditing a full run against its actual selection cannot reveal a miss.

An audit links to a selection through `prediction_id`. A retry can write a new selection with a new ID, and a single job can audit several different changes. To preserve misses from each change while counting retries once, `stats` looks up the selection's grouping key across the entire history, including selections recorded before the audit period. Without the selection report, distinct IDs stay separate because there is no evidence that they represent retries.

Reports are validated before grouping so an incomplete retry cannot replace a usable result. A missing `full_run` flag would lower the full-run rate. An audit with `valid: true` needs an explicit list of missed files because an absent list cannot establish that the audit found no misses. An audit with `valid: false` still counts as invalid even though its list is null.

Per-node merges describe partial maps, and each fetch records another copy. To summarize the maps actually used, `stats` follows map IDs from selections to merge reports across the whole history. The slowest worker determines each run's generation time. Text output uses blank lines and plain lists so it pastes cleanly into chat and Markdown.
