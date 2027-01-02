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

- 接続エラー、タイムアウト、5xx で失敗した行は未送信のまま残し、5 秒から最大
  5 分まで間隔を延ばして再試行します。400、404、409 以外の 4xx（401、403、407、
  408、429 など）も同じです。API はこれらを返さないので、途中のプロキシや接続先
  の設定が原因で、イベントの内容とは関係ないためです。
- 送信済みにするのは、API が返す 204 のときだけです。ほかの 2xx は、公衆 Wi-Fi
  のログイン画面など API 以外が答えたものとして、一時失敗と同じく再試行します。
- 400 と 409 は、API がリクエストの内容を受け付けなかったことを表し、再送しても
  直らないので、行を `rejected` にして送りません。404 は API にセッションがない
  ことを表すので、セッションから送り直します。
- ただし、コードが `future_time` の 400 は、端末の時計が進んでいてイベントの時刻が
  サーバーより先すぎることを表します。時間がたてば通るので、行は未送信のまま
  残し、そのセッションの残りも後に回します。ほかのセッションは続けて送ります。
- `API_BASE_URL` が不正なときや、DB を使えないとき（古い定義の DB が端末に
  残っている場合など）は、再送が進みません。起動時に始められなかった場合は、
  アプリを止めずにエラーを報告します。DB が原因のときは、下の「Drift のスキーマ
  変更」のとおり、端末のアプリデータを消去してください。

アプリ全体を表示するウィジェットテストでは、`eventResendSchedulerProvider` を
差し替えて、実際の DB や通信を使わないようにします。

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
