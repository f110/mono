# scanfiler — 設計ドキュメント

Status: Draft

## 1. 目的とスコープ

ScanSnap Cloud が Dropbox に保存したスキャン済み PDF を整理する。

- PDF に OCR をかけ直し、検索できるテキスト層を埋め込む
- 書類の発行年月日と書類名から `20200101_支払い明細書.pdf` 形式のファイル名を付ける。発行年月日が読み取れない場合はスキャン日を使う
- 発行年 (発行年月日が読み取れない場合はスキャン年) のフォルダに移動する

ScanSnap Cloud もファイル名を付けるが時折間違っており、人間が直している。scanfiler はこの修正の手間を減らすことを目的にする。

実行環境は Mac。処理はリアルタイムである必要はなく、数日遅れてもよい。
書類の内容を送ってよい外部サービスはさくらのAI Engine だけで、OCR はローカルで行う。

スコープ外: 書類の検索 UI、通知、ScanSnap Cloud の設定。

## 2. 全体構成

```
  ┌──────────────── scanfiler run ────────────────┐
  │  1. 一覧        ── Dropbox API (/ScanSnap)      │
  │  2. ダウンロード ── Dropbox API                  │
  │  3. OCR         ── ocrmypdf + Apple Vision     │
  │  4. 情報抽出    ── さくらのAI Engine            │
  │  5. 名前決定                                    │
  │  6. アップロード ── Dropbox API (upload)         │
  │  7. 元の削除    ── Dropbox API (delete)         │
  └────────────────────────────────────────────────┘
```

- 1 回の実行で監視フォルダにあるファイルをすべて処理して終了する。常駐はしない。定期起動の方法は未定 (§10)
- 同時に複数の `scanfiler run` が動かないように、実行中は `~/.config/scanfiler/run.lock` を `flock` でロックする。
  ロックが取れなければ何もせずに終了する。同じファイルを二重に処理して整理先に重複を作らないため
- 状態は持たない。処理が終わったファイルは監視フォルダからなくなるので、監視フォルダにあるファイルが未処理のファイルになる。
  cursor や処理済みの記録を持つ必要がない
- Dropbox のファイルはローカルの同期フォルダ (`~/Library/CloudStorage/Dropbox`) ではなく Dropbox API で読み書きする。
  同期フォルダは macOS のプライバシー保護でアクセスの許可が必要になり、オンラインのみのファイルは手元にないことがあるため

### 2.1 パッケージ構成

| パス | 提供するもの |
|---|---|
| `go/cmd/scanfiler` | エントリポイント。サブコマンド `login` / `run` / `eval` |
| `go/scanfiler` | 1 ファイルの処理 (OCR・情報抽出・名前決定・保存) と精度評価 |
| `go/dropbox` | Dropbox API のクライアント。scanfiler 以外からも使える汎用クライアントにする |
| `go/sakuraai` | さくらのAI Engine のチャット生成 API のクライアント |

外部コマンドとして `ocrmypdf` に依存する。

## 3. Dropbox

### 3.1 フォルダ

| 用途 | パス |
|---|---|
| 監視フォルダ | `/ScanSnap` |
| 整理先 | `/書類/<YYYY>` (例: `/書類/2026`) |
| 要確認 | `/ScanSnap/要確認` |

- 監視フォルダは直下のファイルだけを対象にする (`recursive: false`)。要確認フォルダを監視フォルダの下に置いても処理対象にならない
- 対象は拡張子が `.pdf` のファイルだけにする
- 整理先の年フォルダがなければアップロード時に作る (`files/upload` は親フォルダを作る)

### 3.2 API

使うエンドポイントは次の 5 つだけなので、SDK は使わずに `go/dropbox` に必要な分だけ実装する。

| エンドポイント | 用途 |
|---|---|
| `files/list_folder` / `files/list_folder/continue` | 監視フォルダと整理先の一覧。`has_more` の間 continue する |
| `files/download` | PDF の取得 |
| `files/upload` | OCR 後の PDF を整理先・要確認に保存する。`mode: add`、`autorename: false` |
| `files/delete_v2` | 元のファイルの削除。`parent_rev` に一覧で得た `rev` を指定し、処理中に変更されたファイルを消さない |
| `files/move_v2` | OCR に失敗したファイルの要確認への移動。`autorename: false` |

### 3.3 認証

- Dropbox アプリは Scoped access、Full Dropbox にする。監視フォルダと整理先が App フォルダの外にあるため
- スコープは `files.metadata.read` / `files.content.read` / `files.content.write`
- `scanfiler login` で OAuth 2.0 の PKCE フロー (`token_access_type=offline`) を行い、refresh token を保存する。
  PKCE を使うのは client secret を手元に置かずに済むため。リダイレクトは使わず、ブラウザに表示された認可コードを貼り付ける
- access token の更新は `golang.org/x/oauth2` に任せる

## 4. 処理の流れ

監視フォルダのファイルを 1 つずつ順に処理する。並列にしないのは、1 回の実行で処理する量が少なく、OCR が CPU を使うため。

1. `files/download` で一時ディレクトリに保存する。Dropbox の元のファイルはそのまま残る
2. OCR をかける (§5)。テキスト層を作り直した PDF と、認識したテキスト (sidecar) を得る
3. sidecar のテキストから発行年月日と書類名を抽出する (§6)
4. ファイル名と整理先を決める (§7)
5. OCR 後の PDF を `files/upload` で整理先に保存する
6. `files/delete_v2` で元のファイルを削除する

元のファイルは 6 まで変更しない。5 が終わるまでは監視フォルダに元のまま残るので、途中で失敗しても次回の実行でやり直せる。
削除した元のファイルは Dropbox の削除済みファイルから復元できる。

### 4.1 失敗時

| 失敗 | 扱い |
|---|---|
| Dropbox API・さくらのAI Engine の通信エラー、5xx、レート制限 | そのファイルの処理をやめて監視フォルダに残す。次回の実行で再処理する |
| `ocrmypdf` が失敗した | 元のファイルを `files/move_v2` で要確認に移動する |
| 抽出結果が検証 (§6.4) を通らない | OCR 後の PDF を元のファイル名で要確認に保存し、元のファイルを削除する |

- OCR の失敗は壊れた PDF など入力が原因で、再実行しても直らないため要確認に移す
- 5 の後に 6 で失敗すると、元のファイルが監視フォルダに残り、次回の実行で整理先に連番付きの重複ができる。
  6 の失敗はエラーとしてログに出す
- 要確認のファイルは人間が名前を付けて整理先に移動する

## 5. OCR

ocrmypdf に、OCR エンジンを Apple Vision に差し替えるプラグイン (ocrmypdf-appleocr) を組み合わせる。

```
ocrmypdf --ocr-engine appleocr --redo-ocr -l jpn+eng \
  --appleocr-recognition-mode accurate \
  --output-type pdf --optimize 0 \
  --sidecar <text> <input> <output>
```

- `--ocr-engine appleocr`: プラグインはインストールするとエントリポイントで読み込まれるので `--plugin` は指定しない (指定すると二重登録でエラーになる)。
  既定の `auto` は Apple Vision を選ぶとは限らないので明示する
- Apple Vision にするのは、日本語の認識精度が Tesseract より高く、ローカルで動くため。
  ScanSnap Cloud のテキスト層 (Tesseract と同じ `GlyphLessFont` 方式) と比べて、表の数字や罫線の誤認識がなくなることをサンプルで確認した
- `--redo-ocr`: ScanSnap Cloud が埋め込んだ見えないテキストを捨てて作り直す。ページ画像はそのまま使う。
  `--force-ocr` はページを画像にし直すので使わない
- `--output-type pdf` と `--optimize 0`: スキャン画像を再圧縮しない。PDF/A にする必要はない
- `--appleocr-recognition-mode accurate`: サンプルで精度を確認したモード。プラグインの既定は `livetext` で、精度の比較はしていない
- `--sidecar`: 認識したテキストを情報抽出 (§6) の入力に使う。PDF からテキストを取り出し直す必要がなくなる

ocrmypdf とプラグインは同じ Python 環境に入れる必要がある。ocrmypdf とプラグインが依存する pyobjc は MacPorts で入れ、MacPorts にないプラグインだけを同じ Python の user site に pip で入れる。

```
sudo port install ocrmypdf py314-pyobjc py314-pip
/opt/local/bin/python3.14 -m pip install --user --no-deps ocrmypdf-appleocr
```

## 6. 書類情報の抽出

### 6.1 モデル

さくらのAI Engine の OpenAI 互換 API (`https://api.ai.sakura.ad.jp/v1/chat/completions`) を使う。

- 既定のモデルは `gpt-oss-120b`。sidecar のテキストだけを入力にするので画像入力は要らない。
  画像入力に対応するモデルはすべてプレビュー提供で、予告なく終了することがあるため
- モデル名は設定で変えられるようにする。精度評価 (§9) でモデルを比べる
- さくらのAI Engine のクライアントは `go/sakuraai` に置く。使うのはチャット生成の 1 エンドポイントだけなので SDK は使わない

### 6.2 入力

- system プロンプト: 抽出する項目の定義と出力形式
- 既存の書類名の一覧: 整理先 (`/書類` 以下すべて) のファイル名から日付の prefix・連番・拡張子を除いて重複をなくしたもの。
  同じ種類の書類に同じ名前を付けるため。ファイル名だけを使い、既存の書類の中身は送らない
- 処理するファイルの sidecar のテキスト

### 6.3 出力

`response_format` に JSON Schema を指定する。

| フィールド | 型 | 内容 |
|---|---|---|
| `issued_date` | string (`YYYY-MM-DD`) か null | 発行年月日。和暦は西暦に直す。読み取れなければ null |
| `issued_date_text` | string か null | 発行年月日の根拠になった記載をテキストからそのまま抜き出したもの |
| `title` | string | 書類名。既存の書類名に同じ種類のものがあればそれを使う |

- 発行年月日は発行日・作成日・請求日など書類が発行された日で、支払期限・対象期間・入庫日などの他の日付は含めないと system プロンプトに書く。
  1 枚の書類に複数の日付が載っていることが多いため (サンプルの納品請求書には発行日のほかに入庫日・車検満了日・初度登録年月がある)

### 6.4 検証

モデルごとに `response_format` に対応しているかがドキュメントにないので、出力はこちらで検証する。検証を通らなければ要確認にする (§4.1)。

- JSON として読めて、スキーマに合う
- `issued_date` が日付として正しく、スキャン日より後ではない。発行前の書類はスキャンできないため
- `issued_date` があるとき、`issued_date_text` が sidecar のテキストに含まれる (空白を除いて比べる)。テキストにない日付を作っていないことを確かめる
- `title` が空でない

## 7. ファイル名と整理先

### 7.1 日付

1. `issued_date`
2. `issued_date` が null のときはスキャン日。PDF の `CreationDate` を使い、なければ Dropbox の `server_modified` を使う

`CreationDate` は ScanSnap Cloud が UTC で設定しているので、Asia/Tokyo に変換してから日付にする。

### 7.2 名前

- `<YYYYMMDD>_<書類名>.pdf`
- 書類名は Unicode の NFC に正規化する。NFD が混ざると見た目が同じ別の名前になるため
- 書類名の `/` `\` `:` `*` `?` `"` `<` `>` `|` と制御文字は `_` に置き換え、前後の空白を除く
- ファイル名は Dropbox の上限 (255 バイト) を超えないように書類名を切り詰める

### 7.3 整理先

- `/書類/<日付の年 (YYYY)>/`
- 同じ名前のファイルがあれば `_2`、`_3` … と連番を付ける (`20200101_支払い明細書_2.pdf`)。
  `files/upload` が衝突 (`path/conflict`) を返したら次の番号でアップロードし直す。事前の一覧とアップロードの間に他から作られた場合も衝突で検出できる

## 8. 設定と実行

### 8.1 設定ファイル

`~/.config/scanfiler/config.cue` (パーミッション 0600)

```cue
dropbox: {
	app_key:    "..."
	token_file: "~/.config/scanfiler/token.json"
}
folders: {
	watch:   "/ScanSnap"
	archive: "/書類"
	review:  "/ScanSnap/要確認"
}
sakura: {
	api_key: "..."
	model:   "gpt-oss-120b"
}
ocrmypdf: "/path/to/ocrmypdf"
```

| フィールド | 内容 |
|---|---|
| `dropbox.app_key` | Dropbox アプリのキー |
| `dropbox.token_file` | refresh token の保存先。既定は `~/.config/scanfiler/token.json` |
| `folders.watch` / `folders.archive` / `folders.review` | §3.1 のパス |
| `sakura.api_key` | さくらのAI Engine の API キー |
| `sakura.model` | モデル名。既定は `gpt-oss-120b` |
| `ocrmypdf` | `ocrmypdf` のパス。既定は `PATH` から探す |

- スキーマ (`schema.cue`) をバイナリに embed し、`cuelang.org/go` で設定ファイルと unify して検証する。`go/build/internal/config` と同じ方法にする
- 既定値はスキーマに書く
- refresh token は `scanfiler login` が書き込むもので人間は編集しないので、設定ファイルとは分けて JSON で保存する

### 8.2 ログ

ログは標準出力に書く。

### 8.3 dry-run

`scanfiler run --dry-run` は 1〜4 だけを行い、決めたファイル名と整理先を出力する。Dropbox には書き込まない。

## 9. 精度評価

`scanfiler eval` で、人間が名前を直した整理済みのファイルを正解として精度を測る。

- `/書類/<YYYY>` のファイルをダウンロードし、§5・§6・§7.1・§7.2 を行って、付けたファイル名と実際のファイル名を比べる。Dropbox には書き込まない
- 日付の一致と書類名の一致を別々に数える。書類名の一覧 (§6.2) からは評価するファイル自身の名前を除く
- 結果は 1 ファイル 1 行の TSV (パス・正解・推定・一致) で出力する
- `--model` でモデルを変えて比べられるようにする
- さくらのAI Engine の無償枠 (月 3,000 リクエスト) を使うので、`--limit` で件数を絞れるようにする

## 10. 未決事項

- 定期起動の方法。起動や動作の様子が見えない launchd は使わない
- ocrmypdf-appleocr を使うときに Tesseract と Ghostscript のインストールが必要か
- 作り直したテキスト層の日本語で Spotlight と Dropbox の検索がヒットするか
- `gpt-oss-120b` が `response_format` の JSON Schema に従うか
