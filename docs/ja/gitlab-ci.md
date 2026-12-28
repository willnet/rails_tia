# GitLab CI

ターゲットブランチでスイート全体を実行するパイプラインから、依存関係マップを公開します。マージリクエストのジョブは、テストを選択する前にそのマップを取得します。アプリケーションの `.rails_tia.yml` でマップのジョブを設定してください。

```yaml
ci:
  adapter: gitlab
  gitlab:
    map_ref: main  # デフォルトは master
    map_pipeline_source: [push, schedule]  # ソース 1 つ、またはソースのリスト
    map_job_name: rspec-map
    map_artifact_path: tmp/rails_tia/node-map.json.gz
```

## 要件

アダプターには GitLab 18.3 以降が必要です。ジョブの `CI_JOB_TOKEN` で認証するため、アクセストークンは不要です。プロジェクトが[きめ細かな権限](https://docs.gitlab.com/ci/jobs/fine_grained_permissions/)でジョブトークンを制限している場合は、`READ_PIPELINES` と `READ_JOBS` を許可してください。`RAILS_TIA_GITLAB_TOKEN` は読み込まれなくなりました。

フォークで実行されるマージリクエストのパイプラインには対応していません。フォークのジョブトークンでは、親プロジェクトのマップのパイプラインを読み取れないためです。親プロジェクトで実行してください。

## マップジョブ

カバレッジを有効にしてスイート全体を実行し、ジョブ内のプロセスのフラグメントを 1 つのファイルにマージして、`map_artifact_path` に設定したパスで公開します。1 つのジョブでも、`rspec-map 1/4` のような番号付きの並列ジョブでもかまいません。

```yaml
rspec-map:
  parallel: 4
  script:
    # 既存の分割方法で、このノードの担当分を実行する
    - bundle exec ruby -rbundler/setup -rrails_tia/boot -S rspec --require rails_tia/formatter --format RailsTia::Formatter ...
    - bundle exec rails-tia map merge --output tmp/rails_tia/node-map.json.gz
  artifacts:
    paths:
      - tmp/rails_tia/node-map.json.gz
      # ログやカバレッジなどのレポートも同じアーティファクトに含められる
```

`map merge` は、ノードのマップを書き込む前にすべてのフラグメントを検証します。各フラグメントは、不完全でなく、テストファイルを 1 つ以上含み、`map.max_age_days` より古くなく、`CI_COMMIT_SHA` と一致する必要があります。空のフラグメントを書いたワーカーが 1 つでもあると、他のワーカーがテストを記録していてもマージは失敗します。parallel_tests などで 1 つのノードに複数のプロセスを実行する場合は、プロセスの数を `--expect-processes` に渡してください。フラグメントを書かなかったプロセスがあってもマージが失敗するようになります。番号付きの並列ジョブでは GitLab が `CI_NODE_INDEX` を設定するため、`--expect-nodes "$CI_NODE_INDEX"` も渡してください。確認の内容は[フラグメントのマージ](usage.md#フラグメントをマージする)を参照してください。

`.json` または `.json.gz` の固定のパスなら、GitLab はノードごとに 1 つのファイルを配信できます。ディレクトリや glob（デフォルトの `tmp/rails_tia/fragments` を含む）の場合、取得時に各ノードのアーカイブをダウンロードし、一致するフラグメントをすべて読み込みます。

### マージ専用のジョブ

1 つのジョブですべてのフラグメントをマージするには、各ノードのフラグメントを異なるファイル名でアップロードします。マージのジョブに `needs: [rspec-map]` を指定し、`bundle exec rails-tia map merge` を実行して `tmp/rails_tia/map.json.gz` を公開します。`map_job_name` にはこのジョブを、`map_artifact_path` には公開したファイルを設定してください。[マトリックスの例](github-actions.md#マトリックスでマップを収集する)を参照してください。

`map fetch` から見えるのはマージのジョブだけなので、すべてのノードのフラグメントが届いたかどうかは確認できません。`parallel: 4` なら `--expect-nodes 1,2,3,4` のように、すべてのノードを `--expect-nodes` に並べてください。あるノードのフラグメントが欠けたマップを公開する代わりに、マージが失敗します。失敗したノードの後に実行されないよう、マージのジョブはデフォルトの `when: on_success` のままにしてください。

## マージリクエストのジョブ

アダプターが個別のテストを選択するのは `merge_request_event` のパイプラインだけです。それ以外のパイプラインでは、`--changed-files-from` や `--base` を渡さない限りスイート全体を実行します。`select` の前に `bundle exec rails-tia map fetch` を実行し、失敗したらジョブを止めてください。

`select` は、`CI_MERGE_REQUEST_LABELS` からラベルを、`CI_MERGE_REQUEST_TITLE` と `CI_COMMIT_MESSAGE` からトークンを読み取ります。GitLab は、マージリクエストを作成したときやコミットを push したときにマージリクエストのパイプラインを開始します。ラベルやタイトルを編集した後は、マージリクエストの **Pipelines** タブで **Run pipeline** を選ぶか、コミットを push して変更を反映してください。

ジョブトークンではマージリクエストの差分を読み取れないため、`select` は変更されたファイルを Git から取得します。ジョブのイメージには `git` が必要で、リポジトリがチェックアウトされている必要があるため、`GIT_STRATEGY: none` や `empty` は使わないでください。チェックアウトの所有者とは別のユーザーでジョブを実行する場合は、ビルドディレクトリを Git の `safe.directory` に追加してください。

`select` は、`CI_COMMIT_SHA` を、`CI_MERGE_REQUEST_PIPELINE_BASE_SHA`、`CI_MERGE_REQUEST_TARGET_BRANCH_SHA`、`CI_MERGE_REQUEST_DIFF_BASE_SHA` のうち最初に値が設定されているものと比較します。マージ結果パイプラインでは、これにより、他のマージリクエストがターゲットブランチにマージした変更が除かれます。基点のコミットがローカルにない場合、`select` は `origin` から取得します。shallow clone（`GIT_DEPTH`）では、そのコミットだけを取得し、shallow のまま保ちます。名前の変更は変更前と変更後の両方のパスの変更として数え、削除されたパスも含めます。

## `map fetch` がパイプラインを選ぶ仕組み

取得では、設定した ref とソースに一致する最新の `map_pipeline_candidates` 個（デフォルトは 10）のパイプラインを確認します。マップジョブがすべて成功し、マップの検証に通った最初のパイプラインを使います。そのパイプラインが後で失敗したりキャンセルされたりしていてもかまいません。選択時には、マップの取得元のパイプライン ID を[選択メトリクス](reports.md#選択メトリクス)の `map_run_id` に記録します。

次のいずれかに当てはまる候補は飛ばし、その理由を標準エラー出力に表示します。

- マップジョブがない、完了していない、またはすべてが成功していない
- アーティファクトの期限が切れている、または設定したファイルを含んでいない
- `map.max_age_days` より前に終了したジョブがある
- マップが空、壊れている、不完全、stale、または別のコミットのものである

使える候補がない場合、`map fetch` はローカルのマップを削除して成功します。そのため、選択時には `reason_code` が `missing_map` の全件実行になります。設定ミスなどでマップがいつまでも使えない状態に気付けるよう、[実行履歴](reports.md#実行履歴)でこの理由を追跡してください。

認証の失敗、パイプラインやジョブの一覧取得のエラー、HTTP 404 と 410 以外のアーティファクトのダウンロードエラー、通信エラーでは、取得は失敗し、既存のマップは残ります。GitLab がジョブトークンを拒否した場合、エラーメッセージに必要な GitLab のバージョンと権限が表示されます。

## 失敗した全件実行の監査

マップのパイプラインで[失敗した全件実行を監査する](audit.md#失敗した全件実行を監査する)には、`when: on_failure` の監査用ジョブを使います。前回の全件実行の SHA と JUnit の XML を用意し、`map fetch`、`select --base`、`audit` を実行してください。

取得時の出力でパイプライン ID を確認してください。マップジョブが失敗したパイプラインは対象外になりますが、他のジョブが失敗していてもマップジョブが成功していれば、現在のコミットのマップが使われることがあります。監査を実行するまでに、より新しいパイプラインが条件を満たすこともあります。比較には、基点のコミットかそれより前のマップを使ってください。
