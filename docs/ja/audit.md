# テスト選択の監査

[選択されたテストのパス](usage.md#テストを選択して実行する)を `specs.txt` に保存し、同じコミットでスイート全体を実行します。その JUnit の結果を保存した予測と比較すると、選択で見逃した失敗を見つけられます。

```bash
bundle exec rails-tia audit --predicted specs.txt --junit tmp/junit
```

失敗したジョブも含め、すべてのシャードの XML を新しいディレクトリに集めてください。失敗した各 testcase には、プロジェクトルートからの相対パスの `file` 属性が必要です。欠けたシャードを検出するには、期待する XML ファイルごとに、そのディレクトリからの相対パスで `--expect-junit FILE` を 1 回ずつ渡します。見逃した失敗や不正な入力があると、audit は終了ステータス 1 で終了します。

スイート全体を実行するマージリクエストも監査に使えます。使えるマップがあれば、設定したルールで全件実行になった場合や、`RAILS_TIA_FORCE_FULL_RUN=1` で全件実行を強制した場合でも、rails_tia は選択するはずのテストを予測します。この予測を保存するには、`select` を実行する前に `RAILS_TIA_REPORT_DIR` を設定します。[選択レポート](reports.md#実行履歴)を、`--against prediction` と全件実行の JUnit の結果とともに `audit` に渡してください。

## 失敗した全件実行を監査する

デフォルトブランチでの失敗を監査するには、前回の全件実行の SHA と JUnit の XML を用意します。次の glob が 1 つの選択レポートだけに一致するよう、新しいレポート用ディレクトリを使ってください。実行と実行の間の変更で全件実行ルールに一致することがあるため、失敗は予測と比較します。

```bash
export RAILS_TIA_REPORT_DIR=tmp/rails_tia/reports
bundle exec rails-tia select --base "$PREVIOUS_FULL_RUN_SHA" > /dev/null
bundle exec rails-tia audit --selection-report tmp/rails_tia/reports/select-*.json --against prediction \
  --junit tmp/junit --baseline-junit tmp/previous-junit --ignore .rails_tia_flaky
```

- `--baseline-junit DIR` は、予測になかったファイルのうち、失敗したすべての testcase がベースラインでも失敗していたものだけを除外します。testcase は `classname` と `name` で照合します。新しい失敗、名前が変わった失敗、名前のない失敗は見逃しとして数えます。どちらの XML のディレクトリも再帰的に探索します。ベースラインの XML が不正な場合や、両方の入力に同じファイル（リンクを含む）がある場合、監査は無効になります。`--expect-junit` は現在の実行にだけ適用されます。
- `--ignore FILE` は、既知の不安定なテストを除外します。1 行に 1 つ、プロジェクトルートからの相対パスか glob を、`full_run.paths` と同じ構文で書きます。空行と `#` で始まる行は無視されます。ファイルを追加するには、このオプションを繰り返します。

概要には除外したテストファイルの数が表示され、[監査レポート](reports.md#実行履歴)には見逃した失敗とは別にそれらが記載されます。

基点には `HEAD` の祖先を選んでください。分岐した基点を使うと差分が広がり、見逃しが隠れることがあります。変更前にわかっていた依存関係を反映するよう、基点のコミットかそれより前のマップを使ってください。[GitLab CI](gitlab-ci.md#失敗した全件実行の監査) では、どのパイプラインのマップが使われたかを確認してください。

マップの経過日数は監査の時点で測ります。マップが `map.max_age_days` を超えていると、監査する予測がありません。より古い基点を使う場合は、上限を長くした設定を `--config` で `map fetch` と `select` の両方に渡してください。
