# Codexel — 設計ドキュメント

Status: Draft
Refs: #121, #122

## 1. 目的とスコープ

ローカルで動いているコーディングエージェントと、エージェントが作業するリポジトリをブラウザから管理する。

- エージェントは herdr か herdr-core (Herdr.app) の中で動いているので、そこから見つけて操作する
- リポジトリの管理・操作は lightjj の UI/操作体系を再実装する
- リポジトリブラウザからコードレビューできる。レビューは crit の機能を踏襲する。crit とのファイル形式の互換は持たない
- コードに加えてコミットメッセージもレビューできる
- コミットとエージェントを `Agent` / `Agent-Session` Trailer で紐付ける
- jj-pr の PR 作成を UI から実行できる

ソフトウェアは 1 バイナリで、フロントエンドを embed し、起動するだけで完全に動作する。lightjj・crit・jj-pr のバイナリには依存しない。
外部コマンドとして依存するのは `jj` と `gh` (トークン取得のみ) で、herdr と herdr-core にはソケット API で接続する。コードナビゲーション (§4.5) は `gopls` があれば使える。

スコープ外: 認証。

## 2. 全体構成

```
  Browser (React SPA, embed)        Agent (Claude Code 等)
     │  Connect API                    │  MCP (§5.4)
     ▼                                 ▼
  ┌──────────────────────── codexel (1 binary) ────────────────────────┐
  │  agent      ── herdr socket API (~/.config/herdr/herdr.sock)       │
  │             ── herdr-core API (~/.local/state/herdr-core/...)      │
  │  repo       ── jj CLI (command builder + parser)                   │
  │  review     ── SQLite (~/.config/codexel/codexel.db)               │
  │  pr         ── jj-pr のロジック (go/jujutsu に切り出す) ── GitHub API │
  └────────────────────────────────────────────────────────────────────┘
```

- フロントエンドとの通信は Connect API に統一する。lightjj の SSE (`/api/events`) に相当する変更通知は server streaming RPC にする
- 状態は持たないことを基本にする。jj のリポジトリと herdr のセッションを正とし、Codexel が持つのは設定ファイル (§4.1)、
  レビュー (§5.1)、Codexel から作成した PR (§7.3) だけにする

### 2.1 パッケージ構成

パッケージは提供するもので分ける。

| パス | 提供するもの |
|---|---|
| `go/cmd/codexel` | エントリポイント。フラグ処理とサーバー起動、エージェントへの MCP の登録とフックのインストール (`setup`) |
| `go/codexel/server` | Connect API と MCP のハンドラ、静的ファイル配信 |
| `go/codexel/static` | embed したフロントエンド (`//go:embed`) |
| `go/codexel/review` | レビューの保存と、リビジョン書き換え時のコメントの追従 |
| `go/codexel/pullrequest` | Codexel から作成した PR の保存 |
| `go/codexel/database` | SQLite のスキーマ (protoc-ddl) と DAO、DB を開く時のマイグレーション |
| `go/herdr` | herdr ソケット API のクライアント。Codexel 以外からも使える汎用クライアントにする |
| `go/herdrcore` | herdr-core API のクライアント。`go/herdr` と同じく汎用クライアントにする |
| `go/claudecode` | Claude Code のトランスクリプトのリーダー。形式に依存するコードはここだけに置く |
| `go/lsp` | 標準入出力で通信する言語サーバーのクライアント。コードナビゲーション・セマンティックハイライト・構造パネル (§4.5) で gopls に使う |
| `go/jujutsu` | jj のコマンドビルダーと出力パーサー (log / diff / bookmark / op log ...) と、`go/cmd/jj-pr` から切り出した PR 作成ロジック (§7.1)。純粋関数と Runner に分ける |
| `proto/codexel` | API 定義 |
| `ts/apps/codexel` | フロントエンド (React + MUI + Connect、`ts/apps/issue` と同じ構成) |

`go/jujutsu` はリポジトリ内に既存のパッケージがないことを `bazel query` で確認してから作る。

### 2.2 画面の移動

ヘッダーのボタンの画面 (Agents / Repositories / Reviews / Pull Requests) にはキーでも移動できる。どの画面からでもマウスを使わずに移動できるようにするため。

| キー | 移動先 |
|---|---|
| `Alt+1` (macOS は `Option+1`) | Agents |
| `Alt+2` (macOS は `Option+2`) | Repositories |
| `Alt+3` (macOS は `Option+3`) | Reviews |
| `Alt+4` (macOS は `Option+4`) | Pull Requests |

- 移動先はヘッダーのボタンと同じにする。Repositories は最初のリポジトリを表示する
- どの画面でも同じ動作にするため、画面の操作に使う単キーと重ならない修飾キー付きのキーにする
- 数字はヘッダーのボタンの並び順にする。ブラウザのタブの切り替え (`Cmd/Ctrl+数字`) と同じく、並んだものを位置で選ぶ
- 修飾キーは `Alt` にする。`Cmd/Ctrl+数字` はブラウザがタブの切り替えに使うため
- macOS では `Option` で入力される文字が変わるので、`key` ではなく `code` (`Digit1` など) で判定する
- 修飾キー以外は単キーと同じ条件で無視する (`docs/ui-conventions.md`)。入力欄にフォーカスがある時も無視し、編集中の内容を失わないようにする
- 移動先の画面を表示している時は何もしない。表示中のリポジトリやレビューを切り替えないようにするため
- レビューの詳細からは `Alt+3` でレビューの一覧に移動する

### 2.3 データの保存

レビュー (§5.1) と PR (§7.3) は SQLite の `~/.config/codexel/codexel.db` に保存する。件数が増えても一覧で全件のファイルを読まないようにするため。
設定ファイル (§4.1) はユーザーが編集するものなので JSON のまま残す。

- スキーマはリポジトリのほかのデータベースと同じく protoc-ddl で `go/codexel/database/schema.proto` に定義する
- 起動時に protoc-ddl の `migrate.Run` でスキーマを適用してから DB を開く。Codexel は 1 つのバイナリで動くので、マイグレーションのコマンドを別に実行しない
- 以前のバージョンが JSON に保存したレビュー (`reviews/<review-id>.json`) と PR (`pullrequests.json`) は、起動時に DB に移す。
  DB から読み直した内容が JSON と一致することを確かめてからファイルを消し、一致しなければ起動を止めてファイルを残す

## 3. エージェント管理 (#123)

### 3.1 herdr との接続

herdr はソケット (`$HERDR_SOCKET_PATH`、既定 `~/.config/herdr/herdr.sock`) で JSON の request/response API を提供している
(protocol 22, `herdr api schema --json`)。CLI (`herdr agent ...`) を毎回起動せず、ソケットに直接接続する。
1 接続で処理されるリクエストは 1 つなので、リクエストごとに接続する。`events.subscribe` の接続はレスポンスの後もイベントを送り続ける。

| Codexel の機能 | herdr API |
|---|---|
| 一覧と状態表示 | `agent.list` + `events.subscribe`。`pane.created` / `pane.closed` / `pane.updated` / `pane.agent_detected` を購読し、状態の変化は各エージェントのペインを指定して `pane.agent_status_changed` を購読する (`pane_id` が必須) |
| 出力の閲覧 | `agent.read` (`source=recent`, `format=ansi`)。出力の変化は購読できないので、表示している間だけ定期的に再取得する |
| プロンプト送信 | `agent.prompt`。キー入力は `agent.send_keys` |
| エージェント起動 | 既存ペインを指定して `agent.start`。新しく起動する場合は `tab.create` / `pane.split` でペインを作ってから `agent.start`。ワークスペースを指定しない場合は `workspace.create` で作り、herdr のサーバーが動いていなければ `herdr server` を起動する |
| エージェント終了 | `pane.close` でエージェントのペインを閉じる。herdr に `agent.stop` 相当はなく、終了コマンドはエージェントの種類ごとに違うため。タブ・workspace の最後のペインなら herdr がタブ・workspace も閉じる。閉じる前に `agent.get` でエージェントが動いていることを確かめ、エージェントが終わった後のシェルのペインは閉じない。UI では確認ダイアログを出してから実行する |

`agent.list` が返すエージェントの情報のうち、Codexel が使うもの:

- `agent_session.agent` / `agent_session.value`: エージェントの種類とセッション ID。`Agent` / `Agent-Session` Trailer と突き合わせるキー (§6)
- `agent_status` (idle / working / blocked / done / unknown), `cwd`, `pane_id`, `workspace_id`, `tab_id`, `terminal_title_stripped`

エージェント画面の起動ダイアログでは、作業ディレクトリの候補として Codexel で開いているリポジトリ (§4.1) のパスを表示する (#200)。
候補にないディレクトリも入力でき、空なら herdr の既定になる。

### 3.2 herdr-core との接続

Herdr.app はターミナルを herdr-core (`hc`) で動かしている。herdr-core は herdr とは別のプログラムで API も違う。
Codexel はリクエストごとに herdr-core のソケットに接続できるかを確かめ、接続できれば herdr-core、できなければ herdr (§3.1) を使う。
どちらかを Codexel の後に起動しても使えるようにするため。

herdr-core はソケット (`$HC_SOCKET`、既定 `~/.local/state/herdr-core/default/default.sock`) で JSON-RPC 2.0 の API を提供している
(`hc schema`)。herdr と同じくリクエストごとに接続する。

herdr-core にはワークスペース・タブ・ペインがなく、単位はターミナル (`t1` 等) だけになる。

- エージェントは状態を報告している (`status` が null でない) ターミナルにする。Herdr.app のエージェントの定義と同じ
- `pane_id` はターミナルのアドレスにする
- ワークスペースは Herdr.app の space にする。Herdr.app は space を herdr-core のドキュメント `herdr-app` に保存しているので
  `doc.get` で読む。ワークスペースの名前は space の名前、名前がなければ space のフォルダにする
- ターミナルの space とタブはラベル `herdr.space` / `herdr.tab` から引く
- エージェントの種類とセッション ID はラベル `agent_session.agent` / `agent_session.value` から引く。herdr-core はセッション ID を知らないので、
  エージェントのフックでラベルを付ける。種類のラベルがなければ状態を報告しているアプリ (`status.app`。`claude-code` 等) にする
- 状態の単語は herdr と同じ (idle / working / blocked / done)

| Codexel の機能 | herdr-core API |
|---|---|
| 一覧と状態表示 | `terminal.list` + `events.subscribe`。全ターミナルを購読し、`heartbeat` 以外の通知を受けたら読み直す |
| 出力の閲覧 | `terminal.read`。ANSI の色は取れないのでテキストだけになる |
| プロンプト送信 | `terminal.send`。キー入力は `terminal.keys` (キーの名前は herdr と同じ) |
| エージェント起動 | `terminal.run` で種類の名前のコマンドを実行する。ラベル `herdr.space` に指定したワークスペース、`herdr.tab` に新しい ID を付けて Herdr.app に新しいタブとして表示させる。ワークスペースを指定しない場合は `herdr.space` も新しい ID にして新しい space にする。ID の形式は Herdr.app と同じ (`sp` / `tb` + 16 バイトの 16 進数) |
| エージェント終了 | `terminal.kill`。`terminal.get` で状態を報告していないターミナルは終了しない |
| フォーカス | `herdr-app do agent.focus --terminal <アドレス>`。herdr-core にはウィンドウがないため |

Claude Code では SessionStart のフックでラベルを付ける。フックの入力の `session_id` がセッション ID になる。

```sh
hc label "$HC_TERMINAL_ID" agent_session.agent=claude "agent_session.value=<session_id>"
```

- herdr-core のターミナルには `$HC_TERMINAL_ID` が渡される。`$HC_TERMINAL_ID` がないか jq、`hc` のどれかが PATH になければ何もしない
- `/clear` や resume でセッション ID が変わると SessionStart が再び呼ばれるので、ラベルも更新される
- サブエージェントの SessionStart (入力に `agent_id` がある) は無視する
- インストールは `codexel setup` (§9.3) で行う。スクリプトを `~/.claude/hooks/codexel-agent-session.zsh` に書き、
  `~/.claude/settings.json` の `hooks` の SessionStart に matcher `*` で登録する。登録の方法は Trailer のフック (§6.1) と同じ

pi では拡張 (§6.1) の `session_start` で同じラベルを付ける。種類は `pi`、セッション ID は `ctx.sessionManager.getSessionId()` にする。

- `/new` や `/resume` でセッションが変わると `session_start` が再び呼ばれるので、ラベルも更新される
- TUI (`ctx.mode` が `tui`) のセッションだけがラベルを付ける。同じターミナルでほかのプログラムが起動した pi がラベルを上書きしないようにするため。herdr の pi 統合と同じ条件
- `$HC_TERMINAL_ID` がないか `hc` が PATH になければ何もしない

### 3.3 リポジトリとの対応

エージェントの `cwd` からリポジトリ (§4.1) を引き、開いているリポジトリと対応付ける。リポジトリ画面にはそのリポジトリで動いている
エージェントを、エージェント画面には作業中のリポジトリを表示する。

### 3.4 出力の表示

`agent.read` の ANSI 出力をブラウザで表示する。ターミナルエミュレーション (xterm.js 等) は持たず、ANSI の色だけを解釈して表示する。
直接の操作が必要な場合は herdr にフォーカスを移す (`agent.focus`)。

## 4. リポジトリ管理 (#125)

lightjj v1.40.0 の UI/操作体系を再実装する。lightjj は Go バックエンドが `jj` CLI を実行し、Svelte の SPA が表示する構成で、
Codexel も同じく `jj` CLI を実行する (jj をライブラリとして組み込む手段がないため)。

### 4.1 リポジトリの管理

- lightjj のタブに相当する。開くリポジトリは設定ファイル `~/.config/codexel/config.json` に書き、起動時に開く
- UI からリポジトリを開く・閉じる操作も設定ファイルを更新する
- herdr のエージェントの `cwd` にある jj リポジトリを候補として表示する
- jj の workspace は別のリポジトリとして開かず、リポジトリを持つ workspace (`.jj/repo` がディレクトリの workspace) を開く。workspace のパスを開いた場合も、エージェントの `cwd` が workspace の場合も同じ。workspace を別のリポジトリとして扱う必要がないため
- push していないコミットがあるリポジトリはタブの名前を `<name>*` と出す。リビジョングラフの bookmark (§4.2) と同じ表記にする
  - push していないコミットは `trunk()..@ ~ empty()` にする。開いている workspace の working copy (`@`) までのコミットを対象にする。
    空のコミットを除くのは、push した後も working copy に空のコミットが残るため
  - `trunk()` に remote bookmark がなければ出さない。デフォルトブランチの push の警告 (§4.2) と同じ
  - 表示していないタブは監視していないので、`RepositoryService.List` で判定し、リポジトリ画面で 5 秒ごとに読み直す

### 4.2 再実装する機能

lightjj の機能を次のとおり分類する。キーバインドは lightjj と同じにする。

| 分類 | 機能 | キー |
|---|---|---|
| リビジョングラフ | revset 入力、SVG の DAG、`@`/immutable/conflict/divergent の表示、各 workspace の working copy (`<name>@`)・bookmark・PR バッジ (§7.3)、`?change=` 等のリンク | `j`/`k`, `/`, `@`, `r` |
| 差分 | unified/split、シンタックスハイライト (テーマはアプリバーで選び、ローカルストレージに保存する)、単語単位の差分、コンテキスト展開、hunk 移動、Markdown・SVG プレビュー、画像差分、エディタで開く | `]`/`[`, `\|`, `m`, `f` |
| ファイル | リビジョン時点の全ファイルツリー、パス検索、ファイル履歴と 2 点比較、ファイルツリーのサイドバー (§4.5) | `F`, `T` |
| 変更操作 | new / edit / abandon / describe / commit / restore / squash / split (ファイル・hunk) / slide / undo | `n`, `e`, `c`, `s`, `S`, `J`/`K`, `u` |
| rebase | インライン rebase (`-r`/`-s`/`-b` × onto/after/before)、複数選択、megamerge | `R`, `M`, `Space` |
| bookmark | 一覧と同期状態 (ahead/behind/diverged/conflict)、set/move/advance/delete/forget/track/untrack | `2`, `b`, `B` |
| git | fetch / push (ストリーミング出力) | `f`/`p` (修飾キー付き), `g` |
| 履歴 | op log (undo/restore)、evolog とステップごとの差分 | `4`/`O`, `5`/`E` |
| divergence | divergent なコミットの比較と解決 | — |
| workspace | 一覧 / add / remove / forget / rename / stale の復旧 | `w` |
| その他 | コマンドパレット (Cmd+K)、jj alias の実行、設定 | — |

差分の長い行は、unified 表示では横スクロールし、split 表示ではセルの幅で折り返す。
split 表示で横スクロールすると左右の列の境界が行ごとにずれ、切り詰めると本文が読めなくなるため。

リビジョングラフ・bookmark 一覧・op log・workspace 一覧・ファイルブラウザ (§4.5) は、キーに加えて左ペイン上部のタブでも切り替えられる。

レビュー画面などからブラウザバックでリポジトリ画面に戻った時は、最後に表示していたタブ (ファイルブラウザを含む) を表示する (#222)。
ファイルブラウザ (§4.5) と同じく、同じ URL の履歴の state に表示を持つ。表示を切り替えるたびに今のエントリの state を書き換える。
evolog は対象のリビジョンを state に持たないので戻さず、リビジョングラフを表示する。

リビジョングラフの bookmark は jjui (jj の `bookmarks` キーワード) と同じ形式で出す (#212)。
ローカルの bookmark と同じ名前のリモートの bookmark が同じリビジョンにある場合はローカルのものだけを出す。
ローカルの bookmark が tracking しているリモートの bookmark と違うリビジョンを指す場合は `<name>*` と出す。判定は jj の `synced()` で、tracking していないリモートの bookmark は対象にしない。

workspace 一覧では `d` で remove (`jj workspace remove`)、`f` で forget する (#175)。bookmark 一覧の `d` (delete) / `f` (forget) に合わせる。
作業を終えた workspace はディレクトリごと消す remove を使うことが多いので、選択中の行のボタンは Remove を Forget の前に置く。
remove は ignore されたファイルも消え、undo してもディレクトリは戻らないので確認ダイアログを出してから実行する。
remove・forget ともに Codexel で開いている workspace は対象にできない。開いているリポジトリのディレクトリや working copy がなくなるため。

Bazel のリポジトリの workspace を remove する時は、先にその workspace で `bazel clean --expunge` を実行して output base も消す。output base は workspace のパスごとに作られ、ディレクトリだけを消すと残り続けるため。

- workspace のルートに `MODULE.bazel` `REPO.bazel` `WORKSPACE.bazel` `WORKSPACE` のいずれかのファイルがあれば Bazel のリポジトリとみなす
- output base のパスは `.bazelrc` の `--output_user_root` などで変わるので、計算せず Bazel に消させる
- output base を消せなかった場合も workspace は remove し、エラーを remove の結果と一緒に表示する。output base はキャッシュで、残っても作業に影響しないため
- forget ではディレクトリが残り、引き続きビルドに使えるので消さない

リビジョングラフからも remove できる (#204)。working copy のリビジョンを見て消す対象を選べるため。
選択中のリビジョンの「⋯」メニューに、そのリビジョンを working copy にしている workspace ごとに「Remove the workspace `<name>`」を出す。
破壊的な操作なので Abandon と同じグループに赤字で置き、workspace 一覧と同じ確認ダイアログを出してから実行する。
表示しているリポジトリの workspace と、チェックで複数のリビジョンを対象にしている時は無効にする。
コマンドパレットにも同じ名前で出す。パレットには無効の表示がないので、メニューで無効になる workspace は出さない。forget はディレクトリが残り使う機会が少ないので workspace 一覧だけに置く。

リビジョンの詳細パネルの変更ファイルのサマリでは、コンフリクトしているファイルに `conflict` のチップを付け、ヘッダにコンフリクトしているファイルの数を出す (#166)。
親から引き継いだコンフリクトのようにそのリビジョンの差分に含まれないファイルも、変更ファイルの後に並べる。lightjj のファイル一覧と同じ。

リビジョンの詳細パネルの change ID の横のアイコンで change ID をクリップボードにコピーする (#177)。リビジョングラフでは `y` で選択中のリビジョンの change ID をコピーする。
詳細パネルの「⋯」メニューにも入れる。
lightjj にはコピーのキーがないので vim の yank に合わせる (`docs/ui-conventions.md`)。

push はダイアログでチェックしたローカルの bookmark を `jj git push --bookmark=exact:<name>` で push する (#203)。
引数なしの `jj git push` は `revsets.git-push` の範囲にある tracking 済みの bookmark しか push しないため、`@` の祖先でない bookmark や新しい bookmark を push できない。
候補は tracking しているリモートの bookmark と同期していないもの、tracking しているリモートの bookmark がないもの、削除したものとする。コンフリクトしているものは push できないので除く。
split のファイルの選択と同じく複数チェックして一度に push できる。初期状態は何もチェックしない。

デフォルトブランチをチェックした時、push する範囲に未レビューのエージェントのコミットがあればダイアログに警告とそのコミットを表示する (#205)。
エージェントのコミットは push 前のレビューを必須にするため。警告だけで push は止めない。
デフォルトブランチ以外は push 先 (PR など) でレビューされる可能性があるので対象にしない。

- デフォルトブランチは `trunk()` の remote bookmark の名前にする。jj-pr のベースブランチ (`jujutsu.DefaultBranch`) と同じ。
  GitHub には問い合わせない。`trunk()` に remote bookmark がなければ警告しない
- push する範囲は `trunk()..<ローカルの bookmark のコミット>` にする
- エージェントのコミットは `Agent` と `Agent-Session` の Trailer (§6.1) の両方があるコミットにする。リビジョングラフのバッジと同じ
- 未レビューは Approve のマーク (§5.3) がないコミットにする
- 判定は `ReviewService.ListUnreviewedCommits` で行う。チェックを変えるたびに問い合わせる

すべての操作はボタンでも実行できるようにする (#155)。iPad などのタッチ端末ではキーボード・コマンドパレットが使えないため。
キー・コマンドパレットはショートカットとして残す。長押しでメニューを開く操作は見つけにくいので使わない。
右クリックのメニューは使わない (#186)。右クリックのメニューの操作はすべてボタンでも実行でき、導線が重複するため。

| 操作 | ボタンの配置 |
|---|---|
| 選択中のリビジョンの操作 (new / edit / describe / abandon / split / rebase / squash / slide / bookmark / workspace の追加・remove / evolog / ファイル / レビュー / PR 作成) | 詳細パネルの change ID の行の右端の「⋯」ボタンで開くメニュー。ボタンを横に並べると詳細パネルの主役である説明と差分より目立つため。チェックがある場合はチェックしたリビジョンが対象になる (キーと同じ) |
| レビューの開始 (#202) | 「⋯」ボタンの左のアイコンボタン。頻繁に使うのでメニューを開かずに 1 回で開始できるようにする。他の操作との導線を揃えるためメニューにも残す。対象はメニューと同じ |
| 複数選択のチェック | 左ペインのタブの右の Select ボタンで選択モードに入り、グラフの各行にチェックボックスを出す。普段はグラフを狭くしないようにチェックボックスを出さない。Cancel・操作の実行・Esc でチェックを外して選択モードを終える |
| リポジトリ全体の操作 (commit / undo / fetch / push / `@` への移動 / 再読み込み / ローカルでマージするかの切り替え (§5.5) / alias) | revset 入力の右の「⋯」ボタンで開くメニュー。ボタンを並べると種類の違う操作の区別がつかず見づらいため |
| rebase / squash モード | モード中の警告バーにソース・ターゲット (squash は説明の結合) の切り替えと、実行・キャンセル。移動先は行のタップで選ぶ |
| bookmark の delete / forget / track / untrack、op log の revert / restore、workspace の remove / forget | 一覧の選択中の行 |
| 開いている workspace の rename / stale の復旧 | workspace 一覧の上部 |
| ファイルブラウザからログに戻る | 左ペイン上部の Revisions のタブ |
| working copy のファイルツリーのサイドバーの開閉 | revset 入力の左のトグルボタン。サイドバーを出す左端に置く |
| ファイルの内容の検索 (§4.5) | サイドバーのツリーの上の検索ボタン。検索するのはツリーのリビジョンのファイルなため |
| 構造パネル (§4.5) の開閉 | ファイルのタブのバーの右端の Close all の左。パネルはファイルのタブで開いたファイルの構造を表示するため |
| 差分の split 表示・Markdown と SVG のプレビュー・hunk 移動 | 右ペインの上部 (スクロールしない位置) |

### 4.3 再実装しない機能

- lightjj の annotation (change_id 単位のレビューコメント) とレビューモード (`v`): Codexel のレビュー (§5) に置き換える
- Doc mode (Markdown を ProseMirror で編集・コメント)
- SSH プロキシモード (`--remote`)
- エージェント向け HTTP API と `lightjj api` / `lightjj skill`: Codexel の MCP (§5.4) に置き換える
- テーマ (Ghostty 由来の 486 テーマ、dark/light の切り替え): ライトテーマだけにする
- `rg` による定義ジャンプ
- コンフリクト一覧、`:ours`/`:theirs`、3 ペインのマージエディタ: 使わないので廃止した (#183)
- ファイルのインライン編集 (`@` のみ)

### 4.4 状態の同期

lightjj と同じく jj の operation ID で変更を検知する。

- `.jj/repo/op_heads/heads/` を fsnotify で監視し、op ID が変わったら server streaming で通知する
- 定期的に `jj util snapshot` を実行して working copy の変更を取り込む
- 差分などの取得結果は commit ID をキーにキャッシュする (commit ID は内容のハッシュなので op が変わっても無効化不要)

### 4.5 ファイルブラウザ (#150)

§4.2 のファイル (`F`) を、リポジトリ内のファイルを読むためのビュワーにする。ファイルツリーはサイドバー (後述) に出し、タブで開いたファイルを Files のタブに表示する。
Go のファイルは gopls で定義・参照・実装へジャンプできる (後述のコードナビゲーション)。

- ファイルブラウザはリビジョングラフなどと同じく左ペイン上部の Files のタブで表示する。表示を切り替えた時にリポジトリ画面のタブのバーを置き換えないため
    - Files のタブにはファイルツリーを置かず、開いたファイルのタブと内容だけを置く
    - Files のタブは 2 ペインにしない。Files の表示中は右ペインを出さず、左ペインをサイドバーの右の幅いっぱいに広げる。
      開いたファイルのタブのバーは左ペインのタブのバーの下の 2 段目に置き、その下にファイルの内容を表示する
    - Files のタブを選ぶと前に開いていたファイルブラウザを表示する。まだ開いていなければリビジョングラフで選んだリビジョンのファイルを開く (`F` と同じ)
- 表示するのはリビジョングラフで選んだリビジョン (working copy なら `@`) の時点のファイルにする。`ListFiles` / `GetFile` は commit ID で呼ぶ
    - op ID が変わるたびに表示中のリビジョンの change ID を引き直し、書き換えられていれば最新の commit に切り替える。working copy の変更などが
      開いているファイルにも反映され、スクロール位置はそのまま残す
    - change ID が divergent になったり abandon された場合は commit を引けないので、それまでの commit のまま表示する
- リビジョンとレビューの差分のファイルのヘッダーの Open in Files ボタンで、差分の新しい側のリビジョンでそのファイルをファイルブラウザで開く。
  差分の展開では見られないファイル全体を読み、そこから別のファイルを開けるようにするため
    - レビューからはレビューのリポジトリのリポジトリ画面に移動して開く。ブラウザバックと同じく、履歴の state にファイルブラウザの位置を持たせて移動する
    - 削除されたファイルと、コミットメッセージには出さない。新しい側のリビジョンにファイルがないため
- ファイルは jj のストアから `jj file show` で読む。ファイルシステムは読まないので、symlink の先は読まない。`GetFile` はリポジトリの外を指す
  パス (絶対パスと `..` を含むパス) を jj を実行する前に拒否する。例外はコードナビゲーションで開くライブラリのファイル (後述) で、ディスクから読む
- タブはファイルのパスで持ち、`F` で別のリビジョンを開いても残す。ログに戻っても (`1` / `Esc`) 残す
    - 他のリポジトリやレビュー・エージェントの画面に移っても、リポジトリごとに表示中のリビジョン・タブ・表示中のファイル・スクロール位置を残し、
      戻った時に Files のタブで続きから見られるようにする。残すのは Codexel の画面を開いている間だけで、リポジトリを閉じたら捨てる
    - タブが増えるのでタブのバーの右端の Close all でリポジトリのタブをすべて閉じられるようにする
- ブラウザバックで前に開いていたファイルとスクロール位置に戻る (#148 と同じく、同じ URL の履歴の state に位置を持つ)
    - ファイルを開く・タブを切り替える時に、今のエントリにそれまで表示していたファイルとスクロール位置を書き、開いたファイルのエントリを push する
    - 表示中のファイルを別のリビジョンで開いた時 (サイドバーの `@` のツリーなど) は、タブと同じくパスで同じファイルとみなして push せず、今のエントリのリビジョンを書き換える
    - 戻った先のファイルのタブが閉じられていれば開き直す。リビジョンが違えばそのリビジョンに切り替える
    - ログなど他の表示から戻った場合や、リロードした場合もファイルブラウザを表示する
- Markdown のファイルは GFM としてプレビューする (#181)。ファイルを読むためのビュワーなので、デフォルトはプレビュー表示にし、
  ソースは見たい時だけ差分の Markdown プレビューと同じ `m` とファイル名の横の Preview ボタンで切り替えて表示する
    - 状態は差分と共有しない。差分は変更を見るためのものなのでデフォルトはソース表示のままにする。
      ファイルブラウザの表示中は差分のキー (`m`, `|`, `]`/`[`) を処理しない
- 画像 (png / jpg / gif / webp / ico / svg) のファイルは画像を表示する。SVG はソースも読めるテキストなので、Markdown と同じくデフォルトをプレビュー表示にし、
  `m` と Preview ボタンでソースに切り替える
    - SVG は `<img>` で表示し、DOM に埋め込まない。リポジトリのファイルに含まれるスクリプトを実行しないため
    - 差分では SVG はデフォルトでソースの差分を表示し、差分のプレビュー中は画像差分を表示する
    - 画像は本文より後に読み込まれて内容の高さが変わるので、読み込んだ後にスクロール位置を戻し直す。ユーザーがスクロールした後は戻さない
    - Markdown のプレビュー (差分のものを含む) に相対パスで埋め込まれた画像も、Markdown のファイルと同じリビジョンから読んで表示する。
      `/` で始まるパスは GitHub と同じくリポジトリのルートからのパスにする
- ツリーのファイル・ディレクトリのアイコンは `material-icon-theme` (VS Code の Material Icon Theme) の SVG を使う (#188)。
  言語ごとにロゴを元にした形と色が違うアイコンで、一目で種別を見分けられるため。拡張子・ファイル名とアイコンの対応は
  `material-icon-theme` の対応表に合わせて codexel 側に持ち、使うアイコンだけを個別に import する (全アイコンは 5MB あるため)。
  対応表にないファイルは汎用のファイルアイコンにする。Codexel はライトテーマなので `_light` の版があるものはそちらを使う
- キー: `j`/`k`, `h`/`l` (サイドバーのツリー), `Enter` (開く), `H`/`L` (前後のタブ), `x` (タブを閉じる), `m` (Markdown・SVG のプレビュー), `s` / `Cmd/Ctrl+Shift+F` (ファイルの内容の検索), `S` (構造パネルの開閉), `/` (パスの絞り込み)

#### ファイルの内容の検索

サイドバーのツリーのリビジョンのファイルの内容を検索する。結果の行を選ぶとファイルブラウザでそのファイルを開いてその行にジャンプする。

- 検索はコマンドパレットと同じくオーバーレイのダイアログで行う。開くのはサイドバーのツリーの上の検索ボタン、ファイルブラウザの表示中の `s` と、
  リポジトリ画面のどこでも使える `Cmd/Ctrl+Shift+F`。`s` はファイルブラウザの表示中以外はリビジョングラフが split に使うため、
  どこでも使える修飾キー付きのキーも割り当てる。`Cmd/Ctrl+F` はブラウザのページ内検索を残すために使わない
- 検索するリビジョンはサイドバーのツリーと同じにする。ファイルブラウザの表示中は表示しているリビジョン、それ以外は `@` にする。
  サイドバーを閉じていても `Cmd/Ctrl+Shift+F` で `@` を検索できるように、`@` は常に取得しておく。
  `@` で選んだ結果はサイドバーのファイルと同じく、その時点の `@` の commit ID でファイルブラウザを開く
- パターンはデフォルトで部分一致にし、トグルで正規表現 (jj の string pattern の `regex:`、Rust の構文) に切り替える。
  入力のたびに jj を実行しないように、`Enter` で検索する。検索した後は `↑`/`↓` で結果を選び、`Enter` で開く
- 検索は jj のストアから `jj file search` で行う。ファイルの表示 (`jj file show`) と同じくファイルシステムは読まない。バイナリファイルは対象にしない
- `jj file search` は行を `<path>:<line>:<text>` とエスケープせずに出すので、`--name-only` で一致したファイルのパスを先に取り、それを使ってパスを切り出す
- 結果は 1000 行までにする。超えた場合は先頭の 1000 行だけを表示し、すべてではないことを表示する
- ジャンプはコードナビゲーションと同じく履歴に push し、ジャンプ先の行は中央に表示して背景色を付ける

#### サイドバー (#182)

リビジョンを選ばずに working copy のファイルを開けるように、リポジトリ画面の左端に `@` のファイルツリーのサイドバーを出す。
多くの場合に見たいのは `@` のファイルなため。

- 表示するのは `@` のファイル。選択中のリビジョンには追従しない。選択中のリビジョンのファイルは `F` で開く
- ファイルブラウザ (Files のタブ) の表示中は、ファイルブラウザが表示しているリビジョンのファイルツリーを出す。ツリーはサイドバーだけに置き、ファイルブラウザに別のツリーを持たない
    - ファイルブラウザを表示する時 (`F`、Files のタブ、ブラウザバック、リロード) にサイドバーが閉じていれば開く。開いた状態は `T` と同じく保存する。ファイルを選ぶツリーがサイドバーにしかないため
    - キー (`j`/`k`, `h`/`l`, `Enter`, `/`) はファイルブラウザの表示中だけサイドバーのツリーを操作する
- サイドバーはファイルブラウザへの入口にする。`@` のツリーでファイルを選ぶと、その時点の `@` の commit ID でファイルブラウザを開いてそのファイルを開く。
  ファイルの表示・タブ・履歴はファイルブラウザのものを使い、ファイルを表示する場所を 2 つにしない
- ファイルブラウザの表示中以外はキーをリビジョングラフが使うので、ツリーの操作はタップ (クリック) で行う
- `@` の commit ID は op ID が変わるたびに取り直す (§4.4)。working copy の変更は自動で反映される
- 開閉は `T` と revset 入力の左のトグルボタンで行い、開閉の状態は差分の split 表示と同じくローカルストレージに保存する。
  キーは表示を切り替える他のキー (`F`, `O`, `E`) と同じく大文字にし、Tree の頭文字にする

#### コードナビゲーション

Go のファイルでは識別子の定義・参照・実装へジャンプできる。ファイルの内容の識別子をクリックすると、クリックした位置にコンテキストメニューのような
メニューをオーバーレイで出して定義・参照・実装の一覧を表示し、一覧の項目を選ぶとその位置にジャンプする。

- メニューはクリックした位置に出す。画面の端のパネルに出すと識別子から視線を大きく動かすことになるため
- メニューはジャンプした時、メニューの外をクリックした時、Esc、ファイルブラウザを離れた時に閉じる
- 解析は gopls で行う。定義・参照・インターフェースの実装をすべて引けるのは言語サーバーのため。対象は Go のファイルだけにする
- gopls はディスク上のファイルを解析するので、使えるのはファイルブラウザが working copy (`@`) を表示している時だけにする。
  他のリビジョンではメニューにその旨を表示する。`FindLocations` は `@` の commit ID と違うリビジョンを拒否する
- gopls はリポジトリごとに 1 つ、最初のリクエストで起動する。リポジトリを閉じた時と、Codexel が終了して標準入力が閉じた時に終わる
- gopls は `-remote=auto` で起動し、共有のデーモンに接続する。他のクライアント (エディタやエージェント) とプロセスと解析のキャッシュを共有するため
- gopls はファイルの変更を監視しないので、前のリクエストからの `@` の差分 (`jj diff --from --to`) にあるファイルを `workspace/didChangeWatchedFiles` で伝える。
  差分が取れなければ gopls を起動し直す
- 参照には定義を含めない (GitHub と同じ)
- 定義・参照・実装には標準ライブラリとサードパーティのライブラリの位置も含め、ファイルブラウザで開けるようにする。呼び出しているライブラリの実装も読めるようにするため
    - ライブラリは `go env GOROOT GOMODCACHE` の下のファイルにする。gopls がリポジトリの外の位置として返すのはここだけなため。
      `go env` はリポジトリで実行し、`go.mod` の toolchain の指定に合わせる。これ以外のリポジトリの外の位置は含めない
    - ライブラリのファイルは jj の管理外なので、ディスクから読む。リポジトリのファイルと区別するため、パスはリポジトリからの相対パスではなく絶対パスで表す。
      `GetFile` は絶対パスのファイルがライブラリの下にある時だけ読み、リビジョンは使わない。GOROOT とモジュールキャッシュの中身はリビジョンで変わらないため
    - ライブラリのファイルもリポジトリのファイルと同じタブ・履歴で開き、コードナビゲーション・セマンティックハイライト・構造パネルを使えるようにする。
      gopls はディスク上のライブラリのファイルも解析でき、ライブラリの中の呼び出しも辿れるようにするため。gopls の状態は working copy (`@`) のものなので、
      リポジトリのファイルと同じく `@` を表示している時だけ使える
    - ライブラリのファイルはツリーに出さず、History を表示しない。jj の管理外のため
- 一覧には位置の行の内容を出す。gopls と同じくディスクから読む
- ジャンプはファイルを開く操作と同じく履歴に push する。同じファイルの中のジャンプも push し、ブラウザバックでジャンプ前の位置に戻る。
  ジャンプ先の行は中央に表示して背景色を付ける
- 識別子はクリックで選び、キーは割り当てない。ファイルの表示にはキーで動かすカーソルがないため
- gopls は必須の依存にしない。PATH になければメニューにエラーを表示する

#### セマンティックハイライト

Go のファイルは gopls の semantic tokens で識別子の種類 (パッケージ、型、フィールド、変数、引数など) を色分けする。
Shiki の TextMate 文法は構文しか見ないので、パッケージ名と変数のように書き方が同じものを区別できないため。

- コードナビゲーションと同じく、ファイルブラウザが working copy (`@`) を表示している時だけ使う。`GetSemanticTokens` は `@` と違うリビジョンを拒否する
- gopls はコードナビゲーションと同じものを使う。gopls は semantic tokens をデフォルトで返さないので、初期化オプションで有効にする
- 色はシンタックスハイライトのテーマから VS Code と同じ方法で決める。テーマの `semanticTokenColors` を優先し、なければトークンの種類を
  VS Code の対応表で TextMate のスコープに変換してテーマのスコープの色を使う。テーマが `semanticHighlighting` を有効にしていなければ使わない
- トークンを取得するまでと、取得できなかった時 (gopls がないなど) は Shiki の色だけで表示する
- 差分には使わない。差分の行はファイルの一部で、古い側の行は gopls が解析するディスク上のファイルにないため

#### 構造パネル

Go のファイルで宣言しているシンボルを、ファイルの内容の右のパネルに一覧で表示する。シンボルを選ぶとその定義の行にジャンプする。

- シンボルは gopls の `textDocument/documentSymbol` で取る。コードナビゲーションと同じ gopls を使うので、ファイルブラウザが working copy (`@`) を
  表示している時だけ使う。`GetDocumentSymbols` は `@` と違うリビジョンを拒否し、パネルには他のリビジョンでは使えないことを表示する
- シンボルは同じ階層の中で種類ごとにまとめ、種類の中は名前のアルファベット順 (大文字と小文字を区別しない) に並べる。種類は Go のファイルの宣言の順に
  定数・変数・型・フィールド・メソッド・関数の順にする。型は struct や interface などの種類に関係なく type で宣言するので1つにまとめる
- メソッドは受け手の型の子にし、フィールドと一緒に型の下に並べる。gopls はメソッドを型と同じ階層に `(*T).Name` の名前で返すので、
  名前から受け手の型を引いて移し、名前をメソッドの名前にする。受け手の型が同じファイルにない場合は移さず、gopls の名前のまま表示する
- シンボルは名前の左に種類のアイコンを付けて表示する。アイコンは IntelliJ の Go の Structure と同じ IntelliJ Platform のアイコン
  (struct と他の型は Type、interface, method, function, field, variable, constant) を使う。種類は色と形で見分けられるので文字では表示せず、アイコンのツールチップにする
- 子のあるシンボルは折りたためる。初期状態は展開する
- ジャンプはコードナビゲーションと同じく履歴に push し、ジャンプ先の行は中央に表示して背景色を付ける
- 開閉はファイルのタブのバーの Structure ボタンと `S` で行い、開閉の状態はサイドバーと同じくローカルストレージに保存する。
  キーは表示を切り替える他のキー (`T`, `F`) と同じく大文字にし、Structure の頭文字にする
- Go 以外のファイルではパネルに Go のファイルだけに対応していることを表示する

## 5. コードレビュー (#126, #128)

crit の機能を踏襲する。crit とのファイル形式の互換は持たず、jj に合わせたデータモデルにする。

### 5.1 データモデル

crit はブランチと作業ツリーを単位にするが、Codexel は jj の change ID を単位にする。change ID はリビジョンを書き換えても
変わらないので、エージェントが `jj squash` や `jj describe` で修正してもコメントの対象を見失わない。

- レビュー: 対象リポジトリ、対象リビジョンの change ID の集合、ラウンドの一覧、状態 (open / finished / approved / discarded)
- ラウンド: ラウンド開始時の各 change ID の commit ID
- コメント: 対象 (§5.2)、行範囲、差分の側 (old / new)、行の内容 (anchor)、本文、作者、resolved、返信
- 既読: change ID + パスごとの既読・未読。未読の記録は自動で既読にするパターンより優先する

差分は change ごとに親との差分を表示する。コメントの対象の change ID が表示の単位から決まるようにするため。

保存先は SQLite (§2.3) にする。レビュー、change、ラウンド、ラウンドの commit、コメント、返信、既読をそれぞれテーブルにし、
change・コメント・返信・既読の並び順は位置の列で保つ。更新はレビュー単位で、トランザクション内でレビューの行をすべて置き換える。

### 5.2 コメントの対象

| 対象 | 指定 |
|---|---|
| レビュー全体 | なし |
| ファイル | change ID + パス |
| ファイルの行・範囲 | change ID + パス + 行範囲 |
| コミットメッセージ全体 | change ID |
| コミットメッセージの行・範囲 | change ID + 行範囲 |

行の位置はリビジョンの書き換えで変わるので、ラウンドが進んだら anchor で位置を合わせ直す。見つからなければ drifted にする (crit と同じ扱い)。

### 5.3 機能

- リポジトリブラウザで選んだリビジョン (または範囲) に対してレビューを開始する
- エージェント画面から、そのセッションのコミット (§6.2) をまとめた change ID の集合、または選んだコミットに対してレビューを開始する
- コード: 行・範囲・ファイルへのコメント
- コミットメッセージ (#128): 範囲内の全コミットのメッセージを、ファイルと並べて表示する。行・範囲・メッセージ全体へのコメント
    - 各 change の最初のファイルとして表示する。メッセージは短いので、全行を 1 つの hunk にする
    - ベースからは表示しているラウンドのメッセージ、ラウンド M からは M のメッセージとの差分を表示する
    - 行へのコメントは最新ラウンドのメッセージの行で、ラウンドが進んだらファイルと同じく anchor で位置を合わせ直す
- レビュー全体へのコメント、返信、resolve
- ラウンド間の差分: 差分の始点と終点を選んで表示する (f110/crit の inter-round diff と同じ)
    - 始点: ベース、またはラウンド M
    - 終点: ラウンド N (M < N、既定は最新)
    - ベースからの差分は、ラウンド N の commit ID と親の差分 (通常の表示) にする
    - ラウンド M からの差分は change ごとに各ラウンドで記録した commit ID 同士の `jj diff --from --to` で出す。コミットメッセージも同じ始点・終点で差分を表示する
- Finish: 未 resolve のコメントがあれば finished にしてエージェントに伝える。なければ approved にして、動いているエージェントに伝える (§5.4) (#142)
- Discard (#176): open か finished のレビューを approve せずに終わらせ、discarded にする。approved のレビューは対象外
    - ラウンドで記録した commit が古くなった場合など、進め方を変えたいレビューを終わらせるため
    - コメント・ラウンド・既読は残す。エージェントには伝えず、次のラウンドの開始とコメントの追加は approved と同じく拒否する
    - 戻す手段がなく Finish の隣にあるので、確認のダイアログを出す
- Approve したコミットは、リビジョングラフとエージェント画面のコミット一覧でマークする (#135)
    - マークは保存せず、レビューから導く。approved のレビューの最新ラウンドの commit と、同じ change の今の commit を
      `jj interdiff --git` で比べ、差分がなければマークする
    - interdiff は親の違いを無視するので、rebase してもマークは外れない。内容かコミットメッセージを変えると外れる
    - commit ID は内容のハッシュなので、比較の結果は commit ID の組でキャッシュする
- レビューの一覧はすべてのリポジトリのレビューを作成日時の新しい順に 25 件ずつ表示する。見たいのは直近のレビューなので、件数が増えても 1 ページ目だけを読む
    - レビューの総件数とページの移動はスクロールしない下部に置く
    - ページングは AIP-158 の `page_size` / `page_token` / `next_page_token` で行い、総件数は `total_size` で返す
    - `page_size` を省略するとすべて返す。リポジトリ画面は change ID と対応付けるためにリポジトリのすべてのレビューを使う
    - レビューからブラウザバックで同じページに戻れるように、表示中のページまでの `page_token` を URL に持つ
- リポジトリ画面からコミットのレビューに移動できる (#141)
    - change ID でレビューと対応付ける。同じ change のレビューは状態 (open / finished / approved / discarded) に関わらずすべて対象にする
    - リビジョングラフの行には最新のレビューの状態とレビューの数をバッジで表示し、クリックで最新のレビューを開く
    - 詳細パネルにはその change のレビューをすべて表示し、選んだレビューを開く
- 次のラウンドはエージェントが指摘に対応した後に MCP のツールで開始する (crit で再度 `crit` を実行するのと同じ)。その時点の各 change ID の
  commit ID を記録し、コメントの位置を合わせ直して、状態を open に戻す
    - finished の間はエージェントを待っていることをモーダルで表示する (crit と同じ)。閉じることもでき、次のラウンドが始まると閉じる (#140)
    - 次のラウンドが始まったら、ほかのタブやアプリを見ていても気が付けるようにブラウザの通知 (Notification API) を出す。クリックするとレビューを開く
        - ラウンドの開始は `ReviewService.Watch` ですべての画面に伝える。`Watch` は Finish と Discard も伝えるので、状態が open のものだけを通知する。通知を受け取るには Codexel のタブを 1 つ開いておく必要がある
        - サーバーから OS の通知を出さないのは、Codexel を動かしているホストと別の端末のブラウザで見ていることがあり、クリックでレビューを開けないため
        - 通知の許可は、未 resolve のコメントを残して Finish した時に求める。ブラウザはユーザーの操作を起点にしないと許可を求められず、次のラウンドを待つのはこの時からのため
        - 複数のタブを開いていても通知が 1 つになるように、レビューとラウンドを通知の `tag` にする
- vim キーバインド (`j`/`k`, `c`, `Shift+F`, `?`)。既読の切り替えは crit と同じ `a`
- キーと同じ操作をボタンでも実行できる (#155、§4.2)
    - 行・範囲の選択は行番号のクリックで行う。範囲は Shift+クリックに加えて、コメントの入力欄の「Extend the range」をオンにしてから
      行番号をクリックしても広げられる
    - split 表示・Markdown と SVG のプレビュー・hunk 移動のボタンは、Finish と同じくスクロールしない上部のヘッダーに置く
- Markdown・Mermaid のレンダリング。mermaid はサイズが大きいので図を表示する時だけ読み込む
- 自動生成ファイルの折りたたみ (#165): GitHub と同じく、`linguist-generated` が設定されていればそれに従い、未設定なら Linguist のヒューリスティック
  (Go 移植の go-enry の `IsGenerated`) で判定する
    - `.gitattributes` はコミット時点のトップレベルだけを読む。パターンは git と同じ解釈にする。`-linguist-generated` と `=false` はヒューリスティックを打ち消す
    - ヒューリスティックはファイルの内容を使う。削除されたファイルとバイナリはパスだけで判定する
- 既読: 既読のファイルは折りたたむ。次のラウンドでは前のラウンドとの差分 (`jj diff --from --to`) に含まれるファイルの既読を外す
- 自動で既読にするパターン: `config.json` の `auto_viewed_patterns` (全リポジトリ共通)。レビュー開始時とラウンド開始時に、記録のない変更ファイルに適用する
- レビューエージェント (#190): open のレビューに対して、人間のレビューとは別にレビューするエージェントを起動できる (§5.4)

### 5.4 エージェントとのやり取り

未 resolve のコメントを残して Finish したら、コミットの `Agent-Session` から作成したエージェントを特定し、herdr の `agent.prompt` でレビューが終わったことを伝える。

作成したエージェントが herdr にいない場合は、そのセッションを resume して起動してから伝える。

- 種類は `Agent` Trailer の値にする。resume の引数は種類ごとに持ち、`jj-trailer` が対応している種類 (§6.1) だけにする
  (`claude --resume <id>`, `opencode --session <id>`)。それ以外の種類はエラーにする
- 新しい herdr の workspace (herdr-core では Herdr.app の space) を作り、作業ディレクトリはレビューのリポジトリにする。別の jj workspace で作業していた場合はエージェントがそちらを使う
- resume するのでセッション ID は変わらず、次のラウンド以降も Trailer で見つかる。起動したことは記録しない
- 起動したエージェントは approve されても終了しない
- 起動か `agent.prompt` に失敗した場合は、作った workspace を閉じて Finish をエラーにする。状態は変わらず、エラーはレビュー画面に表示する

Finish で approved になった場合も、同じく `Agent-Session` から作成したエージェントを特定し、`agent.prompt` で approve されたことを伝える。
エージェントへのプロンプトでレビューの後の作業 (push など) が指示されていることがあり、approve を待っているエージェントが続きを進められるようにするため。

- herdr にいるエージェントだけに伝え、いないエージェントは resume しない。終わったセッションには続ける作業がないため
- `agent.prompt` に失敗した場合は finished と同じく Finish をエラーにし、状態は変えない。ユーザーが Finish をやり直して伝えられるようにするため
- 伝えたエージェントは finished と同じくレビュー画面に表示する

エージェントは Codexel が提供する MCP でコメントを読み、返信・resolve する。

- `go/issue/mcp` と同じく、Codexel のサーバーが MCP エンドポイント (`/mcp`) を提供する
- ツール: レビューの一覧、未解決のコメントの一覧、コメントの追加、返信、resolve、次のラウンドの開始、修正の依頼と approve (レビューエージェント用)
- MCP サーバーとして登録するには Codexel のアドレスが毎回同じである必要があるので、`--addr` の既定値は固定のポートにする (番号は #123 で決める)
- 登録は `codexel setup` で行う (#131)。PATH にあるエージェントそれぞれに登録する
    - Claude Code: `claude mcp add --transport http --scope user codexel <URL>` を実行する
        - `~/.claude.json` は Claude Code の内部状態を含み、動いている Claude Code も書き込むので、直接編集せず `claude` コマンドに任せる
        - 既に登録されている場合は `claude mcp remove --scope user codexel` で消してから登録し直す。何度実行しても同じ結果になり、`--addr` を変えたら URL も追従する
    - opencode: `opencode mcp add --global --url <URL> codexel` を実行する。同じ名前の登録は上書きされるので何度実行しても同じ結果になる
    - pi: `pi mcp add codexel --url <URL>` を実行する。ユーザーレベル (`~/.pi/agent/mcp.json`) に登録され、同じ名前の登録は上書きされる
    - URL は `--addr` (サーバーと同じフラグ) から `https://<addr>/mcp` にする。ホストが空や `0.0.0.0` / `::` の場合は `localhost` にする

#### レビューエージェント (#190)

レビュー画面の「Start review agent」で、変更をレビューしてコメントするエージェントを herdr で起動する。

- プロンプトはリポジトリの `.codexel/review.md` を使い、起動ごとには指定しない。起動ごとに指定するとレビューの観点がぶれ、手間もかかるため
    - `jj file show` で `trunk()` の時点のファイルを読む。レビュー対象の変更や working copy の編集でレビューエージェントへの指示が変わらないようにするため。
      ファイルがなければエラーにし、エージェントは起動しない
    - Codexel はこの内容の前に、レビュー ID、最新ラウンドの change ID と commit ID、MCP の `add_review_comment` でコメントすること、
      ファイル・コミットを変更しないこと、次のラウンドの開始と人間のコメントへの返信・resolve をしないこと、レビューした後のラウンドの終え方、次のラウンドの待ち方を付けて `agent.prompt` で送る
- 起動はエージェント画面の起動 (§3.1) と同じ `AgentService.Start` に `review_id` を渡して行う。ワークスペース (空なら新しく作る) と種類を選び、
  作業ディレクトリはレビューのリポジトリにする (`cwd` は指定できない)。
  起動か `agent.prompt` に失敗した場合は作ったタブ・workspace を閉じる
- 起動できるのは open のレビューだけにする。finished は実装エージェントの対応を待っている状態のため
- レビューエージェントのコメントは作者が `agent` の通常のコメントになる (MCP 経由の操作の作者は `agent`)。実装エージェントはコメントを追加せず返信するだけなので、
  作者が `agent` のコメントはレビューエージェントのものになる
- レビューエージェントは自分の未 resolve のコメントがあれば、MCP の `request_review_changes` でラウンドを終えて実装エージェントに渡す (#513)。未 resolve のコメントを残した Finish と同じ処理をする。
  人間の Finish を待たずに、実装エージェントの修正と次のラウンドのレビューを approve まで繰り返せるようにするため
    - 渡すのは人間のコメントを含むすべての未 resolve のコメントになる
    - 未 resolve のコメントがなければエラーにする。Finish と同じ処理では approved になるため
    - 未 resolve のコメントが人間のものだけの時は呼ばない。ラウンドを終えるかは人間が決める
- 指摘がなく、未 resolve のコメントもなければ、レビューエージェントが MCP の `approve_review` で approve する。Finish で approved になった場合と同じ処理をする
    - 未 resolve のコメントがあればエラーにする。approve するつもりの呼び出しで、レビュー中に付いたコメントを実装エージェントに渡さないため
- `request_review_changes` と `approve_review` に共通の仕様
    - レビューしたラウンドを必須の引数にし、最新のラウンドと違えばエラーにする。レビュー中に始まったラウンドを、レビューせずに終えないため
    - 呼び出したエージェントがレビューエージェントかは検証しない。実装エージェントが自分の変更を approve しないことは、ツールの説明で指示する
- レビューエージェントは 1 回で終わらず、approved か discarded になるまで、次のラウンドが始まるたびに、最後に自分がレビューしたラウンドからの差分をレビューする。
  前のラウンドを基準にすると、レビュー中にラウンドが 2 つ以上進んだ時に間の変更を見逃すため。
  未 resolve のコメントはラウンドを終えるたびに実装エージェントに伝わるので、同じ指摘を繰り返さず、新しい問題と、resolve されたのに直っていない問題だけをコメントする
    - 自分の未 resolve のコメントは、直っているか、修正が不要だと返信で分かれば resolve し、直っていなければ理由を返信して残す。
      実装エージェントは resolve せずに返信だけすることがあり、残ったままだと approve できないため
    - 人間のコメントには返信も resolve もしない。対応に納得したかは人間が決めるため
- 次のラウンドを待つには `codexel wait-review --round <レビューしたラウンド> <レビュー ID>` を使う。それより後のラウンドが open になるか、approved か discarded に
  なるまで待ち、レビュー ID・状態・最新ラウンドの番号と commit ID を JSON で標準出力に出して終了する
    - finished は実装エージェントの対応を待っている状態なので、後のラウンドが既に始まっていても待ち続ける。approved と discarded で終了するのは、次のラウンドが始まらないため
    - `ReviewService.Watch` を購読してから `Get` で現在の状態を読むので、その間の変化を見逃さない。Codexel の再起動などで切断されたら、接続し直して同じことをする
    - `--round` は必須にする。起動した時点のラウンドを基準にすると、コメントしてから起動するまでに始まったラウンドを見逃すため。
      途中で止められても、同じ引数で実行し直せば続きから待てる
    - 最初の接続に失敗した場合は、サーバーが動いていないと考えられるのでエラーにする
    - MCP のツールにしないのは、待つ時間が長くツールの呼び出しがタイムアウトするため。コマンドならエージェントがバックグラウンドで実行できる
- レビューエージェントは Trailer の付いたコミットを作らないので、Finish の通知先にはならない。終了は他のエージェントと同じくエージェント画面の Stop で行う

### 5.5 マージ

Approve したコミットを、コミットグラフを組み立てずにデフォルトブランチに入れる。Gerrit の Submit (rebase) と同じく change ごとに行う。

- 対象はローカルでマージするリポジトリだけにする。`config.json` のリポジトリの項目の `local_merge` を `true` にしたリポジトリで使える。
  設定はリポジトリ全体の操作の「⋯」メニュー (§4.2) の Merge locally で切り替える。設定ファイルを直接編集しなくてよいようにするため。オンの時は項目の右にチェックを付ける。左に付けるとほかの項目と文字の位置がずれるため。
  GitHub の PR でマージするリポジトリは今の PR 作成 (§7.2) を使う。既定は `false` で、設定していないリポジトリの操作は変わらない
- デフォルトブランチは `trunk()` の remote bookmark の名前 (§4.2 の push の警告と同じ) で、同じ名前のローカルの bookmark に入れる。
  push は今の push ダイアログで行うので、push する前に続けてマージできるようにローカルの bookmark の上に積む
- 対象の change とデフォルトブランチに入っていない祖先 (`<ローカルの bookmark>..<change>`) をまとめて入れる。
  workspace に積んだ複数のコミットの上だけを入れると、下のコミットがデフォルトブランチから分かれて残るため
- `jj rebase -s 'roots(<ローカルの bookmark>..<change>)' -d <ローカルの bookmark>` で移し、bookmark を対象の change に進める (`jj bookmark set`)。
  子孫も一緒に移るので、まだ入れていない上のコミットや working copy は入れた change の上に残る
- rebase した change がコンフリクトしてもそのまま入れる。マージの前にはコンフリクトするかが分からず、コンフリクトを解消する操作ができないため。
  コンフリクトはデフォルトブランチの上で解消する
- 拒否する条件
    - 対象の change か入れる祖先に Approve のマーク (§5.3) がない。マージの前のレビューを必須にするため
    - 既にデフォルトブランチに含まれている
    - 対象の change か入れる祖先が workspace の working copy になっている。bookmark が working copy を指すと、その後の編集がデフォルトブランチに入るため
- 操作はリビジョングラフの選択中のリビジョンの「⋯」メニューの Merge で行う。1 つの change だけを対象にするので、チェックで複数のリビジョンを対象にしている時と、Approve のマークがない時は無効にする。
  `local_merge` でないリポジトリでは出さない。コマンドパレットには使える時だけ出す
- `ReviewService.Merge` で行う

### 5.6 再実装しない機能

- live mode (動いている Web アプリへのレビュー)、HTML preview
- crit-web への share / fetch / unpublish
- story mode
- GitHub PR / GitLab MR との pull / push
- Send to agent (`agent_cmd`): herdr 経由の引き渡し (§5.4) に置き換える

## 6. エージェントとコミットの紐付け (#124)

### 6.1 Trailer

エージェントはコミットするときに次の 2 つの Trailer を付ける。

```
Agent: <エージェントの種類>
Agent-Session: <セッション ID>
```

- `Agent` の値は herdr のエージェントの種類 (`agent_session.agent`。`claude`, `codex` 等) と同じにする
- `Agent-Session` の値は herdr の `agent_session.value` と同じにする。Claude Code では環境変数 `$CLAUDE_CODE_SESSION_ID` の値になる
- セッション ID はエージェントの種類ごとの値なので、紐付けは種類とセッション ID の組で行う

付与は `jj-trailer` に `--agent-session` フラグを追加して行う。エージェントが実行しやすいように、引数なしで付けられるようにする。

- 環境変数からエージェントの種類とセッション ID を決める。`$CLAUDE_CODE_SESSION_ID` があれば `claude` とその値にする。
  `$OPENCODE_SESSION_ID` があれば `opencode` とその値にする。`$PI_SESSION_ID` があれば `pi` とその値にする (pi は Bash ツールのコマンドに渡す)。他のエージェントは対応する時に追加する。どれにも当てはまらなければエラーにする
- opencode はセッション ID を環境変数で渡さないので、プラグインの `shell.env` フックで `input.sessionID` を `OPENCODE_SESSION_ID` に設定する。
  この値は herdr の opencode 統合が `agent_session` として報告する sessionID と同じ
    - インストールは `codexel setup` (§9.3) で行う。プラグインを `~/.config/opencode/plugins/codexel-agent-session.js` に書く。ファイルは上書きする
- 既に `Agent-Session` がある場合は追加しない (既存の `-t` は重複を許すので、重複しない専用フラグにする)

Claude Code では、エージェントへの指示ではなく Bash ツールのフックで `jj-trailer --agent-session` を実行する。
コマンドの文字列は解析しないので、`make` やスクリプトの中で実行された jj にも効く。

- PreToolUse: フックの入力の `cwd` で実行前の最新のオペレーション ID を求め、`cwd` と一緒に `tool_use_id` をキーにして `$TMPDIR` に保存する。
  `cwd` が jj のリポジトリでなければ何もしない
- PostToolUse と PostToolUseFailure: 保存した `cwd` で、実行前のオペレーションに存在しなかったコミット
  (`(mutable() & ~description(exact:"")) ~ at_operation(<op>, all())`) を求め、実行前 (`--at-op <op>`) と説明が変わったものにだけ
  `jj-trailer --agent-session -r change_id(<id>)` を実行する
    - 終了コードが 0 以外のコマンドでは PostToolUse が呼ばれないので、コミットした後に失敗したコマンドのために PostToolUseFailure にも登録する
    - rebase で書き換わっただけのコミットは説明が変わらないので対象にしない
    - 1 回のコマンドで親子が両方対象になると親に付けたときに子の commit ID が変わるので、change ID で指定する
    - `cwd` はワークスペースのサブディレクトリのことがあり、`jj -R` はワークスペースのルートでないとエラーになるので、`cwd` に移動して jj を実行する
- フックの環境には `CLAUDE_CODE_SESSION_ID` があるので、`jj-trailer` はそのまま使える
- jq、jj、`jj-trailer` のどれかが PATH になければ何もしない。フックは Bash の実行を妨げない
- インストールは `codexel setup` (§9.3) で行う。スクリプトを `~/.claude/hooks/codexel-agent-trailer.zsh` に書き、
  `~/.claude/settings.json` の `hooks` の PreToolUse / PostToolUse / PostToolUseFailure に matcher `Bash` で登録する
    - Claude Code にフックを登録するコマンドはないので `settings.json` を直接編集する。ほかの設定とキーの順序はそのまま残す
    - 既にこのスクリプトを実行する登録があれば消してから登録し直す。何度実行しても同じ結果になる
    - スクリプトは上書きする。手で編集した内容は残らない

pi でも、Claude Code と同じスクリプトを拡張から実行する。pi にはフックを登録する設定がなく、拡張のイベントで Bash ツールの前後を受け取るため。

- `tool_call` (`toolName` が `bash`): `zsh <スクリプト> pre` を実行し、標準入力に `{"tool_use_id": <toolCallId>, "cwd": <ctx.cwd>}` を渡す
- `tool_result` (`toolName` が `bash`): `zsh <スクリプト> post` を実行し、標準入力に `{"tool_use_id": <toolCallId>}` を渡す。`tool_result` は失敗したコマンドでも呼ばれる
    - 拡張のプロセスには `PI_SESSION_ID` がないので、`ctx.sessionManager.getSessionId()` を `PI_SESSION_ID` として渡す
- インストールは `codexel setup` (§9.3) で行う。拡張を `~/.pi/agent/extensions/codexel/index.ts`、スクリプトを同じディレクトリの
  `codexel-agent-trailer.zsh` に書く。pi はこのディレクトリを拡張として読み込む。どちらも上書きする

制約:

- Bash ツールで実行されたコマンドだけが対象になる
- 判定は PreToolUse の時点の `cwd` で行うので、1 回の Bash の中で `cd` した先や `jj -R` で指定したリポジトリのコミットには付かない
- エージェントのコマンドの実行中に、同じリポジトリで人が説明を変えたコミットにも付く可能性がある
- `jj-trailer` は既に `Agent-Session` がある説明には付けないので、別のセッションの Trailer を引き継いだコミット (`jj split` の残りの部分など) はそのままになる
- Bash 1 回あたり約 100ms、Trailer を 1 つ付けると約 200ms 実行時間が増える
- Claude Code と pi 以外のエージェントでは、エージェントへの指示を CLAUDE.md 等に書く (例: コミット後に `jj-trailer --agent-session -r <rev>` を実行する)

### 6.2 Codexel での読み取り

jj のテンプレート `self.trailers()` で Trailer を構造化して取得する (jj 0.47.1 で確認済み)。グラフ取得のテンプレートに
`Agent` と `Agent-Session` の値を含め、herdr のエージェント一覧と突き合わせて表示する。

- リビジョングラフ: コミットに作成したエージェントのバッジを表示する
- エージェント画面: そのエージェントが作ったコミットの一覧。`description(regex:"(?m)^Agent: <種類>$") & description(regex:"(?m)^Agent-Session: <id>$")` で
  絞り込み、本文中の同じ行に一致したコミットは Trailer で除外する。エージェントは `cwd` 以外のリポジトリでもコミットするので、リポジトリ画面で開いている全リポジトリを検索し、リポジトリごとにまとめて表示する (#201)。
  `cwd` から引いたリポジトリ (§4.1) を先に検索し、設定ファイルで同じ jj リポジトリの workspace を複数開いていて同じコミットが見つかった場合は先に見つけたリポジトリにだけ表示する。一覧はコミットのあるリポジトリと `cwd` のリポジトリが変わるたびに読み直す。
  選んだコミットの説明と差分をリポジトリ画面と同じ部品で表示する。一覧からリポジトリごとにそのセッションのコミットのレビューを開始できる (§5.3)。
  選んだコミットだけのレビューは、リポジトリ画面と同じく詳細パネルのレビューのアイコンボタン (#202) と `v` で開始できる (#225)
- 終了したエージェントは herdr から消えるので、バッジにはエージェントの種類とセッション ID だけを表示する

### 6.3 Issue へのリンク (#178)

リビジョンの説明の Trailer にある `#N` を Issue トラッカーのチケット N へのリンクにする。

- Issue トラッカーの Web UI の URL は `--issue-url` で指定する (例: `https://issue.internal.x.f110.dev`)。チケット N の URL は `<--issue-url>/N` にする。issue-server の `--url` と同じ形
- フロントエンドへは `SystemService.GetStatus` で渡す。指定しない場合はリンクにしない
- Trailer は説明の最後の段落とする (jj の `trailers()` と同じ)。`trailers` が空のコミットはリンクにしない

## 7. jj-pr の統合 (#127)

### 7.1 ロジックの切り出し

`go/cmd/jj-pr` の submit のロジックを `go/jujutsu` に切り出し、jj-pr と Codexel の両方から使う。

- 標準入出力に依存する部分を引数・戻り値にする
  - PR テンプレートの選択 (`pickTemplate` の `fmt.Scanf`): テンプレートの候補を返し、選択を引数で受け取る
    - 候補は `PullRequestTemplates` で返す。前回選んだテンプレート (`.jj/.last_template_file`) があればそれだけを返す
    - 選択は `PullRequestSubmitter.SelectTemplate` で受け取る。PR を作成するときに候補が複数ある場合だけ呼ぶ。
      候補が 1 つならそれを使う (jj-pr と同じ)
  - 進捗の出力 (`fmt.Printf`): 結果 (作成・更新した PR の URL) を戻り値で返す
    - `Submit` が push した change ID と、PR ごとの操作 (作成・更新・既存) と URL を返す。jj-pr はそれを表示する
- トークンは今と同じく `gh auth token` で取得する (`go/github` の `CLIToken`)。テストでは `PullRequestSubmitter.GitHubClient` にモックのクライアントを渡す
- 切り出しはリファクタリングとして先に行い、jj-pr の既存テストが通ることを確認する

### 7.2 UI からの実行

| 選択 | 動作 |
|---|---|
| コミット 1 つ | `jj pr submit -r <change-id>` と同じ |
| コミット複数 | `jj pr submit -r <最上位の change-id> --single-pr` と同じ |

jj-pr の `--single-pr` は「trunk から `-r` までのスタック」を 1 つの PR にする。そのため複数選択は、選択したコミットが
trunk から連続したスタック (`ancestors(latest(<default>@origin) & remote_bookmarks())..change_id(<最上位>) ~ empty()` と一致する)
の場合だけ許可する。一致しなければ PR 作成の操作を無効にし、理由を表示する。

- 最上位は選択したコミットの `heads()` で決める。1 つに決まらなければ許可しない
- 判定は `PullRequestService.Validate` で行い、`Submit` でも同じ判定をする
- 1 つ選択した場合も、trunk からのスタックが空 (選択したコミットが trunk に含まれる等) なら許可しない
- スタックのコミットがすべて `WIP:` / `no-send:` で始まる場合も、PR にするコミットがないので許可しない (jj-pr はこれらを除外する)
- テンプレートが複数あるときは jj-pr と同じく選択を必須にする (「使わない」も選べる)。1 つならそれを使う
- 結果として push した change ID と、PR ごとの操作と URL をダイアログに表示する
- PR の更新時にコメント (push 前の head からの compare の URL) を付けるかをチェックボックスで選ぶ。`jj pr submit --comment-on-update` と同じで、
  デフォルトは付けない (#158)
  - 送信するコミットにブックマークがない (初めて push する) 場合は、更新する PR がないのでチェックボックスを disabled にする。
    判定は `PullRequestService.Validate` で行う
  - PR の状態 (open / draft) は Codexel では取得しない。draft の PR にはチェックが入っていても `PullRequestSubmitter` がコメントを付けない

### 7.3 PR の保存 (#159)

UI から作成した PR の URL を保存し、リビジョングラフの PR バッジから PR を開けるようにする。jj-pr の CLI で作成した PR は保存しない
(今は Codexel だけが使う情報のため)。

- 保存先は SQLite (§2.3) の `pull_request` テーブルにする。リポジトリと change ID に一意のインデックスを付け、保存した順は連番の ID で保つ
- 1 件はリポジトリ (§4.1。レビューと同じ)、change ID、URL。同じリポジトリと change ID の PR は上書きする
- `Submit` の結果の PR を作成・更新・既存に関わらずすべて保存する。複数選択 (`--single-pr`) は結果に最上位の change だけが入るので、
  最上位の change に紐付く
- 保存に失敗しても PR は作成済みなので、`Submit` は失敗にせず結果を返す
- 保存する change ID は `Submit` の結果のまま (完全な change ID) にする。`List` は `RepositoryService.Log` の change ID と同じ形式
  (`change_id.short()` の 12 文字) にして返す (#211)
- フロントエンドは `PullRequestService.List` で取得し、change ID で引いてバッジを表示する。バッジは PR を新しいタブで開く

### 7.4 PR の一覧

ヘッダーの Pull Requests の画面で、§7.3 で保存した全リポジトリの PR を新しいものから一覧にする。リポジトリの change からだけでなく、PR を全体で見渡せるようにするため。

- `PullRequestService.List` の `path` を空にすると全リポジトリの PR を返す (`ReviewService.List` と同じ)
- 一覧はテーブルで、列はステータス、PR (`kubeproto#100` のようにリポジトリ名と PR の番号)、PR のタイトル、change ID。行は PR を新しいタブで開く
- タイトルとステータス (open / draft / merged / closed) は Refresh ボタンを押したときだけ `PullRequestService.Refresh` で GitHub から取得し、`pull_request` テーブルに保存する。
  バックグラウンドでは取得しない
    - 取得するまではタイトルの代わりに PR の番号を表示し、ステータスは unknown と表示する
    - merged / closed の PR はそれ以上ステータスが変わらないので取得しない
    - 取得は REST の `GET /repos/{owner}/{repo}/pulls/{number}` を PR ごとに行う。merged / closed を除くので取得する PR は多くならず、
      PR 作成と同じ go-github のクライアントをそのまま使えるため
    - 取得中に同じ change の PR が別の URL で保存された場合は、取得した値を保存しない
- `Submit` で保存し直した PR のタイトルとステータスは空に戻る。次の Refresh で取得する

## 8. API

`proto/codexel/codexel.proto` に定義する。サービスは機能ごとに分ける。

| サービス | 主な RPC |
|---|---|
| `AgentService` | `List`, `Watch` (stream), `ReadOutput`, `SendPrompt`, `SendKeys`, `Focus`, `ListWorkspaces`, `Start`, `Stop`, `WatchTranscript` (stream) |
| `RepositoryService` | `List`, `Open`, `Close`, `SetLocalMerge`, `Watch` (stream, op ID の変化), `Log`, `GetRevision`, `Diff`, `DiffRange`, `Files`, `FileTree`, `FileHistory`, `FindLocations`, `GetSemanticTokens`, ... と §4.2 の各操作 (リビジョン、ブックマーク、Git、オペレーション、ファイル、ワークスペース、エイリアス) |
| `ReviewService` | `List`, `ListApprovedCommits`, `ListUnreviewedCommits`, `Merge`, `Get`, `Start`, `AddComment`, `EditComment`, `DeleteComment`, `Reply`, `ResolveComment`, `Finish`, `Discard`, `StartNextRound`, `Watch` (stream, ラウンドの開始・Finish・Discard), `RoundDiff`, `SetViewed` |
| `PullRequestService` | `List`, `Refresh`, `ListTemplates`, `Validate`, `Submit` |
| `SystemService` | `GetStatus` (起動時に PATH に見つからなかった `herdr` と `jj`、起動時に見つかった `codexel setup` の不足 (§9.3)、`--issue-url`) |

lightjj の HTTP API を 1:1 で Connect の RPC に写す。git push/fetch や alias のようにストリーミング出力があるものは server streaming にする。

## 9. ビルドと配布

### 9.1 フロントエンド

`ts/apps/issue` と同じく Vite でビルドする (`js_run_binary` で `dist_prod` を出力)。

画面をまたいで揃える見た目は MUI のテーマ (`providers/AppProvider.tsx`) に置き、コンポーネントの `sx` で個別に上書きしない (#207)。

- ボタン・タブ・ToggleButton のラベルは大文字にしない。リポジトリ名・ファイル名・bookmark 名のように大文字小文字に意味があるラベルがあるため
- タブの最小の高さは 36px にする。閉じるボタンを持つタブ (リポジトリ・開いたファイル) もほかのタブと同じ高さにするため、閉じるボタンの余白をなくす
- 小さい Chip (`size="small"`) の高さは 18px にする。リビジョングラフの 1 行に複数並べるため
- 等幅フォントは `sx` で `fontFamily: 'monospace'` と指定し、実際のフォントはテーマの `typography.monospace` で
  `ui-monospace, SFMono-Regular, Menlo, Consolas, monospace` にする。`lang="ja"` では総称の `monospace` が Bold のない
  Osaka-Mono になり、太字だけがプロポーショナルフォントで描画されて桁が揃わないため

### 9.2 embed

`//ts/apps/codexel:vite_build_prod` の出力ディレクトリを `go/codexel/static` に `copy_directory` でコピーし、それを `go_library` の
`embedsrcs` に指定して `//go:embed` で取り込む。

- 別のパッケージの出力を `embedsrcs` に直接指定すると、`//go:embed` のパターンにマッチしない。そのため同じパッケージにコピーする
- `make update-deps` (Gazelle) で `embedsrcs` が消えないように `# keep` を付ける
- 開発時は Vite の dev server から Connect API を Go のサーバーへプロキシする

### 9.3 起動

```
codexel [--addr localhost:<固定ポート>] [--no-browser] [--issue-url <URL>]
```

- `make install-codexel` でビルドしたバイナリを `~/local/bin` (`INSTALL_DIR` で変更できる) にコピーし、そこから起動する
    - `bazel run` で起動すると Bazel のサンドボックス内で実行され、暴走しやすいため
- 起動したらブラウザを開く
- `--issue-url` は Trailer の `#N` をリンクにする Issue トラッカーの URL (§6.3)
- 常に TLS で配信し、ブラウザは HTTP/2 で接続する
    - 平文 HTTP ではブラウザは HTTP/1.1 で接続し、ホストごとの同時接続数 (Chrome は 6) をすべてのタブで共有する。Watch などのストリームが接続を占有し続けるので、タブを複数開くと後から発行したリクエストが送信されなくなる
    - HTTP/2 では 1 つの接続でリクエストを多重化するので、ストリームが他のリクエストを妨げない
    - サーバーの証明書は起動のたびにローカル CA で発行する。対象は `localhost` `127.0.0.1` `::1` と `--addr` のホスト (未指定のアドレスを除く)
    - ローカル CA がなければ起動できない
- `codexel wait-review [--addr ...] --round <N> <レビュー ID>` は動いているサーバーに接続し、次のラウンドを待つ (§5.4)
- `codexel setup [--addr ...]` はエージェントに Codexel を使わせるための設定を行う。ローカル CA の作成と登録、MCP の登録 (§5.4) と、Trailer を付けるフック (§6.1) とセッションのラベルを付けるフック (§3.2) のインストールを行う
    - 対象は PATH にあるエージェント (`claude`, `opencode`, `pi`) で、見つかったものそれぞれに設定する。フックは Claude Code、`OPENCODE_SESSION_ID` を設定するプラグインは opencode、フックと同じことをする拡張は pi に入れる
- 起動時に PATH にあるエージェントそれぞれについて `codexel setup` の不足を調べ、画面上部に警告する。`codexel setup` を実行して再起動するよう促す
    - フック・プラグイン・拡張のファイルがない、または埋め込んだものと内容が違う (古い)
    - Claude Code の `~/.claude/settings.json` にフックが登録されていない
    - MCP が登録されていない、または URL が `--addr` から作る URL と違う。登録先は Claude Code は `~/.claude.json`、opencode は `~/.config/opencode/opencode.json` (なく `opencode.jsonc` がある場合は `opencode.jsonc`)、pi は `~/.pi/agent/mcp.json` を読む。`opencode mcp add --global` が書き込むファイルと同じ
        - `claude mcp get` は MCP サーバーに接続して確認するため、起動前の Codexel に接続しにいく。`opencode mcp list` はバックグラウンドのサービスを経由し、設定を返さないことがある。そのためコマンドではなく設定ファイルを読む
        - opencode の設定はコメントと末尾のカンマを許す JSONC なので `github.com/tailscale/hujson` で JSON にしてから読む
    - 設定ファイルが読めない・壊れている場合も不足として表示し、残りの確認を続ける。1 つのファイルのせいで他の警告が消えないようにするため

### 9.4 ローカル CA

mkcert と同じように、Codexel 専用の CA を作ってシステムに信頼させる。

- CA の証明書と秘密鍵は `~/.config/codexel/ca.pem` と `~/.config/codexel/ca-key.pem` (パーミッション 0600) に置く。ECDSA P-384 で有効期限は 10 年
- `codexel setup` は CA がなければ作り、システムが信頼していなければ `sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain` で macOS の System キーチェーンに登録する。macOS 以外では登録せず CA のパスをログに出す
- System キーチェーンに登録した CA はブラウザも Claude Code も信頼するので、MCP も https で接続できる
- Vite の dev server の Node はキーチェーンを参照しないので、プロキシは証明書を検証しない

## 10. 段階実装

| チケット | 内容 |
|---|---|
| #123 | 骨格 (proto, サーバー, embed, フロントエンドの雛形)、`go/herdr`、エージェント管理 |
| #125 | `go/jujutsu`、リポジトリ管理 (§4.2)。分類ごとにコミットを分ける |
| #124 | `jj-trailer --agent-session`、グラフとエージェント画面での紐付け表示 |
| #126 | `go/codexel/review`、コードのレビュー、MCP |
| #128 | コミットメッセージのレビュー |
| #127 | `go/jujutsu` への PR 作成ロジックの切り出し、PR 作成 |
