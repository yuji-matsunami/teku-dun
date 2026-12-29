# M0-I2 Drift によるイベント保存と再送キューの検証

対応 Issue: [#6](https://github.com/yuji-matsunami/teku-dun/issues/6)

## 目的

**機内モードで集めたイベントが端末内に残り、アプリを再起動しても消えず、通信が戻ったときに API へ再送されて PostGIS に保存される**ことを、Android のエミュレータまたは実機で確認する。

あわせて、**同じイベントが何度送られても PostGIS で二重に登録されない**ことを確認する。再送は「届いたかどうか分からないものを送り直す」仕組みなので、二重送信が無害であることが前提になる。

Issue の Validation「機内モードで収集し、再起動後に通信を復帰して再送を確認する」に当たる。

## 検証しないこと

実センサー（位置・歩数）からの収集（Issue #8）、アプリが背面にある間の再送、数時間以上の連続運用、iOS、複数端末、電波が弱いなど現実の通信状態。

## 成果物

| 成果物 | 場所 |
| --- | --- |
| 確認用画面 | `mobile/app/lib/src/ui/event_queue_page.dart`。ヘルスチェック画面の右上のアイコンから開く |
| 合成イベントの生成 | `mobile/app/lib/src/debug/synthetic_walk_generator.dart` |
| 実行手順 | 本書「手順」 |
| 結果 | 本書「結果」。2026-12-29 にエミュレータで実施 |

---

## 検証の考え方

アプリにはまだ実センサーでの収集がない（Issue #8）。そこで、確認用画面から**合成イベント**を作り、収集の代わりにする。

```
[確認用画面] --合成イベント--> [端末内のキュー（Drift の queued_events）]
                                      |
                  再送（起動時・通信復帰・前面復帰・前面で1分ごと・手動）
                                      v
          [API: PUT /sessions/...] --> [PostGIS: walk_sessions / location_events / step_events]
```

「合成イベントを作成」を1回押すと、3分間の散歩が1つ、キューに入る。

| 種類 | 件数 | 内容 |
| --- | --- | --- |
| セッション | 1 | 3分前に開始 |
| 位置 | 6 | 開始の30秒後から30秒おき。東京駅付近の決まった経路、精度5m |
| 歩数 | 3 | 開始から1分ごとの3区間。104歩・112歩・108歩 |

**1回で10件**入る。時刻はすべて「今終わったところ」の3分間に収まり、API の入力規則（時刻はサーバーより5分を超えて先にならない、位置と歩数の区間はセッション開始より前にならない、歩数の区間は開始から分単位ちょうど、など）を満たす。値は実センサーのものではない。

### 画面の見方

| 表示 | 意味 |
| --- | --- |
| 未送信 `pending` | まだ送っていない。または送ろうとして失敗し、送り直しを待っている |
| 送信中 `sending` | 送信の最中。再起動のあとに残っていれば、起動時に未送信へ戻される |
| 送信済み `sent` | サーバーが受け入れた |
| 拒否 `rejected` | サーバーが「送り直しても直らない」と答えた（400、409 など）。「rejected を再キュー」で未送信へ戻すまで送らない |

「最近のイベント」には、**作成または送信を試みた時刻が新しい順**に、最大**20件**が並ぶ。1行に種類、ID の先頭8桁、状態と、時刻（「取得」はイベントの取得時刻、「追加」はキューに入れた時刻、「試行」は最後に送信を試みた時刻。端末の時刻で時:分:秒）が出る。「試行」は送信を試みたことのある行にだけ付く。送信を試みて失敗したことのある行には「失敗 N 回: 理由」が付く。のちに送信できた行は、理由が消えて、「送信済み」に「失敗 N 回」だけが付く。送信を試みた行は、試みた時刻が新しくなるので、古い行でも先頭に上がる。20件までなので、全体の件数は「キューの状態」で見る。

「今すぐ再送」を押すと、結果が画面に出る。

| 結果の表示 | 意味 |
| --- | --- |
| 送信できた | サーバーが受け入れ、送信済みにした件数 |
| 一時失敗（未送信のまま） | 通信できないなど、あとで送り直せば通るかもしれない失敗の件数。行は未送信のまま残る |
| 拒否 | 拒否にした件数 |
| 途中で打ち切りました | 一時失敗が出たので、残りを試さずに止めた。通信できないときは、先頭の1件で止まる |

### 再送のきっかけ

アプリが**前面にあるとき**、次のきっかけで再送が始まる。背面では自動の再送をしない。

- アプリの起動時
- 通信が戻ったとき（オフラインからオンラインへの変化）
- アプリが前面に戻ったとき
- 前面にいる間の1分ごと
- 「今すぐ再送」を押したとき

再送が一時失敗で途中で止まると、次の再試行まで待つ。待ち時間は最初は5秒で、止まるたびに倍にして（10秒、20秒…）、最大5分になる。一時失敗で止まらずに終わった再送のあとは、5秒に戻る。待っている間は、1分ごとの再送は動かない。通信が戻ったとき、アプリが前面に戻ったとき、「今すぐ再送」を押したときは、待たずにすぐ再送する。失敗の回数は、この自動の再試行でも増える。

---

## 手順

### 前提

| 項目 | 条件 |
| --- | --- |
| API と DB | `main`（Issue #7 のマージ済み）。Docker Desktop と go-task が使える |
| 端末 | Android エミュレータ、または開発 Mac と同じ Wi-Fi につながる Android 実機 |
| ビルド | デバッグビルド。平文 HTTP はデバッグビルドでしか許可していない |
| 時計 | 端末の日付と時刻は**自動設定**にしておく。サーバーより5分を超えて進んでいると、イベントが 400 で拒否される |

セットアップの詳細は[開発手順](../development.md)を参照する。

**`adb reverse` は使わない。** `adb reverse` で API へつなぐと、機内モードでも USB 経由で届いてしまい、オフラインにならない。エミュレータは `10.0.2.2`、実機は Wi-Fi 経由で Mac の LAN アドレスを使う。

### 1. API と DB を起動する

リポジトリのルートで、`main` を最新にしてから起動する。

```sh
task db:up
task db:migrate
task api:run          # このターミナルは開いたままにする。止めるときは Ctrl-C
```

別のターミナルで、API が動いていることと、今の件数を確認する。**この件数を控えておく**（空のDBなら0になる）。

```sh
curl -fsS http://127.0.0.1:8080/healthz
curl -fsS http://127.0.0.1:8080/readyz

docker compose exec -T db psql -U teku_dun -d teku_dun <<'SQL'
SELECT
  (SELECT count(*) FROM walk_sessions) AS sessions,
  (SELECT count(*) FROM location_events) AS locations,
  (SELECT count(*) FROM step_events) AS steps;
SQL
```

実機の場合は、API が Mac の外からも届くことを確かめる。API は既定で全インターフェース（`:8080`）で待ち受けるが、macOS のファイアウォールが止めていないか確認する。端末のブラウザで `http://<Mac の LAN アドレス>:8080/healthz` を開いて `{"status":"ok"}` が出ればよい。LAN アドレスは `ipconfig getifaddr en0` で分かる（Wi-Fi 以外のインターフェースを使っている場合は異なる）。

### 2. アプリを起動する

前回の検証でキューに行が残っていると件数が読みにくい。**キューを空にしたい場合**は、アプリのデータを消す。

```sh
adb shell pm clear dev.tekudun.app
```

エミュレータの場合:

```sh
task flutter:run API_BASE_URL=http://10.0.2.2:8080
```

実機の場合（`<LAN アドレス>` は上で調べた Mac のもの）:

```sh
task flutter:run API_BASE_URL=http://<LAN アドレス>:8080
```

起動すると、ヘルスチェック画面に `API is healthy` が出る。右上のリストのアイコンを押して、**イベントキュー画面**を開く。キューを空にしてあれば、件数はすべて0になる。

実機は **USB でつないだまま**操作する。機内モードにすると Wi-Fi が切れて、ワイヤレスデバッグも切れるためである。`adb reverse` を使わなければ、USB は開発ツールの接続にしか使われず、アプリの通信は Wi-Fi を通る。

### 3. 機内モードにする

画面の上端から下へスワイプして、クイック設定の「機内モード」をオンにする。エミュレータでは次のコマンドでもよい（古い Android では使えないことがある）。

```sh
adb shell cmd connectivity airplane-mode enable
```

### 4. オフラインで合成イベントを作る

イベントキュー画面で「合成イベントを作成」を**3回**押す。

期待すること:

- 未送信が **30** になる（1回ごとに10ずつ増える）
- 送信済みと拒否は変わらない
- 結果欄に「セッション 1 件、位置 6 件、歩数 3 件を未送信として追加しました。」と、セッション ID が出る
- 「最近のイベント」に、未送信の行が「追加」の時刻が新しい順に並ぶ。同じ回に作った行は「追加」が同じなので、「取得」の時刻が新しい順になる
- いちばん古いセッションの行に「失敗 N 回: 理由」が付き、先頭に上がっていてもよい。オフラインでも、前面では1分ごとに再送を試みて、失敗するためである

PostGIS の件数は、手順1で控えた値のまま変わらない（端末内にあるだけで、サーバーには届いていない）。

### 5. オフラインで再送を試す

「今すぐ再送」を押す。

期待すること:

- 結果が「送信できた: 0 件」「一時失敗（未送信のまま）: 1 件」「拒否: 0 件」になり、「途中で打ち切りました」が出る
- 未送信は **30** のまま（失敗した行も、未送信として残る）
- 「最近のイベント」の先頭に、いちばん古いセッションの行が上がり、「試行」の時刻と、「失敗 N 回: connectionError: …」のような理由が付く。失敗として記録されるのは、最初に送ろうとした1件だけ
- PostGIS の件数は変わらない

自動の再試行（5秒、10秒…）も同じ行を失敗させるので、失敗の回数は押した回数より多くてよい。

### 6. アプリを終了して、再起動する

機内モードのまま、アプリを完全に終了する。

```sh
adb shell am force-stop dev.tekudun.app
```

`adb` を使わない場合は、最近使ったアプリの一覧から、アプリを上へスワイプして消す。

そのあと、ホーム画面のアイコンからアプリを起動して、イベントキュー画面を開く。デバッグビルドは、`flutter run` を終えたあとも単独で起動できる。ヘルスチェック画面には、機内モードなので `Could not connect to the API.` が出る。これは想定どおりで、右上のアイコンからイベントキュー画面は開ける。

期待すること:

- 未送信が **30** のまま残っている（終了前と同じ。送信中は0）
- 「最近のイベント」の行が、終了前と同じ ID で並んでいる
- 起動直後の再送も失敗するので、先頭の行の失敗の回数が増えていてよい
- PostGIS の件数は変わらない

### 7. 通信を戻す

アプリを**前面に出したまま**、機内モードをオフにする。

```sh
adb shell cmd connectivity airplane-mode disable
```

**何も押さずに待つ。** 通信が戻ったことを検知して、自動で再送が始まるはずである。実機は Wi-Fi につながり直すまで数秒かかる。**機内モードをオフにしてから、送信済みが30になるまでの秒数を記録する。**

期待すること:

- 送信済みが **30**、未送信が **0**、拒否が **0** になる
- 通信復帰が検知されれば、すぐに再送が始まり、数秒から十数秒で終わる想定である
- 通信が戻った直後の1回目が失敗した場合（Wi-Fi がまだ使えないなど）は、次の試行が、それまでに延びた待ち時間（5秒から倍々、最大5分）のあとになる。オフラインで失敗を重ねた時間が長いほど、待ち時間は長い
- 通信復帰が検知されなかった場合も、予約されている再試行（最大5分後）で送られる。送信済みになるまで5分近くかかったときは、通信復帰の検知が効いていなかった可能性がある。記録に残す
- 5分待っても変わらないときは、「今すぐ再送」を押し、結果の表示と、行に付いた失敗の理由を記録する

### 8. PostGIS で確認する

リポジトリのルートで実行する。

**件数。** 手順1で控えた値に、セッションは **+3**、位置は **+18**、歩数は **+9** になる。

```sh
docker compose exec -T db psql -U teku_dun -d teku_dun <<'SQL'
SELECT
  (SELECT count(*) FROM walk_sessions) AS sessions,
  (SELECT count(*) FROM location_events) AS locations,
  (SELECT count(*) FROM step_events) AS steps;
SQL
```

**直近のセッション。** 先頭の3行が今回のセッションで、どれも `locations` が **6**、`steps` が **3** になる。`session_id` の先頭8桁は、画面の「最近のイベント」にある ID と一致する（一覧は20件までなので、古い行は載らない）。

```sh
docker compose exec -T db psql -U teku_dun -d teku_dun <<'SQL'
SELECT
  s.id AS session_id,
  s.start_datetime,
  (SELECT count(*) FROM location_events l WHERE l.session_id = s.id) AS locations,
  (SELECT count(*) FROM step_events e WHERE e.session_id = s.id) AS steps
FROM walk_sessions s
ORDER BY s.received_at DESC
LIMIT 5;
SQL
```

**最新のセッションの中身。** 位置は30秒おきの6行（緯度 35.6813〜35.6828、経度 139.7671〜139.7681、精度 5）、歩数は1分ごとの3行（104・112・108歩、`revision` は 1）になる。時刻はすべてセッションの `start_datetime` から3分以内に収まる。

```sh
docker compose exec -T db psql -U teku_dun -d teku_dun <<'SQL'
SELECT id, recorded_at,
       ST_Y(position::geometry) AS latitude,
       ST_X(position::geometry) AS longitude,
       accuracy_m
FROM location_events
WHERE session_id = (SELECT id FROM walk_sessions ORDER BY received_at DESC LIMIT 1)
ORDER BY recorded_at;

SELECT id, start_datetime, end_datetime, steps, revision
FROM step_events
WHERE session_id = (SELECT id FROM walk_sessions ORDER BY received_at DESC LIMIT 1)
ORDER BY start_datetime;
SQL
```

### 9. 二重送信の確認

再送が、同じイベントを二重に登録しないことを確認する。

**9-1. 送信済みのものを、アプリが送り直さない。** 画面で「今すぐ再送」を押す。「送信できた: 0 件」になり、送信済みが30のまま変わらない。PostGIS の件数（手順8）も変わらない。

**9-2. 同じイベントを送り直しても、行が増えず、受信時刻も変わらない。** アプリが同じイベントを送り直した場合と同じことを、`curl` で行う。まず、テーブルごとの件数と、いちばん新しい受信時刻を控える。

```sh
docker compose exec -T db psql -U teku_dun -d teku_dun <<'SQL'
SELECT 'walk_sessions' AS table_name, count(*) AS row_count, max(received_at) AS latest_received_at
FROM walk_sessions
UNION ALL
SELECT 'location_events', count(*), max(received_at) FROM location_events
UNION ALL
SELECT 'step_events', count(*), max(last_received_at) FROM step_events
ORDER BY 1;
SQL
```

行が追加されても更新されても、受信時刻はその時点の時刻になるので、件数か、いちばん新しい受信時刻のどちらかが変わる（歩数は最終受信時刻 `last_received_at` を見る）。

次に、最新のセッション、位置、歩数を1件ずつ、保存済みと同じ内容で送り直す `curl` のコマンドを出力する。

```sh
docker compose exec -T db psql -U teku_dun -d teku_dun -tA <<'SQL'
SELECT format('curl -sS -o /dev/null -w "%%{http_code}\n" -X PUT http://127.0.0.1:8080/sessions/%s -H ''Content-Type: application/json'' -d ''{"start_datetime":"%s"}''',
  id, to_char(start_datetime AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'))
FROM walk_sessions ORDER BY received_at DESC LIMIT 1;
SELECT format('curl -sS -o /dev/null -w "%%{http_code}\n" -X PUT http://127.0.0.1:8080/sessions/%s/locations/%s -H ''Content-Type: application/json'' -d ''{"recorded_at":"%s","latitude":%s,"longitude":%s,"accuracy_m":%s}''',
  session_id, id, to_char(recorded_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'), ST_Y(position::geometry), ST_X(position::geometry), accuracy_m)
FROM location_events ORDER BY received_at DESC LIMIT 1;
SELECT format('curl -sS -o /dev/null -w "%%{http_code}\n" -X PUT http://127.0.0.1:8080/sessions/%s/steps/%s -H ''Content-Type: application/json'' -d ''{"start_datetime":"%s","end_datetime":"%s","steps":%s,"revision":%s}''',
  session_id, id, to_char(start_datetime AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'), to_char(end_datetime AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'), steps, revision)
FROM step_events ORDER BY first_received_at DESC LIMIT 1;
SQL
```

出力された3行をそのままターミナルに貼って実行する。

期待すること:

- 3つとも `204` が返る（`409` などのエラーにならない）
- 上の SQL をもう一度実行する。**件数も、いちばん新しい受信時刻も、送り直す前と同じ**

**9-3.（任意）送信の途中で強制終了する。** 送信中に止まった行は、起動時に未送信へ戻されて、もう一度送られる。サーバーが受け入れたのに、端末が送信済みにできなかった行は、こうして送り直される。

1. 機内モードをオンにして、合成イベントを20回作る（200件）
2. 次のコマンドで、機内モードをオフにして数秒後に強制終了する。数秒は、送信の途中に当たるよう調整する

   ```sh
   adb shell cmd connectivity airplane-mode disable && sleep 4 && adb shell am force-stop dev.tekudun.app
   ```

3. 強制終了した時点の PostGIS の件数を控える（送信の途中なら、全件には届いていない）
4. アプリを起動し、イベントキュー画面を開く

期待すること: 拒否が0のまま、全件が送信済みになる。PostGIS の件数が、手順9-2 までの件数に、セッション +20、位置 +120、歩数 +60 を足した値ちょうどになる。

### 10.（任意）rejected と再キュー

サーバーが拒否したイベントを、画面から未送信へ戻せることを確認する。拒否は、端末の時計をわざと進めると起こせる。

1. 端末の日付と時刻の自動設定をオフにして、時刻を**10分進める**
2. 「合成イベントを作成」を1回押し、「今すぐ再送」を押す
3. セッションが `HTTP 400` で拒否される。拒否が1、未送信が9になる（セッションが拒否されると、その位置と歩数は送らずに残す）
4. 日付と時刻を**自動設定に戻す**
5. 手順2の作成から**5分以上**待つ。5分たつと、10分進めて作った時刻も、サーバーの時刻より5分以内に収まる
6. 「rejected を再キュー」を押す。「rejected の 1 件を未送信に戻しました。」が出る
7. 「今すぐ再送」を押す。送信済みが10増える

### うまくいかないとき

| 症状 | 確認すること |
| --- | --- |
| 機内モードでも送信済みになる | `adb reverse` を使っていないか。端末の Wi-Fi が機内モードのあとで入っていないか |
| 拒否になる | 行の「失敗 N 回」の理由を見る。`HTTP 400` なら、端末の時計がサーバーより5分を超えて進んでいないか |
| 「キューを読み込めません」と `no such column` などが出る | 古い定義の DB が端末に残っている。`adb shell pm clear dev.tekudun.app` でアプリのデータを消す |
| 「今すぐ再送」で `The API base URL is invalid.` が出る | `flutter run` を直接実行して、`--dart-define=API_BASE_URL=…` を付けなかった。付けて起動し直すか、`task flutter:run` を使う（`API_BASE_URL` を省いても、エミュレータ用の `http://10.0.2.2:8080` が渡される） |
| 通信が戻っても送信済みにならない | 画面の結果欄と、行の失敗の理由を見る。API が動いているか（手順1の `curl`）、実機は LAN アドレスに届くか |

---

## 結果

2026-12-29 にエミュレータで手順1〜10を実施し、すべて期待どおりだった。画面の件数と結果は実施者が目視で確認し、PostGIS の件数と受信時刻は SQL で確認した。

### 実施条件

| 項目 | 記入欄 |
| --- | --- |
| 実施日 | 2026-12-29 |
| 実施者 | yukifoll |
| 端末 | エミュレータ（AVD `medium_phone`、Android 16 / API 36、`sdk_gphone64_arm64`） |
| 接続先（`API_BASE_URL`） | `http://10.0.2.2:8080` |
| アプリのビルド | `ae46572`（デバッグビルド）、Flutter 3.47.1 |
| API | `ae46572` と同じブランチ（サーバーのコードは main `5421963` と同じ） |
| 手順1で控えた件数 | 0 / 0 / 0 |

### 受け入れ条件との対応

| 受け入れ条件 | 確認した手順 | 結果 |
| --- | --- | --- |
| イベントに一意ID、取得時刻、送信状態を持たせ Drift へ保存できる | 手順4、8 | 確認できた |
| オフライン中とアプリ再起動後も未送信イベントが残る | 手順5、6 | 確認できた |
| 通信復帰時に未送信イベントを再送できる | 手順7、8 | 確認できた |
| 成功時は送信済み、失敗時は未送信として保持する | 手順5、7 | 確認できた |
| 再送で二重登録されない | 手順9 | 確認できた |

### 手順ごとの記録

| 手順 | 期待 | 実際 | 判定 |
| --- | --- | --- | --- |
| 4 作成（3回） | 未送信 30 | 期待どおり | 成功 |
| 5 オフラインの再送 | 一時失敗 1、未送信 30、PostGIS 変化なし | 期待どおり | 成功 |
| 6 再起動 | 未送信 30 のまま、PostGIS 変化なし | 期待どおり | 成功 |
| 7 通信復帰 | 送信済み 30、未送信 0、拒否 0 | 期待どおり | 成功 |
| 7 送信済みになるまでの秒数 | 検知が効けば数秒から十数秒。効かなくても最大5分 | 10秒未満 | 成功 |
| 8 PostGIS の件数 | 手順1の値に +3 / +18 / +9 | 期待どおり | 成功 |
| 8 最新のセッション | 位置6、歩数3 | 期待どおり | 成功 |
| 9-1 アプリの送り直し | 送信できた 0、件数変化なし | 期待どおり | 成功 |
| 9-2 同じ内容の送り直し | 204 が3つ、件数と最新の受信時刻が変化なし | 期待どおり | 成功 |
| 9-3（任意）強制終了 | 拒否 0、PostGIS の件数が作成数と一致 | 期待どおり。この回の受信は 15:52:13 と 15:52:43〜45（日本時間）に分かれており、強制終了の前後に分けて届いた | 成功 |
| 10（任意）rejected と再キュー | 拒否 1 から、再キューで送信済み +10 | 期待どおり | 成功 |

検証の後の PostGIS の件数は sessions 24 / locations 144 / steps 72 だった。これは手順4（3回）、9-3（20回）、10（1回）で作った散歩の合計（セッション 24、位置 144、歩数 72）とちょうど一致し、24件のセッションのどれにも位置6件と歩数3件がそろっていた。

### 気づいたこと

- 実機での確認はしていない。エミュレータの機内モードで通信が切れることは確かめたが、実機の Wi-Fi 経由の経路は、Android 実機での評価（#11）で確認する。
- FVM が入っていない環境では、`task flutter:run FLUTTER=flutter API_BASE_URL=http://10.0.2.2:8080` のように `FLUTTER=flutter` を付けて、PATH の Flutter で起動した（今回は 3.47.1。`.fvmrc` の 3.47.0 とは異なる）。
