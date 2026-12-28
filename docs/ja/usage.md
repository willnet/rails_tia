# rails_tia のセットアップと実行

## インストール

Ruby 3.3 以降と、Minitest または `rspec-core`（`~> 3.9`）を使ってください。アプリケーションの Gemfile に rails_tia を追加します。

```ruby
gem 'rails_tia', group: :test
```

定数の追跡には Rubydex を使います。追跡を無効にしていても Bundler は Rubydex をインストールします。コンパイル済みの gem がないプラットフォームで Rubydex をソースからビルドするには Rust が必要です。[Rubydex のプラットフォーム別パッケージ](https://rubygems.org/gems/rubydex/versions/0.4.4)を参照してください。

ソース形式の gem をインストールするには make が必要で、CRuby では C コンパイラも必要です。ローカルのパスを依存関係に指定する場合は、マップを生成する Ruby で、gem のチェックアウトの中で `bundle install` と `bundle exec rake compile` を実行してください。

アプリケーションのルートで次のコマンドを実行し、依存関係をインストールして `.rails_tia.yml` を生成します。

```bash
bundle install
bundle exec rails-tia init
```

`init` は、`test/` があり `spec/` がない場合に Minitest を選びます。それ以外の場合は RSpec を選びます。明示的に選ぶには `--runner minitest` または `--runner rspec` を指定します。

## 設定

生成された `.rails_tia.yml` が、アプリケーションの構成に合っているか確認してください。スイート全体に影響する変更には `full_run.paths` を、名前からテストと対応付けられるファイルには `static_mapping` を使います。すべての設定項目とそのデフォルト値、ランナーごとに生成されるルールは[設定リファレンス](configuration.md)にまとめています。

テストがデフォルト以外のディレクトリにある場合は、プロジェクトルートからの相対パスで `spec_glob` を設定します。たとえば `./checks/**/*_spec.rb` と `checks/**/*_spec.rb` は、同じパスを選択し、同じパスで報告します。

## マップを生成する

フラグメントのディレクトリ（デフォルトは `tmp/rails_tia/fragments`）を空にしてから、プロジェクトルートでスイート全体を実行します。カバレッジを開始し、Bootsnap のコンパイルキャッシュを無効にするため、コレクターは Rails と `bootsnap/setup` より先に読み込んでください。`Bootsnap.setup` を直接呼び出している場合は、収集中は `compile_cache_iseq: false` と `compile_cache_yaml: false` を設定してください。Ruby がバンドル内の rails_tia を読み込めるように、`-rbundler/setup` を先に指定します。指定しないと、Ruby 4.1 では path や Git から取得した gem のコレクターが見つからなかったり、ロックされたものと違うバージョンの gem が有効になったりします。

### RSpec

```bash
bundle exec ruby -rbundler/setup -rrails_tia/boot -S rspec \
  --require rails_tia/formatter --format RailsTia::Formatter
```

同じ実行で SimpleCov のレポートも生成するには、`spec/coverage_setup.rb` に `require 'simplecov'` と `SimpleCov.start` を書き、`-rbundler/setup` と `-rrails_tia/boot` の間に `-r./spec/coverage_setup` を渡します。`rails_helper.rb` で SimpleCov を開始している場合は、その設定を共通のファイルに移し、ヘルパーでは `require_relative 'coverage_setup'` を使ってください。通常の行カバレッジは有効のままにしてください。ブランチカバレッジは有効にしてもかまいません。one-shot の行カバレッジには対応していません。

packs の中にもスペックがある場合は、[packs 用の収集のコマンド](#packs)を使ってください。

### Minitest

Minitest のプリセットでは、システムテストも含めるために `test/` を渡します。

```bash
bundle exec ruby -rbundler/setup -rrails_tia/minitest bin/rails test test/
```

直列で実行するか、Rails のプロセスワーカーを使ってください。スレッドで並列実行するスイートでは `PARALLEL_WORKERS=1` を設定します。`ActiveSupport::Testing::Isolation` を使うテストがあると、収集は失敗します。

Minitest での収集中は SimpleCov を無効にしてください。コレクターは、テストの開始前に通常の行カウントを必要とし、テストが終わるまでカバレッジのセッションが途切れないことを前提にしています。one-shot のカバレッジを使う、カバレッジを途中で停止する、カバレッジを再開始する、のいずれかを行うと収集は無効になります。

### フラグメントをマージする

実行が終わったら、すべてのノードとプロセスのフラグメントを `map.fragment_dir` に集め、`tmp/rails_tia/map.json.gz`（`map.path` のデフォルト）にマージします。

```bash
bundle exec rails-tia map merge
```

各フラグメントには、それを書いたワーカーとして、`CI_NODE_INDEX` によるノードと `TEST_ENV_NUMBER` によるプロセスが記録されます。CircleCI で `parallelism` を設定したジョブでは、`CI_NODE_INDEX` がなければ `CIRCLE_NODE_INDEX` がノードになります。parallel_tests が最初のプロセスに使う空の `TEST_ENV_NUMBER` と、未設定の場合は、どちらもプロセス 1 とみなします。フラグメントの名前は、`map-unit-0-2-1f0c9a7e3b5d2486.json.gz` のように、これらの値で始まり、ランダムな文字列で終わります。そのため、別のコンテナのフラグメントどうしが上書きし合うことはありません。パスを変えるには、ワーカーごとに `RAILS_TIA_FRAGMENT_PATH` を設定するか、`map merge` に `--fragments DIR` と `--output PATH` を渡します。異なるコミットで記録されたフラグメントがあるとマージは失敗します。テストが失敗したときにマップに何が記録されるかは、[失敗した実行と中断した実行](#失敗した実行と中断した実行)を参照してください。

並列で収集する場合は、想定するワーカーを `map merge` に指定してください。`--expect-nodes` にはノードをカンマ区切りで渡し、`--expect-processes N` を指定すると各ノードにプロセス 1 から N までを求めます。`--expect-nodes` を省略すると、フラグメントはノードのないプロセスのものである必要があります。`--expect-processes` を省略すると、各ノードのプロセスは 1 つとみなします。

```bash
bundle exec rails-tia map merge --expect-nodes unit-0,unit-1,system-0 --expect-processes 2
```

フラグメントが欠けている場合、想定外のワーカーや重複したワーカーのものがある場合、ワーカーが記録されていない場合、テストファイルを含まない場合、別のコミットや CI の実行のものが混ざっている場合は、マップを書き込まずにマージが失敗します。コミットと実行が環境変数でわかる GitHub Actions、GitLab CI、CircleCI では、すべてのフラグメントがマージするジョブのコミットと実行に一致する必要があります。ワーカーと同じ CI の実行の中でマージしてください。CI の外では、フラグメントどうしが一致していれば十分です。不完全なフラグメントは、そろっているものとして数え、マージ済みのマップを不完全にします。GitLab のマップジョブでは [GitLab 用の確認](gitlab-ci.md#マップジョブ)も行われ、そのフラグメントは拒否されます。

最初のマージの後に `bundle exec rails-tia doctor` を実行すると、設定、テストの検出、マップの鮮度、CI アダプター、静的マッピングを確認できます。stale でないマップに、検出されたテストファイルの一部が含まれていない場合でも、マップの確認は成功し、その件数と最初の 5 つのパスが表示されます。選択にはこれらのファイルが[毎回含まれる](#マップにないテストファイル)ため、`spec_glob` がマップのジョブで実行するテストと合っているか確認してください。

### 失敗した実行と中断した実行

RSpec のマップは、example が失敗しても使えます。失敗した example は、失敗した後の依存関係を記録しません。そのため、マップには失敗したスペックファイルの一覧を残し、`select` は変更内容にかかわらずそれらを選択します。標準エラー出力に最大 5 つのファイル名を表示し、この理由だけで選択した数を `added_failed_spec_count` に記録します。失敗した example を再実行して成功しても、ファイルは一覧から消えません。失敗せずに次のマップが生成されると消えます。失敗をリトライする場合は、リトライのコマンドにこのフォーマッターを付けないでください。

次の場合、マップは不完全なものとして記録され、選択時に全件実行になります。

- `--fail-fast` やシグナルなどで RSpec が途中で終わった。マップを生成するときは `--fail-fast` を使わないでください。
- スペックファイルの読み込みに失敗した。
- `before/after(:context)` か `before/after(:suite)` のフックが失敗した。
- Minitest のテストが失敗した。
- Rubydex がインデックスを構築できないなど、収集そのものに失敗した。

## テストを選択して実行する

`select` は 1 行に 1 つのパスを出力し、該当するテストがなければ何も出力しません。マップがない場合、不完全または stale な場合、または全件実行ルールに一致した場合は、`full_run_token`（RSpec では `spec`、Minitest のプリセットでは `test/`、[packs](#packs) がある場合の RSpec のプリセットでは `__ALL_SPECS__`）を 1 行だけ出力します。次の Bash スクリプトは、空白を含むパスを保ち、空の選択ではテストを実行せず、エラーを呼び出し元に伝えます。

```bash
#!/usr/bin/env bash
set -e
bundle exec rails-tia select > specs.txt
[ -s specs.txt ] || exit 0

specs=()
while IFS= read -r spec; do
  specs+=("$spec")
done < specs.txt
bundle exec rspec "${specs[@]}"
```

Minitest では、最後の行を `bundle exec ruby bin/rails test "${specs[@]}"` にしてください。`full_run_token` を変更する場合は、ランナーが 1 つの引数として受け付ける値にするか、スクリプトの中で扱ってください。改行を含むパスには対応していません。

一時的にスイート全体を実行するには、CI で `RAILS_TIA_FORCE_FULL_RUN` を `1` または `true` に設定します。選択に戻すには `0`、`false`、または空の値にします。それ以外の値はエラーになります。

`select` は概要を標準エラー出力に送り、デフォルトでは `tmp/rails_tia/metrics.json` にメトリクスを書き込みます。出力先を変えるには `--metrics PATH` を、JUnit の実行時間から短縮できる時間を見積もるには `--junit-dir DIR` を使います。各フィールドの定義は[選択メトリクス](reports.md#選択メトリクス)を参照してください。

### packs

`packs/*/spec` があると、RSpec のプリセットはルートと pack の両方のスペックを対象にします。全件実行には `spec` と `packs` の 2 つの引数が必要になるため、プリセットは `__ALL_SPECS__` を出力し、スクリプトの中でこれを置き換えます。

```bash
#!/usr/bin/env bash
set -e
bundle exec rails-tia select > specs.txt
[ -s specs.txt ] || exit 0

specs=()
while IFS= read -r spec; do
  if [ "$spec" = '__ALL_SPECS__' ]; then
    specs+=(spec packs)
  else
    specs+=("$spec")
  fi
done < specs.txt
bundle exec rspec --pattern '**/*_spec.rb' "${specs[@]}"
```

マップを生成するときも、同じディレクトリを渡します。

```bash
bundle exec ruby -rbundler/setup -rrails_tia/boot -S rspec \
  --require rails_tia/formatter --format RailsTia::Formatter \
  --pattern '**/*_spec.rb' spec packs
```

`spec_helper.rb` や `rails_helper.rb` で `config.pattern` を設定している場合は、`--pattern` を外さないでください。`.rspec` がそのヘルパーを読み込んでいると、RSpec はファイルを探す前にそのパターンを適用するため、パスを 1 つ渡しただけでもスイート全体を実行することがあります。コマンドラインのオプションはこの設定より優先されます。

プリセットが対象にするのは、`packs/` の直下にある pack です。`packs/shop/cart` のような深い階層の pack がある場合、`init` は `spec_glob` に一致しないスペックを一覧で表示するので、設定を自分で広げてください。`spec_glob` を広げるだけでは足りません。全件実行とマップの収集も `packs` を対象にしないと、それらのスペックが漏れます。次の例は、1 階層深い pack を加えるものです。単独の値は設定し直し、リストの項目は生成されたものに追加します。その pack で使っている慣例がほかにもあれば、生成されたルールにならって加えてください。

```yaml
spec_glob: '{spec,packs/*/spec,packs/*/*/spec}/**/*_spec.rb'
full_run_token: '__ALL_SPECS__'

rails:
  app_dirs:
    - packs/{*,*/*}/app
    - packs/{*,*/*}/lib

full_run:
  paths:
    - packs/*/*/config/**/*
    - packs/*/*/spec/{support,factories,fixtures}/**/*

static_mapping:
  - source: 'packs/([^/]+/[^/]+)/app/(.+)\.rb'
    test: 'packs/%s/spec/%s_spec.rb'
  - source: 'packs/([^/]+/[^/]+)/lib/(.+)\.rb'
    test: 'packs/%s/spec/lib/%s_spec.rb'
```

定数の追跡は、深い階層の pack のサポートファイルをインデックスしません。その `spec/support` は、全件実行パスに含めたままにしてください。

packs-rails の RSpec 連携を使う場合など、`rspec spec` でスイート全体を実行できるプロジェクトでは、`full_run_token` を `spec` に戻し、この節の前にあるスクリプトを使えます。

### ローカルの Git と変更ファイルの指定

GitLab 以外では、アダプターの自動選択は Git を使います。Git アダプターはマップを取得できないため、ローカルでマップを生成するか、マージ済みのマップを `map.path` にコピーしてください。デフォルトでは `origin/master...HEAD` を比較します。`origin/main` など別の基点を使うには `RAILS_TIA_DIFF_BASE` を設定します。共通の祖先を含むだけの履歴を取得しておいてください。

プロジェクトルートからの相対パスを自分で渡すには、改行区切りのファイルを渡すか、標準入力を使う場合は `-` を指定します。

```bash
bundle exec rails-tia select --changed-files-from changed-files.txt
```

`--base REV` を使うと、コミットとチェックアウトを直接比較します（`git diff REV HEAD`）。タグや `HEAD~3` など、ローカルのどのリビジョンでも使えます。完全な SHA がローカルにない場合、rails_tia は shallow clone を保ったまま `origin` から取得します。この比較には共通の祖先は必要ありません。1 回の実行では `--base` と `--changed-files-from` のどちらか一方を使ってください。

アプリケーションがリポジトリのサブディレクトリにある場合、`--base` と GitLab アダプターは差分をプロジェクトルート（作業ディレクトリまたは `--root`）の中に限定し、そこからの相対パスを返します。GitHub Actions アダプターと CircleCI アダプターは、プロジェクトルートの外の変更も、リポジトリの最上位からのパスで返します。

### マップにないテストファイル

`spec_glob` に一致するテストファイルがマップにない場合、その依存関係はわかりません。そのため `select` は、変更内容にかかわらずそのファイルを選択します。標準エラー出力に最大 5 つのファイル名を表示し、その数を `added_unmapped_spec_count` として記録します。README の編集のように、ほかのテストに影響しない変更では、これらのファイルだけを選択します。

マップを生成した後に追加されたテストのように、少数のファイルがマップにないのは問題ありません。同じファイルが毎回選択される場合は、マップのジョブで記録されない理由を調べてください。

- 別のジョブで実行している場合は、`spec_glob` を、この選択で対象にするテストに絞ります。
- マップのジョブから誤って漏れている場合は、そのコマンドに加えます。
- タグや名前ですべての example が除外されている場合や、ファイルに example がない場合は、実行しても時間はほとんどかかりません。

手元の環境などでスイートの一部だけから収集したマップを使うと、残りのテストがすべて選択されます。マップにないファイルを、静的マッピングかファイル自体の変更によってのみ選択するには、`select_unmapped_specs: false` を設定します。その場合、省いたファイルの失敗は全件実行でしか見つかりません。

## CI との連携

GitLab では `merge_request_event`、GitHub Actions では `pull_request` のとき、CircleCI では[プルリクエストのあるブランチ](circleci.md#スペックを選択するパイプライン)でテストを選択します。それ以外ではスイート全体を実行します。Git アダプター、`--changed-files-from`、`--base` はイベントに関係なくテストを選択します。マップの公開と取得については、使っている CI サービスのガイドを参照してください。

- [GitLab CI](gitlab-ci.md)
- [GitHub Actions](github-actions.md)
- [CircleCI](circleci.md)

## 追跡の仕組みと制限

- **Ruby のコード。** 行カバレッジによって、テストとそのテストが実行したコードを結び付けます。定数の追跡では、`Config::LIMIT` を読むメソッドのように実行されたコードと、その定数の定義も結び付けます。再オープンしたクラスや実行されなかったコードには、静的なルールが必要になることがあります。
- **事前に読み込まれたクラス。** ActiveRecord のイベントからモデルの定義を特定します。CRuby では、オブジェクトの生成からそのクラスを特定することもできます。たとえば宣言的なバリデーションを持つフォームです。RSpec では、名前のある `described_class` とその祖先を追跡します。
- **ビュー。** ActionView が描画したテンプレート、パーシャル、レイアウトを追跡します。キャッシュがあると、ネストした描画が見えなくなることがあります。収集中はキャッシュを無効にするか、そのビューを静的マッピングや全件実行パスでカバーしてください。新しいテンプレートや描画されないテンプレートにもルールが必要です。
- **サービスとデータファイル。** 外部の依存先に影響するプロジェクト内のファイルは `full_run.paths` に追加してください。

Rails の追跡は、Rails が読み込まれると自動的に始まります。個別の設定やコレクターの制限については、[依存関係の追跡の設定](configuration.md#依存関係の追跡)を参照してください。

## AI エージェント用スキル

この gem には、テストの選択、マップの収集の設定、選択結果の説明を行うための [rails-tia スキル](../../skills/rails-tia/SKILL.md)が含まれています。アプリケーションのルートからインストールします。

```bash
bundle exec rails-tia install-skill
```

インストーラーは、プロジェクトルートにあるファイルからエージェントを判別します。両方に該当する場合や、どちらにも該当しない場合は `--agent` を指定してください。両方のエージェントにインストールするには、次の 2 つのコマンドを実行します。

| エージェント | 判別に使うファイル | インストール先 |
| --- | --- | --- |
| Codex | `AGENTS.md`、`.codex/`、`.agents/` のいずれか | `.agents/skills/rails-tia/` |
| Claude Code | `CLAUDE.md` または `.claude/` | `.claude/skills/rails-tia/` |

```bash
bundle exec rails-tia install-skill --agent codex
bundle exec rails-tia install-skill --agent claude-code
```

gem を更新したら、インストーラーを再実行してください。`SKILL.md` の内容が異なる場合は、ローカルでの変更を確認してから `--force` で置き換えてください。内容が同じなら更新は不要です。インストーラーはプロジェクトルート配下のシンボリックリンクを拒否します。

Codex CLI では `$rails-tia コミットしていない変更が影響するテストを実行して` のように入力します。Claude Code では `/rails-tia コミットしていない変更が影響するテストを実行して` のように入力します。
