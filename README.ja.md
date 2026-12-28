# rails_tia

[English](README.md) | 日本語

rails_tia は、Rails プロジェクトのプルリクエストやマージリクエストで実行するテストを減らすためのツールです。デフォルトブランチで RSpec または Minitest のテストをすべて実行し、各テストが使うプロジェクト内のファイルをマップとして記録します。ブランチでは `rails-tia select` が変更されたファイルをこのマップから引き、テストランナーに渡すテストファイルを出力します。

> rails_tia は活発に開発中です。コマンドラインインターフェースと設定項目はリリース間で変わることがあります。

## どのテストが実行されるか

| 変更 | rails_tia が選択するもの |
| --- | --- |
| 料金計算のサービスを変更した | マップの収集中にそのサービスを実行したすべてのテストファイル。サービス自体のスペックに加えて、チェックアウトのリクエストスペックなども含まれます。 |
| モデルを追加した | Rails 用のプリセットが命名規則に従い、対応するモデルのスペックやテストがあれば選択します。次にマップを生成する前でも選択されます。変更されたテストファイル自体も選択されます。 |
| `Gemfile.lock` を変更した | スイート全体。プリセットは依存関係の変更をスイート全体に影響するものとして扱います。マップがない場合や、不完全または stale な場合も全件実行になります。 |

マップは Ruby の行カバレッジと Rails のイベントを使うため、ActiveRecord のクエリからモデルへの依存関係を、ActionView の描画からテンプレートへの依存関係も記録できます。Ruby がデータとして読み込むファイルや、キャッシュによって描画が隠れるテンプレートには、静的マッピングや全件実行ルールを追加できます。詳しくは[設定リファレンス](docs/ja/configuration.md)を参照してください。

## アプリケーションで試す

Ruby 3.3 以降と、Minitest または RSpec（`rspec-core ~> 3.9`）を使ってください。アプリケーションのテスト用の bundle に gem を追加します。

```ruby
gem 'rails_tia', group: :test
```

アプリケーションのルートで bundle をインストールし、Rails 用のプリセットを生成します。Bundler が gem をソースからコンパイルする必要がある場合は、[ビルドに必要なもの](docs/ja/usage.md#インストール)を参照してください。

```sh
bundle install
bundle exec rails-tia init
```

**スイート全体を実行してマップを作ります。** フラグメントのディレクトリ（デフォルトは `tmp/rails_tia/fragments`）を空にしてから、使っているランナーのコマンドを実行します。

RSpec で SimpleCov も使う場合は、rails_tia より先に SimpleCov を開始してください。[RSpec でのカバレッジの設定](docs/ja/usage.md#rspec)を参照してください。

```sh
bundle exec ruby -rbundler/setup -rrails_tia/boot -S rspec \
  --require rails_tia/formatter --format RailsTia::Formatter
```

Minitest では、収集中は SimpleCov を無効にしてください。スレッドで並列実行するスイートでは、このコマンドに `PARALLEL_WORKERS=1` を設定します。[Minitest のガイド](docs/ja/usage.md#minitest)を参照してください。

```sh
bundle exec ruby -rbundler/setup -rrails_tia/minitest bin/rails test test/
```

スイートが成功したら、フラグメントをまとめて、テストの選択で読み込むマップを作ります。

```sh
bundle exec rails-tia map merge
```

**ローカルで変更を試します。** プロジェクトルートからの相対パスを渡すと、そのファイルを変更したときに実行されるテストを確認できます。例のパスは、スイートが実行するファイルに置き換えてください。

```sh
echo app/services/pricing.rb | bundle exec rails-tia select --changed-files-from -
```

たとえば、サービスのスペックとチェックアウトのリクエストスペックが料金計算のサービスを実行している場合、次のパスが選択されます。

```text
spec/requests/checkout_spec.rb
spec/services/pricing_spec.rb
```

選択されたパスは、いつものランナーで実行します。たとえば `bundle exec rspec spec/requests/checkout_spec.rb spec/services/pricing_spec.rb` です。何も出力されない場合は、該当するテストがなかったことを意味します。全件実行の場合、デフォルトでは RSpec なら `spec`、Minitest なら `test/` が出力されます。この 3 つの結果をすべて扱うスクリプトを[使い方のガイド](docs/ja/usage.md#テストを選択して実行する)に載せています。

## CI で使う

デフォルトブランチでスイート全体を実行し、成功したジョブからマップを公開します。各プルリクエストやマージリクエストでは `bundle exec rails-tia map fetch` を実行してから `bundle exec rails-tia select` を実行します。CircleCI では、`map fetch` の代わりにキャッシュを使います。変更されたファイルは CI アダプターが取得します。[GitHub Actions](docs/ja/github-actions.md)、[GitLab CI](docs/ja/gitlab-ci.md)、[CircleCI](docs/ja/circleci.md) のいずれかのワークフローに従ってください。

テストを省く前に選択を試すには、`RAILS_TIA_FORCE_FULL_RUN=1` を設定し、`RAILS_TIA_REPORT_DIR` で選択のレポートを保存します。同じコミットの JUnit の失敗と予測を `audit --against prediction` で比較できます。選択を有効にした後は、`stats` を使って、スイートのうちどれだけが実行されているか、全件実行の監査で見逃した失敗が見つかっていないかを追跡します。[テスト選択の監査](docs/ja/audit.md)と[メトリクスと実行履歴](docs/ja/reports.md)を参照してください。

ローカルの Git での比較、並列での収集、Codex や Claude Code 用のスキルについては、[セットアップと使い方](docs/ja/usage.md)を参照してください。

## 開発

- [設計判断とアーキテクチャ](docs/ja/design.md)
- [Rails のテスト用アプリケーション](test_apps/rails_app/README.md)
- [コントリビューター向けガイドライン](AGENTS.md)

## ライセンス

[MIT](LICENSE.txt)
