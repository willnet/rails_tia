# テスト選択の監査

[選択されたテストのパス](usage.md#テストを選択して実行する)を `specs.txt` に保存し、同じコミットでスイート全体を実行します。その JUnit の結果を保存した予測と比較すると、選択で見逃した失敗を見つけられます。

```bash
bundle exec rails-tia audit --predicted specs.txt --junit tmp/junit
```

失敗したジョブも含め、すべてのシャードの XML を新しいディレクトリに集めてください。失敗した各 testcase には、プロジェクトルートからの相対パスの `file` 属性が必要です。欠けたシャードを検出するには、期待する XML ファイルごとに、そのディレクトリからの相対パスで `--expect-junit FILE` を 1 回ずつ渡します。見逃した失敗や不正な入力があると、audit は終了ステータス 1 で終了します。

`after(:context)` フックや、RSpec がテストファイルを読み込む途中など、testcase の外で起きたエラーがある場合も、監査は無効になります。JUnit の XML にはこうしたエラーの件数しか残らず、どのテストファイルで起きたかがわからないため、予測が見逃している可能性があります。エラーの内容は、テストの出力で確認してください。ほかの結果から見つかった見逃しは、この場合も表示します。

最後まで実行できたテストプロセスの XML だけを使ってください。タイムアウトやクラッシュで RSpec が途中で止まると、フォーマッターは実行中だったテストを成功したものとして書き出し、`audit` では見分けられません。

スイート全体を実行するマージリクエストも監査に使えます。使えるマップがあれば、設定したルールで全件実行になった場合や、`RAILS_TIA_FORCE_FULL_RUN=1` で全件実行を強制した場合でも、rails_tia は選択するはずのテストを予測します。この予測を保存するには、`select` を実行する前に `RAILS_TIA_REPORT_DIR` を設定します。[選択レポート](reports.md#実行履歴)を、`--against prediction` と全件実行の JUnit の結果とともに `audit` に渡してください。

## リトライで成功した失敗に印を付ける

CI で失敗したテストをリトライしている場合は、リトライの JUnit の XML を別のディレクトリに書き出し、そのディレクトリを `--retry-junit` に渡します。

```bash
bundle exec rspec --only-failures --format RspecJunitFormatter --out tmp/junit-retry/rspec.xml
bundle exec rails-tia audit --predicted specs.txt --junit tmp/junit --retry-junit tmp/junit-retry
```

`--only-failures` には、RSpec の `example_status_persistence_file_path` の設定が必要です。以前の実行の XML が残らないよう、空のディレクトリに書き出してください。全件実行と同じく、タイムアウトやクラッシュで途中で止まったリトライの XML は渡さないでください。

```text
[rails_tia] Prediction missed 2 failing specs, 1 of which passed on retry:
  - spec/models/order_spec.rb
  - spec/system/checkout_spec.rb (passed on retry)
```

リトライで成功したファイルも、見逃しとして数えます。変更そのものがテストを不安定にすることもあるためです。そのため、audit は終了ステータス 1 で終了します。`--fail-on unresolved` を指定すると、終了ステータス 1 になるのは、リトライで成功しなかった見逃しがある場合と、入力が不正な場合だけになります。

テストファイルに印が付くのは、全件実行で失敗したすべての testcase がリトライで成功し、そのファイルのほかの testcase もリトライで失敗していない場合だけです。testcase は `file`、`classname`、`name` で照合します。次の testcase は成功とみなしません。

- リトライでスキップされたか、実行されなかった testcase
- 名前のない testcase と、どちらかの実行で同じファイルのほかの testcase と名前が重なる testcase。複数回のリトライに現れる testcase もこれに当たります。
- `it { is_expected.to be_valid }` のような 1 行の例のうち、subject や `before` フックなど、最後の expectation より前で失敗したもの。成功したときに RSpec が別の名前を付けるためです。

リトライするものがなかった場合でも、`--retry-junit` は常に渡せます。ディレクトリに XML ファイルがない場合や、testcase の外で起きたエラーを報告している XML ファイルが 1 つでもある場合は、どの見逃しにも印を付けず、そのことを表示します。読めない XML ファイルや、`--junit` か `--baseline-junit` にも含まれるファイルがあると、監査は無効になります。

## 失敗した全件実行を監査する

デフォルトブランチでの失敗を監査するには、前回の全件実行の SHA と JUnit の XML を用意します。次の glob が 1 つの選択レポートだけに一致するよう、新しいレポート用ディレクトリを使ってください。実行と実行の間の変更で全件実行ルールに一致することがあるため、失敗は予測と比較します。

```bash
export RAILS_TIA_REPORT_DIR=tmp/rails_tia/reports
bundle exec rails-tia select --base "$PREVIOUS_FULL_RUN_SHA" > /dev/null
bundle exec rails-tia audit --selection-report tmp/rails_tia/reports/select-*.json --against prediction \
  --junit tmp/junit --baseline-junit tmp/previous-junit --ignore .rails_tia_flaky
```

- `--baseline-junit DIR` は、予測になかったファイルのうち、失敗したすべての testcase がベースラインでも失敗していたものだけを除外します。testcase は `classname` と `name` で照合します。新しい失敗、名前が変わった失敗、名前のない失敗は見逃しとして数えます。どちらの XML のディレクトリも再帰的に探索します。ベースラインの XML が不正な場合や、両方の入力に同じファイル（リンクを含む）がある場合、監査は無効になります。ベースラインの testcase の外で起きたエラーでは、無効になりません。`--expect-junit` は現在の実行にだけ適用されます。
- `--ignore FILE` は、既知の不安定なテストを除外します。1 行に 1 つ、プロジェクトルートからの相対パスか glob を、`full_run.paths` と同じ構文で書きます。空行と `#` で始まる行は無視されます。ファイルを追加するには、このオプションを繰り返します。

概要には除外したテストファイルの数が表示され、[監査レポート](reports.md#実行履歴)には見逃した失敗とは別にそれらが記載されます。

基点には `HEAD` の祖先を選んでください。分岐した基点を使うと差分が広がり、見逃しが隠れることがあります。変更前にわかっていた依存関係を反映するよう、基点のコミットかそれより前のマップを使ってください。[GitLab CI](gitlab-ci.md#失敗した全件実行の監査) では、どのパイプラインのマップが使われたかを確認してください。

マップの経過日数は監査の時点で測ります。マップが `map.max_age_days` を超えていると、監査する予測がありません。より古い基点を使う場合は、上限を長くした設定を `--config` で `map fetch` と `select` の両方に渡してください。
