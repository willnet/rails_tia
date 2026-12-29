# メトリクスと実行履歴

## 選択メトリクス

`map.path` にマップがない場合、4 つの `map_*` フィールドはすべて `null` になります。

| フィールド | 意味 |
| --- | --- |
| `full_run` | `select` が `full_run_token` を出力したかどうか。 |
| `reason` | スイート全体を実行する理由。テストを選択した場合は `null`。 |
| `reason_code` | 全件実行では `not_merge_request`、`missing_map`、`incomplete_map`、`stale_map`、`label`、`title`、`commit_message`、`changed_file_limit`、`path`、`added_since_map`、`forced` のいずれか。それ以外は `null`。 |
| `own_reason_code` | `RAILS_TIA_FORCE_FULL_RUN` を無視し、マージリクエストやプルリクエスト自身の変更だけで判定した場合の `reason_code`。その変更だけで一致するルールがなければ `null`。`reason_code` が `path` か `changed_file_limit` で、この値が `null` なら、マップのコミットと基点のコミットの間の変更がなければ、そのルールには一致しませんでした。`added_since_map` はその間の変更だけで決まるため、この値になることはありません。 |
| `changed_file_count` | 変更ファイルの数。`changed_file_since_map_count` に数えるファイルは含みません。 |
| `changed_file_since_map_count` | 上のほかに、マップのコミットと基点のコミットの間で違いのあるファイルの数。選択と全件実行ルールの対象になります。2 つのコミットを比べなかった場合は `null`。比べるのは GitHub Actions、GitLab、CircleCI のアダプターだけで、コミットが記録された使えるマップがある場合に限ります。全件実行で比較に失敗した場合も `null`。 |
| `unmatched_file_count` | 予測でテストが見つからなかった変更ファイルの数。予測がない場合は `null`。[テストのない変更ファイル](configuration.md#テストのない変更ファイル)を参照してください。 |
| `selected_spec_count` | 実行されるテストファイルの数。全件実行では、検出されたすべてのテストファイルを数えます。 |
| `total_spec_count` | `spec_glob` に一致するテストファイルの数。 |
| `unmapped_spec_count` | `spec_glob` に一致するテストファイルのうち、変更されたテストファイルを除いて、マップに含まれていないものの数。マップがない場合や空の場合は `null`。 |
| `added_unmapped_spec_count` | マップにないという理由だけで予測に含めたテストファイルの数。予測がない場合は `null`。`select_unmapped_specs` が `false` の場合は `0`。 |
| `added_failed_spec_count` | [マップの生成時に失敗した](usage.md#失敗した実行と中断した実行)という理由だけで予測に含めたテストファイルの数。予測がない場合は `null`。 |
| `spec_ratio` | `selected_spec_count` を `total_spec_count` で割った値。 |
| `map_id` | 圧縮前のマップの JSON の SHA-256 ダイジェスト。[実行履歴](#実行履歴)では、マージ済みのマップをこの ID で保存します。 |
| `map_commit_sha` | マップの生成に使ったコミット。生成時に CI の外だった場合は `null`。 |
| `map_generated_at` | フラグメントの生成時刻のうち最も古いもの。わからない場合は `null`。 |
| `map_run_id` | マップを生成した CI の実行（`GITHUB_RUN_ID`、`CI_PIPELINE_ID`、`CIRCLE_PIPELINE_ID` のいずれか）。すべてのフラグメントが同じ実行を示している場合以外は `null`。 |
| `estimated_seconds`、`total_estimated_seconds`、`time_ratio` | JUnit に基づく、実行されるテストの所要時間、すべてのテストの所要時間、その比率。`--junit-dir` を指定した場合だけ含まれます。 |

## 実行履歴

`RAILS_TIA_REPORT_DIR`（たとえば `tmp/rails_tia/reports`）を設定すると、マップの生成にかかった時間、マージの統計、選択の理由、監査の結果を JSON で記録します。ジョブごとに、`map.fragment_dir` の外にある新しいディレクトリを使い、テストが失敗した場合も CI のアーティファクトとして保存するか、非公開のストレージにアップロードしてください。マージ時には、マップも `maps/<map_id>.json.gz` に保存されます。

テスト対象のコミットの `select-<report_id>.json` ファイルを `--selection-report` に渡します。この例では、ジョブのレポート用ディレクトリに選択レポートがちょうど 1 つあることを前提にしています。

```bash
bundle exec rails-tia audit --selection-report tmp/rails_tia/reports/select-*.json --junit tmp/junit --against prediction
```

選択レポートには、[選択メトリクス](#選択メトリクス)と次のフィールドが含まれます。

| フィールド | 意味 |
| --- | --- |
| `selected_specs` | 実行されるテストファイル。全件実行では、検出されたすべてのテストファイルを列挙します。 |
| `changed_files` | `changed_file_count` に数えたファイル。 |
| `changed_files_since_map` | `changed_file_since_map_count` に数えたファイル。または `null`。 |
| `added_files_since_map` | 基点のコミットにあり、マップのコミットにないファイル。`changed_files` に含まれるものも載せます。`changed_files_since_map` が `null` の場合は `null`。 |
| `forced` | `RAILS_TIA_FORCE_FULL_RUN`（`1` または `true`）で全件実行を強制したかどうか。他のルールにも一致した場合、`reason_code` にはそのルールが入ります。 |
| `prediction` | 全件実行ルールを無視した場合にマップが選択するテスト。`specs`、`spec_count`、`spec_ratio` と、`--junit-dir` を指定した場合は `time_ratio` を含みます。テストを選択した場合は `selected_specs` と一致します。マップがない場合、不完全または stale な場合、マージリクエストの外の場合、計算に失敗した場合は `null` です。 |
| `prediction_error` | 全件実行で、予測の計算か、そのためのマップのコミットと基点のコミットの比較に失敗した理由。それ以外は `null`。全件実行はそのまま続きます。 |
| `matches` | `changed_files_since_map` を含む変更ファイルごとに、予測のスペックのうちいくつがマップ、静的マッピング、ファイル自体から来たか。`prediction` がある場合に含まれます。 |
| `unmatched_files` | `changed_files` のうち、予測でテストが見つからなかったファイル。テストファイル、`full_run.paths`、`unrelated_paths` は除きます。予測がない場合は `null`。 |
| `unmapped_specs` | `spec_glob` に一致するテストファイルのうち、変更されたテストファイルを除いて、マップに含まれていないもの。`select_unmapped_specs` が `false` でない限り、予測にはすべて含まれます。マップがない場合や空の場合は `null`。 |
| `added_failed_specs` | `added_failed_spec_count` で数えたテストファイル、または `null`。 |
| `changed_files_source` | CI アダプターが変更ファイルを取得した場合は `ci`、`--changed-files-from` では `file`、`--base` では `base`。 |
| `base_sha` | `changed_files` の起点になるコミット。`--base` では解決した完全な SHA、GitHub Actions、GitLab、CircleCI のアダプターではプルリクエストやマージリクエストの基点。それ以外は `null`。 |

デフォルトの `--against selection` では、全件実行ではすべてのテストファイルを含む `selected_specs` と失敗を照合します。`prediction.specs` を監査するには `--against prediction` を使います。この比較には、記録された予測が必要です。

監査では、[除外した失敗](audit.md#失敗した全件実行を監査する)を `missed_specs` とは別に記載します。

| フィールド | 意味 |
| --- | --- |
| `baseline_excluded_specs` | 予測になかった失敗したテストファイルのうち、失敗した testcase がすべて `--baseline-junit` でも失敗していたもの。このオプションを指定しない場合や、監査が無効な場合は `null`。 |
| `ignored_specs` | 予測になかった失敗したテストファイルのうち、`--ignore` のパターンに一致し、`baseline_excluded_specs` に含まれないもの。このオプションを指定しない場合や、監査が無効な場合は `null`。 |
| `ignore_patterns` | `--ignore` のファイルから読み込んだパターン。または `null`。 |
| `baseline_junit_file_count` | `--baseline-junit` から読み込んだ XML ファイルの数。または `null`。 |
| `retry_passed_specs` | `missed_specs` のうち、[リトライで成功した](audit.md#リトライで成功した失敗に印を付ける)ファイル。`--retry-junit` を指定しない場合や、監査が無効な場合は `null`。 |
| `retry_junit_file_count` | `--retry-junit` から読み込んだ XML ファイルの数。または `null`。 |
| `fail_on` | 終了ステータスを 1 にする見逃し。`missed` ではすべての見逃し、`unresolved` では `retry_passed_specs` にないもの。 |

## 実行履歴を集計する

1 つのアプリケーションのレポートを集計するには `stats` を使います。ディレクトリを追加するには `--reports` を繰り返します。各ディレクトリは再帰的に探索します。

```bash
bundle exec rails-tia stats --reports history --since 2026-12-05 --until 2026-12-12
```

期間は `--since` を含み `--until` を含みません。各 CI の実行の最新のレポートの時刻で判定します。日付（UTC の 0 時）か、オフセット付きのタイムスタンプを指定してください。テキストの出力は、そのまま Markdown に貼り付けられます。個々のマップと生成の実行を見るには `--format json` を使います。不正なレポートファイルがあると、標準エラー出力に警告が出ます。

| 集計 | 読み方 |
| --- | --- |
| 選択 | `changed_files_source` ごとにまとめます。1 つの CI の実行で同じ変更を選択した場合は、リトライや並列ジョブを含め、最新のものだけを数えます。実行 ID のないレポートは 1 件ずつ数えます。マージリクエスト以外の実行は件数にだけ含まれます。 |
| マージリクエストの割合 | `reason_code` ごとの全件実行、強制した実行、予測のエラー。実行された `spec_ratio` と `time_ratio` では、全件実行を 100% として数えます。予測の比率は、予測がある実行を対象にします。パーセンタイルは nearest rank 法で求めます。スイートの規模が安定していれば、実行された比率の平均は、全体として実行された割合に近くなります。 |
| 監査 | `against` ごとにまとめます。各実行では、変更ごとに最新の監査を数えます。選択 ID が異なるリトライを識別するには、選択レポートも含めてください。含めない場合、`stats` は `prediction_id` を使い、ID がなければコミットと比較対象を使います。見逃しとして数えるのは、`missed_specs` の配列を持つ有効な監査だけです。見逃したファイルごとに、リトライで成功した監査の数も示します。 |
| マップ | 期間内の選択から、使われたマップを特定します。部分的なマージや重複したマージを数えないよう、`stats` は古いものも含めたすべてのマージのレポートから各 `map_id` を探します。 |
| 生成時間 | リトライ後の、CI の実行ごとに最も遅いワーカーの時間。ワーカーは、ジョブ、[ノード](usage.md#フラグメントをマージする)、`TEST_ENV_NUMBER` で識別します。[GitHub Actions のマトリックス](github-actions.md#マトリックスでマップを収集する)では、エントリーごとに異なる `CI_NODE_INDEX` を設定してください。 |

1 つのリポジトリを共有するアプリケーションのレポートは、別々のディレクトリに保存してください。それらの選択は、CI の実行 ID と変更の組み合わせが同じになることがあり、1 件として数えられてしまいます。
