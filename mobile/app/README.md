# Teku Dun Flutter app

Flutter 3.47.0 の Android アプリです。API の接続先は必須で、
`API_BASE_URL` の `dart-define` で指定します。`task flutter:run` では、
Android エミュレータからホストの API に接続する
`http://10.0.2.2:8080` がローカル開発用の既定値として渡されます。

```sh
fvm flutter pub get
fvm flutter run --dart-define=API_BASE_URL=http://10.0.2.2:8080
fvm flutter analyze
fvm flutter test
```

リポジトリルートから起動する場合は、次のタスクも利用できます。

```sh
task flutter:run
```

実機から接続する場合は、開発マシンの LAN アドレスなど、端末から到達可能な
URL を指定してください。平文 HTTP はデバッグビルドの Android 設定でのみ
許可し、リリースビルドでは HTTPS を使用します。

## 未送信イベントの再送

アプリは、端末内のキュー（Drift の `queued_events`）にある未送信のイベントを、
`API_BASE_URL` の API（`PUT /sessions/{session_id}` と、その下の `locations`・
`steps`）へ送ります。送るのは、起動時、通信が戻ったとき、アプリが前面に戻った
とき、前面にいる間の 1 分ごとです。

- 接続エラー、タイムアウト、408、429、5xx で失敗した行は未送信のまま残し、5 秒
  から最大 5 分まで間隔を延ばして再試行します。
- 400、409 など、再送しても直らない 4xx（404、408、429 を除く）は、行を
  `rejected` にして送りません。404 は API にセッションがないことを表すので、
  セッションから送り直します。
- `API_BASE_URL` が不正なときや、DB を使えないとき（古い定義の DB が端末に
  残っている場合など）は、再送が進みません。起動時に始められなかった場合は、
  アプリを止めずにエラーを報告します。DB が原因のときは、下の「Drift のスキーマ
  変更」のとおり、端末のアプリデータを消去してください。

アプリ全体を表示するウィジェットテストでは、`eventResendSchedulerProvider` を
差し替えて、実際の DB や通信を使わないようにします。差し替えには
`test/support/fake_event_resend_scheduler.dart` の `FakeEventResendScheduler`
を使えます。

## イベントキューの確認用画面

ヘルスチェック画面の右上のアイコンから、端末内のキューを確認する画面を開けます。
実センサーでの収集はまだないため、この画面で合成イベントを作り、キューと再送の
動きを確かめます。

- 状態ごとの件数（`pending`・`sending`・`sent`・`rejected`）を表示します。
- 「合成イベントを作成」は、3 分間の散歩を 1 つ（セッション 1 件、位置 6 件、
  歩数 3 件）未送信として追加します。時刻は今終わったところの 3 分間で、API の
  入力規則を満たします。
- 「今すぐ再送」は、再送を今すぐ 1 回行い、送れた件数、一時失敗、拒否の件数を
  表示します。失敗したときは、そのエラーを表示します。
- 「rejected を再キュー」は、`rejected` の行を未送信に戻します。
- 作成または送信を試みた時刻が新しい順に、最大 20 件を並べます。種類、ID の先頭
  8 桁、状態と、取得・追加・最後に送信を試みた時刻（端末の時刻）を表示し、
  送信に失敗した行には失敗の回数と理由（`last_error`）が付きます。

機内モードで作った合成イベントが再起動後も残り、通信が戻ると再送されることを
確かめる手順は、
[M0-I2 Drift によるイベント保存と再送キューの検証](../../docs/verification/m0-i2-event-queue.md)
にあります。

## Drift のスキーマ変更

`lib/src/data/local/app_database.dart` のテーブル定義を変更したら、リポジトリ
ルートで `task flutter:build` を実行して生成コード（`app_database.g.dart`）を
再生成し、差分をコミットしてください。生成コードは手で編集しません。

```sh
task flutter:build
```

`task` を使わずに `mobile/app` で直接実行する場合は、`fvm flutter pub get` の後に
次を実行します。

```sh
fvm flutter pub run build_runner build
```

生成コードが最新であることは `task flutter:verify` で確認できます。詳しくは
[開発手順](../../docs/development.md)を参照してください。

アプリの配布前は、マイグレーションを書かずに `schemaVersion` を 1 のまま
テーブル定義を直します。古い定義で作成済みの DB が端末に残っていると
`no such column` などのエラーになるため、スキーマが変わる変更を取り込んだら、
端末（エミュレータ）のアプリデータを消去するか、アプリを入れ直してください。

```sh
adb shell pm clear dev.tekudun.app
```

配布後にスキーマを変える場合は、`schemaVersion` を上げてマイグレーションを書きます。
