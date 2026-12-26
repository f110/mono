# Sift

大量の写真を高速に閲覧・検索するmacOSアプリ。仕様は [docs/sift/prd.md](../../docs/sift/prd.md) を参照。

## 必要なもの

- macOS 27以降
- Xcode（macOS 27のSDKを含むもの。Command Line Toolsだけではビルドできない）
- Bazel（バージョンは `.bazelversion` を参照）

初回のビルドでは、レンズ名と地名のデータをダウンロードするためネットワーク接続が必要になる。

## ビルド

リポジトリのルートで実行する。`--compilation_mode=opt` は最適化を有効にする指定。

```sh
bazel build --compilation_mode=opt //swift/sift/app:Sift
```

`bazel-bin/swift/sift/app/Sift.zip` に `Sift.app` が入っている。展開し、更新日時を今にしてから起動する。`unzip` の `-o` は既存のファイルの上書き、`-d` は展開先の指定（どちらも長い形式のオプションはない）。

```sh
unzip -o bazel-bin/swift/sift/app/Sift.zip -d ~/Applications
touch ~/Applications/Sift.app
open ~/Applications/Sift.app
```

ビルドした `Sift.app` の更新日時は常に1980年になる。macOSは更新日時が変わらないとアイコンのキャッシュを更新しないため、`touch` を省くと古いアイコンが表示され続けることがある。

署名はad-hocなので、ビルドしたマシン以外での実行は想定していない。

## データの保存先

`~/Library/Application Support/Sift` に保存する。

| ファイル | 内容 |
|---|---|
| `catalog.sqlite` | 写真のメタデータのキャッシュ。削除しても次の起動で作り直す |
| `thumbnails/` | サムネイル。削除する場合は `catalog.sqlite` も一緒に削除する |
| `user.sqlite` | 登録したフォルダ、スマートアルバム、タグ、書き込み待ちの編集、Google Photosにアップロードした記録。削除すると復元できない |

## テスト

```sh
bazel test //swift/sift/...
```

`//swift/sift/app/e2e/...` は実際のウインドウを画面に表示して操作する。そのためログイン中のデスクトップで実行する必要がある。画面収録やアクセシビリティの権限は要らない。

スクリーンショットは `bazel-testlogs/swift/sift/app/e2e/<テスト名>/test.outputs/` に出力される。
