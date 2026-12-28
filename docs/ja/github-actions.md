# GitHub Actions

ターゲットブランチへの push で依存関係マップを公開します。各プルリクエストは、差分の基点のマップを取得します。なければ、基点に近いコミットのマップを使います。アプリケーションの `.rails_tia.yml` でアダプターを有効にしてください。

```yaml
ci:
  adapter: github_actions
  github_actions:
    map_workflow: rspec.yml
    map_event: push
    map_artifact_name: rails-tia-map
```

## RSpec のワークフロー

次の内容を `.github/workflows/rspec.yml` として保存します。`main` はターゲットブランチに置き換えてください。この例では、アプリケーションの `.ruby-version`、デフォルトのマップのパス、RSpec のプリセットを使います。スイートに必要なデータベースやサービスの準備も加えてください。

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

プルリクエストのデフォルトのチェックアウトでは、マージコミットの親を取得するために `fetch-depth: 2` が必要です。プルリクエストの head を直接チェックアウトする場合は、Git がマージベースを見つけられるよう `fetch-depth: 0` を使ってください。

`labeled` と `unlabeled` のイベントで、全件実行用のラベルの変更を反映します。タイトルのトークンを変更した後に選択をやり直すには `edited` を追加してください。このイベントは本文やベースブランチの編集でも発生します。

packs の中にもスペックがある場合は、これらのステップで[packs の節](usage.md#packs)にある収集のコマンドと選択のスクリプトを使ってください。

Minitest では、RSpec での収集のステップを [Minitest のコマンド](usage.md#minitest)に置き換え、選択されたパスを `bundle exec ruby bin/rails test "${specs[@]}"` で実行します。

スケジュールでマップを生成するには `map_event: schedule` を設定してください。

アプリケーションがリポジトリのサブディレクトリにある場合、`select` はそのディレクトリからの相対パスを使います。外側の変更にはリポジトリの最上位からのパスを使うため、`.github/workflows/**/*` のような全件実行パスは、リポジトリのワークフローに一致します。

## プルリクエストが使うマップ

`map fetch` は、ターゲットブランチで `map_event` によって始まった `map_workflow` の最新 100 件の実行を調べます。基点のコミットのマップを優先し、なければ、実行の開始が基点のコミットの日時に最も近いマップを使います。実行が完了や成功をしている必要はないため、アーティファクトがアップロードされれば、プルリクエストはすぐにそのマップを使えます。使った実行とコミットは標準エラー出力に表示します。

別のコミットのマップを使う場合、`select` はそのコミットと基点の間で違いのあるファイルも対象にします。

- それらのファイルにも[全件実行ルール](configuration.md#全件実行ルール)を適用します。
- マップの後にベースブランチでファイルが追加されていれば、スイート全体を実行します。そのファイルをどのスペックが使うかは、マップからはわからないためです。名前を変えたファイルも追加として扱い、プロジェクトの外のファイルも含みます。スペックと、[`unrelated_paths`](configuration.md#テストのない変更ファイル) に一致するファイルは対象外です。`docs/**/*` や別のアプリケーションなど、テストが使わない場所を指定してください。
- 読み込むクラスを並べた YAML のように、スペックがデータとして読むファイルがベースブランチで変わると、それによって依存先が増えたスペックを見逃すことがあります。カバレッジは、このような読み込みを記録しません。そのファイルに[静的マッピング](configuration.md#静的マッピング)か全件実行パスを設定してください。どちらも、プルリクエスト自身がそのファイルを変える場合にも必要な設定です。
- `--changed-files-from` と `--base` では、この比較を行いません。

どのマップも、存在しない、期限切れ、不完全、stale のいずれかであれば、スイート全体を実行します。認証エラー、その他の API のエラー、不正なマップがあると、取得のステップは失敗します。理由は[設計判断](design.md#スペックの選択と全件実行へのフォールバック)を参照してください。

ワークフローを作るときは、次の点に注意してください。

- マップは、`map merge` が成功した後にだけアップロードしてください。このガイドの例では、スイートの成功も条件になっています。テストが失敗した実行のマップも使う場合は、[後述の設定](#テストが失敗してもマップを公開する)を参照してください。アップロードのステップに `if: always()` を付けないでください。
- アーティファクト名は、このマップだけに使ってください。`map fetch` が調べるのは、リポジトリにあるその名前の最新 100 件のアーティファクトです。プルリクエストも同じ名前を使うと、マップが 100 件から漏れてしまいます。
- `map fetch` と `select` は同じチェックアウトで実行してください。`map fetch` は、マップのコミットを `GITHUB_TOKEN` を使って Git で取得します。これには `contents: read` と Git 2.31 以降が必要です。別のチェックアウトでは `select` が `origin` から取得するため、非公開リポジトリではそこに Git の認証情報が必要です。
- 選択したスペックを並列のジョブに分ける場合は、1 つのジョブで両方のコマンドを実行し、その出力をほかのジョブに渡してください。ジョブごとにマップを取得すると、別々のコミットのマップが使われ、異なる選択結果を分割してしまうことがあります。

## マトリックスでマップを収集する

`jobs` の下で、`map` を次の 2 つのジョブに置き換えます。各ワーカーは、`spec/**/*_spec.rb` のうち担当分に対して RSpec のプロセスを 1 つ実行します。スイートで別のパターンを使っている場合は、分割の処理を合わせてください。packs では、`files` に `packs/*/spec/**/*_spec.rb` を加え、RSpec に `--pattern '**/*_spec.rb'` を渡します。マージのジョブがすべてのフラグメントを受け取り、欠けていないことを確認できるよう、シャードごとに `CI_NODE_INDEX` とアーティファクト名を変えてください。[アーティファクトの受け渡しの例](https://github.com/actions/download-artifact/blob/v4/README.md#download-multiple-filtered-artifacts-to-the-same-directory)を参照してください。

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

マージのジョブは、すべてのシャードが成功した後に実行されます。`--expect-nodes` にはマトリックスのすべての `CI_NODE_INDEX` を並べる必要があるため、シャードを変えたら更新してください。parallel_tests などで 1 つのシャードに複数のプロセスを実行する場合は、プロセスごとに異なる `TEST_ENV_NUMBER` を設定し、プロセスの数を `--expect-processes` に渡してください。フラグメントの名前にはランダムな文字列が含まれるため、別のシャードのプロセスとは `TEST_ENV_NUMBER` が同じでもかまいません。複数のマトリックスからフラグメントを集める場合は、`unit-0` と `system-0` のようにノードの値を分け、分割の処理で数値のインデックスが必要なら別の変数で管理してください。設定した `map_artifact_name` を使い、マージ済みのマップを 1 つだけ含むのは、最後のアーティファクトだけです。

## テストが失敗してもマップを公開する

一部の example が失敗しただけなら、マップは使えます。[失敗したスペックファイルは毎回選択される](usage.md#失敗した実行と中断した実行)ためです。上の例では、テストが失敗するとアップロードの前にジョブが止まり、プルリクエストは近いコミットのマップを使います。失敗したときもマップを公開するには、`map` ジョブの収集とアップロードのステップを次のように置き換えます。ジョブが失敗になる点は変わりません。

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

マトリックスを使う場合は、代わりに次のように変更します。

- `map-shard` に `strategy.fail-fast: false` を設定します。デフォルトでは、シャードが 1 つ失敗すると GitHub がほかのシャードをキャンセルするため、そのフラグメントが欠けてしまいます。
- `map-shard` のアップロードのステップに `if: ${{ !cancelled() }}` を付けます。
- `map-merge` ジョブに `if: ${{ !cancelled() && github.event_name == 'push' }}` を付けます。

フラグメントを書く前に異常終了したシャードがあれば、これまでどおり `--expect-nodes` によってマージが失敗します。
