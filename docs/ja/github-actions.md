# GitHub Actions

ターゲットブランチへの push で依存関係マップを公開します。各プルリクエストは、差分の基点に対応するマップを取得します。アプリケーションの `.rails_tia.yml` でアダプターを有効にしてください。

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

基点に一致する成功した実行がない場合や、マップがない、期限切れ、stale な場合は、スイート全体を実行します。認証エラー、その他の API のエラー、不正なマップがあると、取得のステップは失敗します。スケジュールでマップを生成するには `map_event: schedule` を設定してください。その場合も、基点と完全に一致する必要があります。

`map fetch` を使わずに別のコミットのマップを用意した場合、`select` はそのコミットと基点の間で違いのあるファイルも対象にします。マップのコミットが clone になければ `origin` から取得するため、非公開リポジトリではそのステップに Git の認証情報が必要です。このようなマップでは、2 つのコミットの間に追加されたファイルに依存するテストを見逃すことがあります。[設計判断](design.md#スペックの選択と全件実行へのフォールバック)を参照してください。

アプリケーションがリポジトリのサブディレクトリにある場合、`select` はそのディレクトリからの相対パスを使います。外側の変更にはリポジトリの最上位からのパスを使うため、`.github/workflows/**/*` のような全件実行パスは、リポジトリのワークフローに一致します。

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
