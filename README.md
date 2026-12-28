# rails_tia

English | [日本語](README.ja.md)

rails_tia helps Rails projects run fewer tests on pull and merge requests. A full RSpec or Minitest run on the default branch builds a map of which project files each test uses. On a branch, `rails-tia select` looks up the changed files in that map and prints the test files to pass to your runner.

> rails_tia is under active development. Its command-line interface and configuration options may change between releases.

## Which tests will run?

| Change | What rails_tia selects |
| --- | --- |
| A pricing service changes | Every test file that exercised the service during map collection. That can include a checkout request spec as well as the service's own spec. |
| A new model is added | The Rails preset uses a naming rule to select its model spec or test if it exists, even before the next map is generated. Changed test files also select themselves. |
| `Gemfile.lock` changes | The full suite. The preset treats dependency changes as suite-wide. A missing, incomplete, or stale map also triggers a full run. |

The map uses Ruby line coverage and Rails events, so it can also record model dependencies from ActiveRecord queries and template dependencies from ActionView renders. For files Ruby reads as data or templates hidden by caching, you can add a static mapping or a full-run rule. See the [configuration reference](docs/configuration.md).

## Try it in your application

Use Ruby 3.3 or later with Minitest or RSpec (`rspec-core ~> 3.9`). Add the gem to your application's test bundle.

```ruby
gem 'rails_tia', group: :test
```

Install the bundle and generate the Rails preset from the application root. If Bundler needs to compile a gem from source, see the [build requirements](docs/usage.md#installation).

```sh
bundle install
bundle exec rails-tia init
```

**Build the map from a full suite.** Start with an empty fragment directory (default `tmp/rails_tia/fragments`) and use the command for your runner.

For RSpec, start SimpleCov before rails_tia if you use both. See the [RSpec coverage setup](docs/usage.md#rspec).

```sh
bundle exec ruby -rbundler/setup -rrails_tia/boot -S rspec \
  --require rails_tia/formatter --format RailsTia::Formatter
```

For Minitest, disable SimpleCov during collection. If your suite uses thread-parallel execution, set `PARALLEL_WORKERS=1` for this command. See the [Minitest guide](docs/usage.md#minitest).

```sh
bundle exec ruby -rbundler/setup -rrails_tia/minitest bin/rails test test/
```

After the suite passes, combine its fragments into the map that selection reads.

```sh
bundle exec rails-tia map merge
```

**Try a change locally.** Pass a project-relative path to see what would run if that file changed. Replace the example path with one your suite exercises.

```sh
echo app/services/pricing.rb | bundle exec rails-tia select --changed-files-from -
```

For example, if a service spec and a checkout request spec exercise the pricing service, the selected paths might be:

```text
spec/requests/checkout_spec.rb
spec/services/pricing_spec.rb
```

Run those paths with your usual runner, for example `bundle exec rspec spec/requests/checkout_spec.rb spec/services/pricing_spec.rb`. An empty selection means no tests matched. For a full run, the default output is `spec` for RSpec or `test/` for Minitest. The [usage guide](docs/usage.md#select-and-run-tests) includes a script that handles all three outcomes.

## Use it in CI

Publish the map from a successful full-suite job on the default branch. In each pull or merge request, run `bundle exec rails-tia map fetch`, then `bundle exec rails-tia select`. On CircleCI, the cache takes the place of `map fetch`. The CI adapter supplies the changed files. Follow the workflow for [GitHub Actions](docs/github-actions.md), [GitLab CI](docs/gitlab-ci.md), or [CircleCI](docs/circleci.md).

To try selection before skipping tests, set `RAILS_TIA_FORCE_FULL_RUN=1` and save selection reports with `RAILS_TIA_REPORT_DIR`. Compare the prediction with JUnit failures from the same commit using `audit --against prediction`. Once selection is enabled, use `stats` to track how much of the suite runs and whether full-suite audits find missed failures. See [auditing test selection](docs/audit.md) and [metrics and run history](docs/reports.md).

For local Git comparisons, parallel collection, and the optional Codex or Claude Code skill, see [setup and usage](docs/usage.md).

## Development

- [Design decisions and architecture](docs/design.md)
- [Rails test fixture](test_apps/rails_app/README.md)
- [Contributor guidelines](AGENTS.md)

## License

[MIT](LICENSE.txt)
