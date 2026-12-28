# CircleCI

ターゲットブランチへの push で、依存関係マップを CircleCI のキャッシュに保存します。各プルリクエストは、分岐元のコミットのマップを復元します。なければ、最も新しいマップを使います。API トークンは要りません。アプリケーションの `.rails_tia.yml` でアダプターを有効にしてください。

```yaml
map:
  path: tmp/rails_tia/cache/map.json.gz

ci:
  adapter: circleci
  circleci:
    base_branch: main
```

`base_branch` には、プルリクエストのターゲットブランチを設定します。CircleCI がキャッシュするのはディレクトリなので、`map.path` でマップ専用のディレクトリを指定します。

このガイドは、GitHub か Bitbucket Cloud と連携したプロジェクトを対象にしています。GitLab と連携したプロジェクトでは、CircleCI がマージリクエストの情報をジョブに渡さないため、`select` は常にスイート全体を実行します。

## RSpec のワークフロー

次の内容を `.circleci/config.yml` として保存します。`main` は、キャッシュのキーに含まれるものも含めてターゲットブランチに置き換え、使っている Ruby のバージョンのイメージを選んでください。この例では RSpec のプリセットを使います。スイートに必要なデータベースやサービスの準備も加えてください。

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

このアダプターは `map fetch` に対応していません。キャッシュがその代わりになります。

`select` には、プルリクエストとターゲットブランチの履歴が必要です。`checkout` のステップは、デフォルトでこの履歴を取得します。orb などで shallow clone を使っていて、プルリクエストの分岐元のコミットを Git が見つけられない場合、ジョブは失敗します。プルリクエストのないブランチではスイート全体を実行するため、このコミットは要りません。`gh-pages` のように、ターゲットブランチと履歴を共有していないこともあります。

`retention` は、古くなって使えないマップを削除します。[`map.max_age_days`](configuration.md#依存関係マップ)（デフォルトは 3）に合わせてください。この設定は、そのジョブが保存するすべてのキャッシュに適用されるため、gem のキャッシュは別のジョブで保存してください。

packs の中にもスペックがある場合は、これらのステップで[packs の節](usage.md#packs)にある収集のコマンドと選択のスクリプトを使ってください。

Minitest では、RSpec での収集のステップを [Minitest のコマンド](usage.md#minitest)に置き換え、選択されたパスを `bundle exec ruby bin/rails test "${specs[@]}"` で実行します。

## スペックを選択するパイプライン

CircleCI が `CIRCLE_PULL_REQUEST` を設定していて、パイプラインのブランチが `base_branch` ではないときに、`select` はスペックを選択します。それ以外のパイプラインではスイート全体を実行します。

- プルリクエストを作る前の push には、まだプルリクエストがありません。このような push での全件実行を避けるには、CircleCI のプロジェクトの設定で、プルリクエストのあるブランチだけをビルドするようにしてください。
- リリース用のブランチなど、`base_branch` から別のブランチへのプルリクエストでは、スイート全体を実行します。
- 別のブランチへのプルリクエストは、[ターゲットを渡さない](#別のブランチへのプルリクエスト)限り、`base_branch` と比べます。

CircleCI は、プルリクエストのラベルとタイトルをジョブに渡しません。`full_run.labels` は機能せず、設定していると `select` が警告を出します。`full_run.tokens` で確認するのは、head のコミットメッセージだけです。スイート全体を実行させるには、そのメッセージにトークンを含めるか、`RAILS_TIA_FORCE_FULL_RUN=1` を設定してください。

### 別のブランチへのプルリクエスト

プルリクエストのターゲットが複数のブランチにわたる場合、`base_branch` と比べると、必要なスペックが選択から漏れることがあります。たとえば、`release` ブランチを切った後に、`main` で `pricing.rb` が変わったとします。`main` から分岐して `feature.rb` を変え、`release` をターゲットにするプルリクエストは、両方の変更を `release` に取り込みます。しかし、選択の対象になるのは `feature.rb` だけです。

ターゲットがわかれば、`select` はこのようなプルリクエストでスイート全体を実行します。CircleCI がターゲットを渡すのは、GitHub のプルリクエストのイベントで始まったパイプラインだけで、push のパイプラインでは渡しません。プルリクエストのイベントを使っているプロジェクトでは、`select` を実行するジョブに次の設定を加えてください。

```yaml
environment:
  RAILS_TIA_PULL_REQUEST_BASE: << pipeline.event.pull_request.base.ref >>
```

ターゲットがわからなければ、`select` はこの違いを検出できません。別のブランチへのプルリクエストでは[スイート全体を実行させる](#スペックを選択するパイプライン)か、マージ後にそのブランチでスイート全体を実行してください。

## プルリクエストが使うマップ

`restore_cache` は、キーを順に試します。1 つ目のキーは、プルリクエストの分岐元のコミットのマップに一致します。2 つ目のキーは、ターゲットブランチの最も新しいマップに一致します。どちらのキーにも一致しない場合と、復元したマップが[不完全](usage.md#失敗した実行と中断した実行)か stale の場合は、スイート全体を実行します。

別のコミットのマップを使う場合、`select` はそのコミットと分岐元のコミットの間で違いのあるファイルも対象にします。

- それらのファイルにも[全件実行ルール](configuration.md#全件実行ルール)を適用します。
- マップの後にターゲットブランチでファイルが追加されていれば、スイート全体を実行します。そのファイルをどのスペックが使うかは、マップからはわからないためです。名前を変えたファイルも追加として扱い、プロジェクトの外のファイルも含みます。スペックと、[`unrelated_paths`](configuration.md#テストのない変更ファイル) に一致するファイルは対象外です。
- 読み込むクラスを並べた YAML のように、スペックがデータとして読むファイルがターゲットブランチで変わると、それによって依存先が増えたスペックを見逃すことがあります。カバレッジは、このような読み込みを記録しません。そのファイルに[静的マッピング](configuration.md#静的マッピング)か全件実行パスを設定してください。

キャッシュを設定するときは、次の点に注意してください。

- マップは、スイートと `map merge` が成功した後にだけ保存してください。このガイドの例はそうなっています。テストが失敗すると、ジョブはマップを保存する前に止まり、プルリクエストは別のコミットのマップを使います。`when: always` を付けるなどして、失敗したジョブのマップを保存しないでください。そのマップは不完全なことがあり、`restore_cache` はそれを飛ばせないためです。
- このキーの接頭辞では、ターゲットブランチからだけキャッシュを保存してください。プルリクエストのマップを保存すると、それがほかのプルリクエストにとって最も新しいマップになってしまいます。
- キーの `{{ epoch }}` は残してください。CircleCI はキャッシュを上書きしないため、これがないと、同じコミットで再び実行してもマップを置き換えられません。
- これまでに保存したマップを使わないようにするには、すべてのキーの `v1` を変えてください。
- フォークからのプルリクエストに注意してください。環境変数をフォークに渡す設定にすると、CircleCI はキャッシュもフォークと共有します。その場合、フォークからのプルリクエストが設定ファイルを変えてマップを保存し、ほかのプルリクエストがそれを使ってしまうおそれがあります。

## 並列のコンテナでマップを収集する

`jobs` の下で、`map` を次の 2 つのジョブに置き換えます。各コンテナは、担当分のスペックに対して RSpec のプロセスを 1 つ実行します。フラグメントは、ワークスペースを通じてマージのジョブに渡します。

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

ワークフローでは、ターゲットブランチで順に実行します。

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

rails_tia は、各フラグメントのノードを、0 から始まる `CIRCLE_NODE_INDEX` から取得します。`--expect-nodes` にはすべてのコンテナを並べる必要があるため、`parallelism` を変えたら更新してください。parallel_tests などで 1 つのコンテナに複数のプロセスを実行する場合は、プロセスの数を `--expect-processes` に渡してください。複数の並列ジョブからフラグメントを集める場合は、`unit-0` や `system-0` のように、コンテナごとに異なる `CI_NODE_INDEX` を設定してください。この値は `CIRCLE_NODE_INDEX` より優先されます。

失敗したジョブからワークフローを再実行した後に、フラグメントの重複でマージが失敗した場合は、ワークフローを最初から再実行してください。

## 選択したスペックを並列のコンテナで実行する

`select` は 1 回だけ実行し、その出力をワークスペースで共有してください。コンテナごとにマップを復元すると、その間に新しいマップが保存された場合に、異なる選択結果を分割してしまうことがあります。`jobs` の下で、`selected` を次の 2 つのジョブに置き換え、ワークフローでは `selected` に `requires` で `select` を指定してください。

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

全件実行のとき、`select` は [`full_run_token`](configuration.md#テストの検出と出力) だけを出力します。RSpec のプリセットでは `spec` です。コンテナの間で分割できるよう、このジョブはそれをすべてのスペックの一覧に置き換えます。担当するスペックがないコンテナは、何も実行せずに成功します。
