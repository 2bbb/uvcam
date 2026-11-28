# supercam — macOS で Geek szitman supercamera (2ce3:3828) を使う

## SuperCam.app（スタンドアローン、プレビュー + Syphon 出力）

```bash
./build.sh            # → build/SuperCam.app
open build/SuperCam.app
```

- ウィンドウにライブプレビュー。下部に接続状態・解像度・fps
- Syphon サーバー名 `SuperCam`（クライアントには「SuperCam - SuperCam」等で出る）。クライアントが繋がっている間だけ GPU に転送
- ⌘S / Snapshot ボタン / 本体ボタンで `~/Pictures/SuperCam/` に JPEG 保存
- カメラの抜き差しは自動で再接続（1 秒ごとに探す、3 秒データが来なければ再オープン）
- ビルドに必要: Xcode（Metal Toolchain コンポーネント込み）、`brew install libusb`。libusb は静的リンク、Syphon.framework はアプリに同梱するので、出来た .app は単体で動く（arm64 / macOS 15 以降）
- Syphon は git submodule `third_party/Syphon-Framework`（公式リポジトリ、clone 後は `git submodule update --init`）を公式の Xcode プロジェクトのまま無改変でビルド
- デバッグ用環境変数: `SUPERCAM_DEBUG=1`（fps・欠けフレーム数を stderr に出す）、`SUPERCAM_TESTPATTERN=1`（カメラの代わりに四隅色分けのテストパターン）
- `tools/syphon_check.swift`: Syphon からフレームを 1 枚受け取って PNG 保存＋四隅の色を表示するテストクライアント

## supercam.py（Python 版、MJPEG over HTTP）

このカメラは UVC ではなく、MFi(iAP) + `com.useeplus.protocol` の独自プロトコルなので macOS の標準カメラとしては見えない。
`supercam.py` が libusb で直接叩いて JPEG を取り出し、MJPEG over HTTP で配信する。

## セットアップ

```bash
brew install libusb
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
```

## 使い方

```bash
.venv/bin/python supercam.py
```

- `http://127.0.0.1:8080/` — ブラウザで表示
- `http://127.0.0.1:8080/stream` — MJPEG ストリーム（OBS のメディアソース/ブラウザソース、ffmpeg、VLC で使える）
- `http://127.0.0.1:8080/snapshot` — 最新フレーム 1 枚（JPEG）
- 本体ボタンを押すと次のフレームを `pics/` に保存
- `--save-all` で全フレーム保存、`--port` / `--host` で待受変更、`--probe` で生パケットをダンプ

Zoom 等で普通のカメラとして使いたい場合は、OBS に `/stream` を取り込んで OBS の仮想カメラを使う。

## 実測（この個体）

- 640×480 MJPEG、約 9 fps（デバイス側の転送が約 140 KiB/s で頭打ち。非同期で転送を多重化しても変わらない）
- 「720p 30fps」の表記は満たしていない（hbens の README にも 640×480 とある）

## プロトコル

| 手順 | 内容 |
|---|---|
| claim | interface 0 と 1、interface 1 を alt 1 に、EP 0x01 の clear_halt |
| magic | EP 0x02 (interface 0) に `FF 55 FF 55 EE 10` |
| start | EP 0x01 に `BB AA 05 00 00` |
| 受信 | EP 0x81 から 1 転送 = 1 パケット。5 byte ヘッダ `AA BB cid len16` + 7 byte カメラヘッダ `fid cam flags g_sensor32` + JPEG 断片。`fid` が変わったらフレーム完成 |

2 回目以降の起動では magic の書き込みがタイムアウトすることがあるが、そのままでもストリームは始まる。

参考: [hbens/geek-szitman-supercamera](https://github.com/hbens/geek-szitman-supercamera) (CC0)

## ライセンス

MIT（[LICENSE](LICENSE)）。同梱・リンクしているものはそれぞれのライセンスに従う:
Syphon-Framework（BSD 系、`third_party/Syphon-Framework/License.txt`）、libusb（LGPL-2.1、SuperCam.app に静的リンク）。
プロトコルの知見は [hbens/geek-szitman-supercamera](https://github.com/hbens/geek-szitman-supercamera)（CC0）による。
