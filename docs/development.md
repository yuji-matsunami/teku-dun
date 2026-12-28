# 開発手順

このリポジトリのIssue #4で定義した、再現可能な最小開発環境の手順です。
対象環境は **macOS + Android Emulator** とします。Android実機、iOS、Windows、Linuxでの
動作はこの手順の保証対象ではありません。

## 構成

ローカルでは、PostGISだけをDocker Composeで起動し、Go APIとFlutterアプリは
ホスト上で起動します。

| コンポーネント | 場所 | 役割 |
| --- | --- | --- |
| PostGIS | `compose.yaml` の `db` | DBとPostGIS拡張 |
| マイグレーション | `db/migrations/` | DBスキーマの適用 |
| OpenAPI | `openapi/openapi.yaml` | Go/Dartクライアントの契約 |
| Go API | `api/` | `/healthz` と `/readyz` |
| Dart APIクライアント | `mobile/packages/api_client/` | OpenAPIから生成した型付きクライアント |
| Flutterアプリ | `mobile/app/` | Androidの疎通確認画面、イベントキューの確認用画面 |

## 前提ツール

次のツールをmacOSにインストールしてください。

- Go **1.26.10**。`api/go.mod` の `toolchain go1.26.10` に合わせます。
- Flutter **3.47.0** と [FVM](https://fvm.app/)。`mobile/app/.fvmrc` に固定しています。
- Docker Desktop（Docker Engine と Compose v2）。OpenAPI検証、Dart生成、PostGISに使用します。
- Android Studio、Android SDK、Android Emulator。Android SDKのライセンスを承諾し、エミュレータを作成できる状態にします。
- go-task **3.53.1** 以上。Taskfileで開発コマンドを実行します。Homebrewでは
  `brew install go-task` でインストールできます。
- `curl`。macOSに含まれるものを使用できます。

バージョンを確認します。

```sh
go version                 # go1.26.10 を確認
fvm --version
docker --version
docker compose version
task --version
curl --version
```

この手順では、Task CLI **3.53.1**で確認しています。Taskのメジャーバージョンを
更新する場合は、Taskfileのincludeや変数の仕様が変わっていないことを確認してから
更新してください。

Android StudioのSDK Managerでは、Flutter 3.47.0で利用するAndroid SDKと、
SDK Platform-Tools、Android Emulatorをインストールしてください。`flutter doctor`
がAndroid toolchainの不足を示す場合は、Android Studioで不足項目を解消してから
再実行します。

> **Issue #4での検証実績**: Flutter 3.47.0とAndroid SDKを使用して
> `fvm flutter build apk --debug`が成功し、`app-debug.apk`の生成を確認しています。
> Android 16（API 36）ARM64のPixel 10 Emulatorでもアプリを起動し、Go APIとの
> 疎通、エラー表示、API復旧後の再試行を確認しています。

## クリーンなcloneからのセットアップ

1. リポジトリをcloneし、ルートに移動します。

   ```sh
   git clone https://github.com/yuji-matsunami/teku-dun.git
   cd teku-dun
   ```

   ローカルDBは`compose.yaml`に記載した開発専用の固定値を使うため、`.env`などの
   追加設定は不要です。この資格情報を本番環境では使用しないでください。本番では、
   API用とマイグレーション用の資格情報を分離し、Secret Managerなどから実行時に
   注入する方針です。具体的な設定はデプロイ環境を扱うIssueで設計します。

2. FVMで固定バージョンのFlutterを取得し、Flutterの依存関係を取得します。

   ```sh
   cd mobile/app
   fvm install 3.47.0
   fvm flutter --version
   fvm flutter pub get
   cd ../..
   ```

   Dart APIクライアントの依存関係も取得します。生成チェックと同じ固定Dart
   コンテナを使うため、Dockerが起動している必要があります。

   ```sh
   task dart:pub-get
   ```

3. PostGISを起動し、マイグレーションを適用します。

   ```sh
   task db:up
   task db:migrate
   task db:verify
   ```

   `task db:up`はhealthcheckが成功するまで待ち、`task db:migrate`は未適用のマイグレーションを
   適用します。`task db:verify`は`PostGIS_Version()`の結果を表示します。

4. OpenAPI契約を検証します。

   ```sh
   task openapi:validate
   task openapi:lint
   ```

   ブラウザで仕様書を確認する場合は、ローカルプレビューを起動します。

   ```sh
   task openapi:preview
   ```

   [http://127.0.0.1:8081](http://127.0.0.1:8081)を開き、確認後は
   ターミナルで`Ctrl-C`を押して終了します。Go APIの既定ポート`8080`とは分けています。
   詳細と公開先の変更方法は[OpenAPI仕様書](../openapi/README.md)を参照してください。

## APIとFlutterの起動

### Androidエミュレータ

APIを起動するターミナルを1つ用意します。

```sh
task api:run
```

APIはデフォルトで`API_ADDR=:8080`、DBは`127.0.0.1:5432`に接続します。
別のアドレスで待ち受ける場合は、APIプロセスに環境変数を渡します。
`healthz`はAPIプロセスの稼働状態、`readyz`はPostGISへの接続を含む準備状態を確認します。

```sh
API_ADDR=0.0.0.0:8080 task api:run
```

別のターミナルで、Androidエミュレータを起動してからFlutterアプリを起動します。

```sh
task flutter:run API_BASE_URL=http://10.0.2.2:8080
```

Androidエミュレータの`10.0.2.2`は、開発Macのloopback（`127.0.0.1`）を指す特別な
アドレスです。Androidアプリの`localhost`または`127.0.0.1`はMacではなく、
エミュレータ自身を指すため使用しません。`task flutter:run`で`API_BASE_URL`を
省略した場合は、Taskfileがローカル開発用の`http://10.0.2.2:8080`を渡します。

アプリに次の表示が出れば、Flutterから`/healthz`への疎通に成功しています。

```text
API is healthy
The health check returned OK.
```

ヘルスチェック画面の右上のアイコンから、端末内のイベントキューの確認用画面を開けます。
機内モードで集めたイベントが再起動後も残り、通信が戻ると再送されることを確かめる
手順は、[M0-I2 Drift によるイベント保存と再送キューの検証](verification/m0-i2-event-queue.md)
を参照してください。

### Android実機

未検証です。実機で動作確認した後に手順を追記します。

## 端末不要の通常検証

`verify`はDB、Androidエミュレータ、実機を必要としない静的検証です。OpenAPI、Go API、
Dart APIクライアント、Flutterアプリの各検証をまとめて実行します。

```sh
task verify
```

FlutterをFVM以外の固定パスで実行する場合は、次のように上書きできます。

```sh
task verify FLUTTER=/private/tmp/flutter-3.47.0/bin/flutter
```

通常検証が行う内容は次のとおりです。各コンポーネントは前の検証が成功した後に
順番に実行されます。

- OpenAPIのvalidator検証とRedocly lint
- Go生成物のドリフト確認、Goテスト、`go vet`
- DartクライアントのOpenAPI生成物ドリフト確認、`build_runner`生成物確認、analyze、test
- Flutterアプリ（Drift）の`build_runner`再生成と`*.g.dart`の生成物確認、analyze、test

生成物にドリフトがある場合、検証を通すために生成ファイルを直接編集してはいけません。
後述の生成手順で再生成し、差分の原因となった契約、テーブル定義、または生成設定を
レビューしてください。

## DB込みの統合スモークテスト

次のコマンドは、DB起動、マイグレーション、Go APIの一時ビルド・起動、`healthz`/
`readyz`のcurl検証、API停止、開始前の状態に応じたDBの復元までを一度に行います。

```sh
task smoke
```

`smoke`はデフォルトで`127.0.0.1:18080`を一時APIポートに使い、既存のリスナーが
ある場合は開始前に失敗します。必要なら未使用ポートに変更します。

```sh
task smoke SMOKE_API_PORT=18081
```

`SMOKE_API_TIMEOUT`はAPI起動待ち時間を秒で指定する正の整数です（デフォルト30秒）。
`0`や負数、数字以外は入力エラーとして拒否します。

接続先アドレスとポートはTask変数で上書きできます。

```sh
task smoke SMOKE_API_ADDR=127.0.0.1 SMOKE_API_PORT=18081
```

成功時の期待値は以下です（レスポンスボディはJSONです）。

```sh
curl -fsS http://127.0.0.1:18080/healthz
# {"status":"ok"}
curl -fsS http://127.0.0.1:18080/readyz
# {"status":"ready"}
```

スモークテストは開始時にComposeの`db`がrunningかを確認します。開始前からrunningだった
既存DBは、成功・失敗・入力検証エラーのいずれでも停止せず保持します。開始時に停止していた
DBは停止状態へ戻し、存在しなかったDBコンテナは終了時に停止・削除します。いずれの場合も
`docker compose down -v`は実行せず、DBボリュームは保持されます。DBを完全に初期化する操作は
意図的に別ターゲットです。同じComposeプロジェクトに対する`task smoke`の並行実行は
サポートしません。

```sh
task db:reset CONFIRM_DB_RESET=1
```

`CONFIRM_DB_RESET=1`なしの`task db:reset`は拒否されます。ボリューム削除前に、ローカルに
必要なデータが残っていないことを確認してください。

## OpenAPI・Go・Dart生成コードの更新

OpenAPI定義（`openapi/openapi.yaml`）を変更した場合は、生成物を手作業で編集せず、
次の順番で更新します。生成コマンドは固定されたコンテナまたはGoモジュールの
バージョンを使用します。

### Goサーバコード

```sh
task api:generate
task api:test
task api:vet
task api:generate-check
```

主な生成先は`api/internal/openapi/openapi.gen.go`です。`task api:generate-check`は一時出力と
コミット済み生成物を比較します。生成物のコメントにあるとおり、生成されたGoコードは
直接編集しません。

### Dart APIクライアント

```sh
task dart:generate
task dart:pub-get
task dart:build
task dart:generate-check
task dart:build-check
```

OpenAPI Generatorの出力は`mobile/packages/api_client/`、`build_runner`の出力は
同ディレクトリの`*.g.dart`です。`generator_post_process.sh`は生成後の正規化に使われる
ため、出力の手修正で差分を隠さず、必要な正規化がある場合はスクリプトや生成設定を
変更して再生成します。生成物、生成Markdown、`*.g.dart`を手で編集してはいけません。

更新後は必ず次を実行してください。

```sh
task dart:verify
task api:verify
task flutter:verify
```

## Drift生成コードの更新

Flutterアプリの端末内DBは、`mobile/app/lib/src/data/local/app_database.dart`の
テーブル定義から`app_database.g.dart`を生成します。テーブル定義（列のコメントを含む）や
`mobile/app/build.yaml`の生成設定を変更した場合は、生成物を手作業で編集せず、
次の手順で再生成して確認します。

```sh
task flutter:build
git add mobile/app/lib/src/data/local/app_database.g.dart
task flutter:verify
```

`task flutter:build`は`flutter pub get`の後に`build_runner`を実行します。Flutterは既定で
`fvm flutter`を使い、`FLUTTER`変数で上書きできます（例: `task flutter:build FLUTTER=flutter`）。
列のドキュメントコメントも生成コードへコピーされるため、コメントだけの変更でも再生成が
必要です。再生成した`*.g.dart`はテーブル定義の変更と一緒にレビューしてコミットします。
生成された`*.g.dart`を手で編集してはいけません。

`task flutter:verify`は`build_runner`を再実行した後、`mobile/app`配下の`*.g.dart`が
Gitのインデックス（ステージ済みまたはコミット済みの内容）と一致すること、未追跡の
`*.g.dart`がないことを確認します。再生成した差分を`git add`する前に実行すると、
ドリフトとして失敗します。

配布前のスキーマ変更の扱い（`schemaVersion`とアプリデータの消去）は
[Flutterアプリ（mobile/app）のREADME](../mobile/app/README.md)を参照してください。

## 停止と再開

- Flutterは実行中のターミナルで`q`、または`Ctrl-C`で停止します。
- Go APIは`Ctrl-C`で停止します。別ターミナルで起動したAPIを残したままにしないでください。
- DBコンテナは`task db:down`で停止します。この操作はボリュームを保持します。
- 再開時は`task db:up`を実行し、必要なら`task db:migrate`を実行します。
- `task smoke`は成功・失敗のどちらでも一時APIを後片付けします。開始前からrunningだったDBは保持し、停止していたDBは停止状態へ戻し、存在しなかったDBコンテナは停止・削除します。
