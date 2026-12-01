# 正解付きRailsアプリケーションの実装仕様

## この文書の位置づけ

別セッションで、rspec_tiaのマッピングを検証する小さなRailsアプリケーションを実装するための引き継ぎ仕様。
この文書の作成時点では、アプリケーション自体は未実装。

ユーザーと合意した方針は「正解付きの小さなRailsアプリをこのリポジトリ内に置く」こと。
以下の配置・ケース・完了条件を実装の出発点とし、細かなクラス名などは意味が変わらない範囲で調整してよい。

## 1. 背景と目的

rspec_tiaは、specファイル単位のCoverageにActiveRecord通知と静的ルールを補い、変更に影響するspecを選択する。
今後、複数の収集アルゴリズムから、取りこぼしが少なく高速な方式を選びたい。
その比較に先立ち、依存関係を人が説明できる小さな実アプリと、方式に依存しない正解を用意する。

検証対象は次の二つに分ける。

| 対象 | 確認すること |
| --- | --- |
| 依存の記録 | 実行したソースを正しいspecファイルへ帰属できること。必要な依存の欠落と、無関係なspecへの混入を検出する。 |
| 変更の影響予測 | 変更前に生成したマップを使って、変更後に落ちるspecを選択できること。静的ルール・全実行へのフォールバックも含む。 |

この小さなアプリは正確さの回帰テスト用であり、大規模アプリでの速度を保証するベンチマークではない。

## 2. 今回の実装範囲

必須成果物は以下。

- 実際に起動でき、全specが成功する最小のRailsアプリ。
- 人が記述した、収集マップと予測結果の期待値。
- 別プロセスでアプリを起動して期待値を検証する統合spec。
- 少数の決定的な不具合注入による、変更前マップを使った検証。
- 実行方法・ケース追加方法を記したREADME。

今回の範囲には、別アルゴリズムの実装、大規模なmutation testing基盤、過去PRの再現、性能の合否判定、GitLab連携、複数Ruby／Railsバージョンのマトリクスを含めない。
実装中に本体の欠陥が見つかった場合は、期待値を実装に合わせて弱めない。再現ケースを示し、小さな修正なら回帰テストとともに修正し、大きな設計変更が必要なら未解決点として明記する。

## 3. 現状の関連ファイル

- `lib/rspec_tia/boot.rb`：アプリのロード前に`Coverage.start(lines: true)`を実行する。
- `lib/rspec_tia/formatter.rb`：spec切り替え、context hook、suite hookの帰属と断片保存。
- `lib/rspec_tia/rails_support.rb`：実際のActiveRecord通知からモデル定義ファイルを補完する。
- `lib/rspec_tia/predictor.rb`：収集マップ、静的ルール、変更されたspec自身を合成する。
- `lib/rspec_tia/fallback.rb`：設定されたパスやマップの鮮度などから全実行を判定する。
- `lib/rspec_tia/audit.rb`：全実行で失敗したspecの選択漏れを判定する。
- `spec/rspec_tia/formatter_rails_loading_spec.rb`：実Rails／ActiveRecordを使った既存の検証。
- `spec/rspec_tia/formatter_context_hooks_spec.rb`：hook帰属の既存の検証。
- `spec/rspec_tia/formatter_shared_examples_spec.rb`：shared examplesの既存の検証。

既存specは当面維持する。新アプリへの移行やテストの大規模な整理は必須としない。

## 4. 配置

```text
docs/
  rails_fixture_spec.md                 # この仕様
test_apps/
  rails_app/
    README.md
    .rspec
    .rspec_tia.yml
    config/
      boot.rb
      application.rb
      environment.rb
      environments/test.rb
      database.yml
      routes.rb
    app/
      models/                          # メソッド本体を持たないモデルを含む
      services/                        # 共有・専用・未使用の処理
      controllers/
      views/
    db/
      schema.rb
    spec/
      spec_helper.rb
      support/
      models/
      services/
      requests/
      hooks/
    expectations/
      mapping.yml                      # ソース→specの正解
      predictions.yml                  # 変更ファイル→選択結果の正解
      mutations.yml                    # 不具合注入と期待する失敗
spec/
  integration/
    rails_app_mapping_spec.rb
    rails_app_prediction_spec.rb
  support/
    rails_app_runner.rb                # 必要な場合に追加
```

以前の相談では`spec/fixtures/rails_app`を例示したが、本仕様では`test_apps/rails_app`を採用する。
アプリ内の`*_spec.rb`が、本体のRSpecや`Configuration#all_specs`の既定の`spec/**/*_spec.rb`に混入するのを避けるため。
ファイル構成は目安であり、Railsが起動するのに不要なファイルは生成しない。

## 5. アプリケーションの要件

### 依存関係

- リポジトリルートのGemfileとbundleを使う。アプリ専用のGemfileや別bundleは作らない。
- 現状の開発依存はRSpec 3.13、railties 7.2、activerecord 7.2、sqlite3 2.1系。本体の最低Ruby要件は3.3。
- Railsの必要なrailtieを読み込み、`Rails::Application`を初期化する。ActiveRecord単体をrequireしただけの構成にはしない。
- リクエスト検証はRack経由で実際のルーティング・controller・viewを実行する。例えば`Rack::MockRequest`を使い、HTTPサーバーは起動しない。
- `rspec-rails`などの新しい依存は、この小さなアプリを動かすために必要でなければ追加しない。

### データと外部依存

- SQLiteを使い、ネットワーク、外部DB、外部サービス、ブラウザを必要としない。
- スキーマ作成とデータ初期化は各子プロセスで完結させる。メモリDB、または作業用ディレクトリごとのDBを使う。
- DB接続・スキーマ作成など、ケース固有ではない初期化はexample実行前に済ませる。
- specごとにデータを初期化し、実行順序で成功・失敗や依存関係が変わらないようにする。
- 日時、乱数、IDの値、sleepによる待ち合わせに期待値を依存させない。

### アプリの内容

小さな題材、例えばUser／Accountと表示用サービス程度でよい。
各ケースの専用ソースを分け、ある依存がどのspecから発生するかを読み取れるようにする。
未使用のソースも一つ置き、eager loadだけで全specの依存にならないことを確認する。
shared examples、context hook、suite hookには、それぞれ識別可能な専用ソースを割り当てる。

## 6. 正解データの定義

### 収集マップと予測を分離する

- `mapping.yml`はFormatterが保存した収集マップを検証する。
- `predictions.yml`はPredictorによる最終的な選択結果を検証する。
- 静的ルールで補った依存を、CoverageやActiveRecordが収集できたものとして扱わない。
- 期待値は手書きで定義し、生成されたマップから自動作成・自動更新しない。

### マップ全体ではなく、対象ソースの依存集合を検証する

Rails内部やspecのロードによる周辺ファイルまで含めたマップ全体のスナップショットは作らない。
ケースごとに監視対象のソースを選び、そのソースについて必要なspecと禁止するspecを記述する。
依存を厳密に説明できる専用ソースには、完全一致の期待値も使う。

```yaml
# 構造の例。実装するアプリに合わせて名前と期待値を確定する。
cases:
  shared_service:
    description: 同じサービスを呼ぶ二つのspecに依存が付く
    source: app/services/shared_value.rb
    required_specs:
      - spec/services/first_spec.rb
      - spec/services/second_spec.rb
    forbidden_specs:
      - spec/services/unrelated_spec.rb

  unused_service:
    description: eager loadで定義されただけでは実行依存にならない
    source: app/services/unused_value.rb
    exact_specs: []
```

期待値のスキーマは実装時に確定するが、以下を満たすこと。

- パスはアプリルートからの相対パスに統一する。
- specの並び順やマップの生成時刻は比較しない。集合として比較する。
- 期待値の対象ファイル・specが存在することを検証し、設定の誤記を見逃さない。
- suite hookの対象となる全specは、独立したspec一覧から求める。実際に生成されたマップのspec一覧だけを正解にすると、欠落を見逃す。
- ケースの説明に「なぜこの依存が必要／不要か」を書く。
- 不一致ではケース名、モード、ソース、不足spec、余分なspecが分かる失敗メッセージを出す。

## 7. 必須の検証ケース

| ID | ケース | 確認すること |
| --- | --- | --- |
| M1 | 同じサービスを複数specが呼ぶ | 呼び出したすべてのspecへ依存が付く。最初のspecだけが依存を専有しない。無関係なspecには付かない。 |
| M2 | 未使用のサービス | eager loadされても、メソッドが実行されなければ依存が付かない。 |
| M3 | メソッド本体のないARモデル | ロード済みモデルに対する実際のSQL／インスタンス化を行い、定義ファイルを利用元specへ補完する。 |
| M4 | ActiveRecord補完を無効化 | M3専用モデルをロード済みにした条件で補完を無効化し、定義ファイルの依存が付かないことを確認する。 |
| M5 | context hook | before／after、`:all`の別名、ネスト、同一spec内の複数トップレベルgroupを含め、利用元specへ帰属する。隣のspecへ漏れない。 |
| M6 | suite hook | before／afterの専用ソースが全実行対象specへ付く。最初／最後のspecだけに偏らない。 |
| M7 | shared examples | 複数specで利用し、依存の帰属先が定義元のsupportファイルではなく各利用元specになる。 |
| P1 | requestとテンプレート | 実際のRailsリクエストで期待する表示を確認する。テンプレート変更は静的ルールで対応するrequest specを選択できる。 |
| P2 | 新規ソース | マップに存在しないソースを追加しても、命名規則で対応する実在specを選択できる。 |
| P3 | spec自身の変更 | 変更されたspecファイル自身を選択できる。 |
| P4 | 設定ファイルの変更 | fixtureの`full_run.paths`に指定したパスの変更で、全実行と理由が返る。 |
| V1 | 不具合注入 | 変更前のマップを使い、全実行で失敗するspecを予測が取りこぼさず、選択実行でも失敗を検出する。 |

M3／M4では、モデルのクラス定義が初回autoloadで実行されたことによるCoverageを、AR補完の効果と取り違えないようにする。
専用モデルをsuite開始前にロードするなどして、比較条件を固定する。
テンプレートでは、Rubyの生成コードがCoverageに現れるかどうかを正解の前提にせず、静的ルールによる選択を検証する。

メソッド本体のない非ARクラス、継承／STI、concern、SQLを発行しないモデル操作、hook失敗によるマップ無効化は追加候補。
今回必須のケースを先に完成させる。対応していない機能を、暗黙に検出できるものとして仕様に含めない。

## 8. 実行モードと順序

以下の条件を統合specから切り替えられるようにする。

| モード | 設定 | 目的 |
| --- | --- | --- |
| 通常 | eager loadなし、AR補完あり | 通常のロード条件での帰属。 |
| eager load | eager loadあり、AR補完あり | 起動時の実行が全spec依存になるのを防ぐ。 |
| 補完なし | eager loadあり、AR補完なし | M3／M4の比較。AR専用ケースだけを検証すればよい。 |

通常／eager loadは`--order defined`と固定seedのランダム順（例：12、97）で実行する。
全組み合わせを無条件に増やさず、1回の実行結果から複数の期待値を検証して子プロセス起動をまとめる。
必須ケースごとに無関係なモードを増やさない。

## 9. 実行ハーネスの要件

- コミットされたfixtureをケースごとの一時ディレクトリへコピーし、コピー上で実行する。元のソースは書き換えない。
- 各子プロセスの作業ディレクトリと`Configuration.root`は、そのコピーのアプリルートにする。
- `BUNDLE_GEMFILE`はリポジトリルートのGemfileの絶対パスを指定し、本体の`lib`をロードパスに追加する。
- 子プロセス起動は既存specと同様に`Open3`と`RbConfig.ruby`を使う。コマンドは引数配列で渡す。
- マップ生成時は、アプリのロード前に`-rrspec_tia/boot`を指定する。
- `--require rspec_tia/formatter --format RspecTia::Formatter`で計測する。
- アプリの`.rspec`とhelperを明示し、本体の`spec_helper`が誤って読まれないようにする。
- 親の`RSPEC_TIA_CONFIG`、`RSPEC_TIA_FRAGMENT_PATH`、`RUBYOPT`や並列実行関連の環境変数が結果へ混入しないよう、必要な値を明示する。
- 生成物、DB、ログ、断片は一時ディレクトリに置く。過去の断片を再利用しない。
- 終了コードを確認してから断片を読み込む。失敗した実行の出力を成功扱いしない。
- 子プロセスにはタイムアウトを設け、超過時には終了させて診断情報を出す。
- 正常な実行では`Map.merge_files`など既存APIで断片を読み、期待する全specが含まれることも検証する。
- 予測は`Context.new(changed_files: ..., merge_request: true)`など既存APIを使う。ネットワークでCIの差分を取得しない。

パスやモードなどを受け取る小さなrunnerで十分。アルゴリズム拡張用のプラグイン機構は今回作らない。

## 10. 不具合注入の最小仕様

まず以下の2件を用意する。

1. 複数specが使うサービスの戻り値を変更する。
2. メソッド本体のないARモデルのvalidation宣言を変更する。

各不具合は、同じ固定の正常ソースに対する独立した変更として実施する。
テスト側の期待値は変更しない。機械的に確実に適用できる置換またはパッチを使い、対象が想定どおり1箇所だけ変更されたことを確認する。

手順は以下。

1. 正常状態のアプリを全実行してマップを作る。すべて成功することを確認する。
2. マップを保持したまま、別の作業用コピーに不具合を一つ適用する。
3. 変更前のマップと変更ファイルから、変更後のファイル構成に対して予測する。
4. 不具合を入れたアプリを全実行し、期待するspecがassertionで失敗することを確認する。
5. 全実行の失敗specが予測集合にすべて含まれることを確認する。
6. 別の新しい子プロセスで選択されたspecだけを実行し、同じ不具合を検出できることを確認する。

変更後の全実行／選択実行では、マップを生成・置換しない。
起動例外、構文エラー、タイムアウト、失敗spec一覧が空の場合を、不具合検出の成功扱いにしない。
失敗の判定には構造化レポートを使う。RSpec標準のJSON出力で足りれば、新しいJUnit formatter依存は追加しない。
shared examplesの失敗を扱う場合は、本体と同じく利用元のトップレベルspecへ正規化する。

`mutations.yml`にはID、変更対象、変更内容、期待する失敗spec、意図を記述する。
サービスのケースでは無関係なspecが選択されないことも確認し、「毎回全実行なら成功」という検証にしない。

## 11. 実行方法とドキュメント

実装後はリポジトリルートから、少なくとも以下で実行できるようにする。

```sh
# 新しい正解付きアプリの検証
bundle exec rspec spec/integration

# 既存テストと合わせた検証
bundle exec rspec
bundle exec rake spec
```

`rails_app_runner.rb`を追加する場合、現状の`spec_helper.rb`はsupportディレクトリを自動ロードしない点に注意し、利用するspecから明示的にrequireする。

fixtureのREADMEには以下を記載する。

- このアプリが確認する仕様と、性能評価には使わないこと。
- 使用するRuby／Railsと、ルートのbundleを使う理由。
- アプリ単体のspecを実行する具体的なコマンドと必要な環境変数。
- 各ケースと期待する依存の対応。
- モード切り替え、不具合注入、ケース追加の方法。
- 生成物の場所、失敗時の診断情報、既知の未対応ケース。

通常のテストコマンドで新しい統合specが実行され、fixture内のspecは統合specの子プロセスだけで実行されること。
gemへの同梱は不要。現状の`gemspec`の配布対象を広げない。

## 12. 完了条件

- [ ] Railsアプリがネットワーク不要で起動し、正常状態では全specが成功する。
- [ ] M1〜M7、P1〜P4、V1が実装され、正解データから検証される。
- [ ] 通常／eager load／補完なしの必要な条件と、固定seedでの順序変更が検証される。
- [ ] 必須依存の欠落と、指定した不要依存の混入の両方を検出できる。
- [ ] 期待する全specの存在を、生成マップから独立した一覧で検証する。
- [ ] AR補完の効果を、初回ロードのCoverageと区別して確認する。
- [ ] 変更前マップを使う2件の不具合注入で、予測と選択実行を確認する。
- [ ] fixtureのspecが本体の通常のspec探索へ混入しない。
- [ ] 元のfixtureを変更せず、繰り返し実行で断片やDBが混入しない。
- [ ] 統合specと既存specが成功する。検証不能な項目があれば理由を明記する。
- [ ] READMEに、次の人が再実行・ケース追加できる具体的な手順がある。
- [ ] 本体のアルゴリズムやgemの配布範囲を、不必要に変更していない。

## 13. 次セッションでの着手順

1. この仕様と最新のAGENTS.md、既存の関連実装・統合specを読む。
2. 最小Railsアプリを作り、計測なしで全specが成功する状態にする。
3. runnerとM1／M2を作り、マップと手書き期待値の比較を通す。
4. AR補完、hook、shared examples、実行モードを順に追加する。
5. Predictorのケースと2件の不具合注入を追加する。
6. 通常のテストコマンドで既存specも確認し、READMEと実装の差をなくす。

コミットを作成する場合は、ユーザーのAGENTS.mdの指示に従い、変更の列挙より背景・必要性を優先した詳しいメッセージにする。
