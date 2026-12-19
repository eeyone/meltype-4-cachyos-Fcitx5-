# Meltype for Arch Linux (meltype-bin)

Meltype（Fcitx5 向け日本語入力エンジン）の公式 GitHub リリース（Debian/Ubuntu 向け `.deb`）を、Arch Linux 環境向けに Arch パッケージ（`meltype-bin`）としてビルドし、`pacman` で安全に導入・更新するためのスクリプト群です。

---

## 目的・背景

* **公式リリースの制限**: Meltype の公式バイナリは Debian 形式（`meltype_x.y.z_amd64.deb`）のみ提供されています。
* **pacman 管理の重要性**: 手動で `/usr/local` 等にファイルを展開・コピーすると、アンインストールや依存関係の管理、バージョン更新時のクリーンアップが困難になります。
* **解決策**: Debian パッケージを展開し、Debian 固有のライブラリパス（`/usr/lib/x86_64-linux-gnu`）を Arch 標準（`/usr/lib`）へ再配置した上で、Arch Linux 標準の `PKGBUILD` 経由でパッケージングして導入します。

---

## ファイル構成

| ファイル | 役割 |
| :--- | :--- |
| `install-meltype.fish` | エントリーポイント（引数パースと各機能モジュールの呼び出し） |
| `lib/common.fish` | 共通ヘルパー（ログ出力・ヘルプ・導入バージョン取得・`pkgver` 正規化） |
| `lib/release.fish` | GitHub Releases 照会（`-s` / `--status`、最新タグ取得、`.deb` アセット解決） |
| `lib/doctor.fish` | 環境・インストール診断レポート（`-d` / `--doctor`）とマスク適用 |
| `lib/install.fish` | ダウンロード・`PKGBUILD` 生成・`makepkg`・`pacman -U`・旧ファイル掃除 |
| `lib/py/parse_release.py` | GitHub Releases API の JSON 解析・一覧整形ヘルパー |
| `lib/py/doctor_check.py` | Wayland/IM 環境チェック・ファイル設置確認・`config.json` (`AppRules`) 解析 |
| `lib/py/redact.py` | GitHub 投稿用の機密情報マスク処理（`$HOME`・認証情報・プライベート IP 等） |
| `PKGBUILD` | 手動ビルドや AUR 向け、または参考用の PKGBUILD テンプレート |
| `tests/test_install_meltype.py` | 外部コマンドをモック化して `install-meltype.fish` の全フローを安全に検証する自動テストスイート |
| `README.md` | 本ドキュメント |

---

## 使い方

### 1. 通常のインストール / アップデート

最新バージョンを GitHub Releases API から自動取得し、未インストールまたは新しいバージョンが存在する場合のみ更新します。

```fish
./install-meltype.fish
```

### 2. 特定バージョンの指定インストール

特定のバージョン（例: `1.6.0`）を指定して導入したい場合：

```fish
./install-meltype.fish 1.6.0
```

### 3. 強制再インストール / ダウングレード

すでに同じバージョンがインストールされている場合でも、強制的に再ビルド・上書きインストールする場合や、古いバージョンへダウングレードしたい場合は `-f` または `--force` を指定します。

```fish
# 最新版を強制再インストール
./install-meltype.fish --force

# 特定バージョンを強制指定
./install-meltype.fish -f 1.5.0
```

### 4. リリース状況の確認

現在インストール済みのバージョンと、GitHub の最新正式版・プレリリース版・最近のリリース一覧（`amd64.deb` の有無含む）を確認する場合は `-s` または `--status`（エイリアス: `-l`, `--list`）を指定します。インストール処理は行われません。

```fish
# リリース状況を表示
./install-meltype.fish -s

# アセット名やリリース URL も含めて詳細表示
./install-meltype.fish -s -v
```

### 5. インストール状況・バグ報告用環境情報の一括表示

現在のインストール状況（主要ファイルの設置状況・`pacman` 整合性・旧残骸の有無・設定ファイルの内容）と、バグ報告の基礎となる環境情報（OS・カーネル・Wayland/X11・IME 環境変数・関連パッケージ・プロセス稼働状況）を一括表示するには `-d` または `--doctor`（エイリアス: `--report`）を指定します。読み取り専用で実行され、**既定でホームディレクトリ・認証情報・プライベート IP 等が自動マスク**されるため、そのまま GitHub Issue へ貼り付けられます。

```fish
# 環境・インストール診断レポートを表示（既定で機密情報をマスク、AppRules は Linux 向けのみ抽出）
./install-meltype.fish -d

# AppRules を特定のアプリ名で絞り込んで表示（カンマ区切り・複数指定可）
./install-meltype.fish -d -a ghostty,alacritty

# 3 秒待機してから実行（別アプリへフォーカスを移して fcitx5 DebugInfo の program:/frontend を取得）
./install-meltype.fish -d --delay 3 -a ghostty

# fcitx5/config・AppRules 全件・pacman 管理ファイル全一覧も含めて表示（マスクは維持）
./install-meltype.fish -d -v

# ローカル調査用にマスクを解除して生値を表示（エイリアス: --raw）
./install-meltype.fish -d --no-mask
```

#### `fcitx5 DebugInfo` の見方（注目ポイント）

`./install-meltype.fish -d --delay 3` 実行後、3 秒以内に対象アプリ（例: Ghostty）をクリックしてフォーカスすると、`### 3. プロセス・稼働状況` の `fcitx5 DebugInfo` に以下のような行が出力されます。

```text
IC [9a51f52a...] program:com.mitchellh.ghostty frontend:wayland cap:100000072 focus:1
```

注目すべき項目は以下の 4 点です：

| 項目 | 見方・判定ポイント |
| :--- | :--- |
| **`focus:1`** | 取得時にフォーカスしていたアプリを示す（対象アプリが `focus:1` になっていない場合は `--delay` の秒数内にフォーカスを移して再実行） |
| **`frontend:`** | `frontend:wayland` なら Wayland ネイティブ (`waylandim`) 経由、`frontend:dbus` や `frontend:fcitx5-gtk` なら `GTK_IM_MODULE=fcitx` 経由 |
| **`program:`** | アプリ名 / Wayland `app_id`（例: `com.mitchellh.ghostty`）。ここが空の場合は Meltype のアプリ別設定 (`AppRules`) が一致しない |
| **`cap:`** | 入力欄の属性ビットフラグ（16 進数）。`100000072` のように `0x100000000` ビットが立っていればターミナル (`CapabilityFlag::Terminal`) として認識されている（一般アプリは `80072` 等） |

> **Wayland 環境での注意**: KDE Plasma の仮想キーボードで `Fcitx 5 Wayland Launcher` を選んでいても、`~/.config/fish/config.fish` 等に `GTK_IM_MODULE=fcitx` が残っていると `frontend:wayland` にならず `fcitx5-gtk` 経由になります。`-d` 出力の `IM 環境変数の定義元候補` を確認し、不要な `GTK_IM_MODULE` / `QT_IM_MODULE` を外して再ログインしてください。

### 6. 詳細ログ出力（デバッグ）

`-v` または `--verbose` を付けると、API リクエスト・ダウンロード URL・`curl` の詳細・生成した `PKGBUILD` などを出力します（エラー時は調査用に一時作業ディレクトリを保持します）。

```fish
./install-meltype.fish -v --force 1.8.0-pre.3
```

---

## `install-meltype.fish` の実行フロー

スクリプトは以下の順序で安全に処理を行います。

```mermaid
flowchart TD
    A[引数パース\n--force やバージョン指定] --> B[現在インストール済みの\nバージョン確認 pacman -Q]
    B --> C[導入対象バージョンの確定\n指定値 or GitHub API 最新取得]
    C --> D{vercmp による比較}
    D -- 同一 & force なし --> E[最新のため終了]
    D -- インストール済みの方が新しい & force なし --> F[ダウングレード警告で終了]
    D -- 更新対象 or force あり --> G[一時作業ディレクトリ作成 /tmp]
    G --> H[前提パッケージの確認\ngtk4 python-gobject fcitx5 curl]
    H --> I[GitHub から .deb をダウンロード]
    I --> J[PKGBUILD の動的生成]
    J --> K[makepkg -sf によるパッケージビルド]
    K --> L[pacman -U による上書きインストール]
    L --> M[旧式手動インストールの残骸をクリーンアップ]
    M --> N[設定の安全な再読込 & 再ログイン案内を表示]
    N --> O[完了]
```

---

## 技術的なポイント・仕様メモ

### 1. Debian から Arch へのパス再配置

Debian パッケージ内のライブラリは `/usr/lib/x86_64-linux-gnu` に配置されています。
`PKGBUILD` の `package()` 関数内でこれを Arch 標準の `/usr/lib` に移動しています。

```bash
package() {
    bsdtar -xf data.tar.* -C "${pkgdir}/"
    if [ -d "${pkgdir}/usr/lib/x86_64-linux-gnu" ]; then
        mkdir -p "${pkgdir}/usr/lib"
        cp -a "${pkgdir}/usr/lib/x86_64-linux-gnu/." "${pkgdir}/usr/lib/"
        rm -rf "${pkgdir}/usr/lib/x86_64-linux-gnu"
    fi
}
```

### 2. Fish シェル環境での安全性

* **`command ls -1` の使用**: ユーザー環境で `ls` が `eza` 等（詳細表示オプション付き）にエイリアスされている場合でも、純粋なファイルパスのみを取得できるようにしています。
* **ワイルドカード未マッチ対策**: Fish ではマッチするファイルが存在しないワイルドカード（`*`）を展開するとエラー（`No matches for wildcard`）で中断するため、残骸クリーンアップは `sudo sh -c 'rm -rf ...'` や `find` を通じて安全に実行しています。

### 3. Wayland 環境における更新反映（ログアウト・再ログイン）

* **Wayland（KWin）の入力プロトコル仕様**: Wayland セッション中、Fcitx5 はウィンドウマネージャ（KWin 等）と直接専用プロトコルで結合しています。スクリプト等から強制的に Fcitx5 プロセスを終了・再起動すると、Wayland 接続の再取得に失敗して XWayland にフォールバックし、Wayland ネイティブアプリ上で日本語入力ができなくなります。
* **運用方針**: スクリプト側では無理なデーモン再起動を行わず、インストール完了後に **「デスクトップから一度ログアウトして再ログイン」** を案内する方針としています。再ログインすることで、KWin と Fcitx5 の接続がクリーンに確立され、新バージョンのバイナリが確実に読み込まれます。

---

## アンインストール方法

`pacman` の管理下に置かれているため、不要になった場合は通常のパッケージと同様に完全に削除できます。

```bash
sudo pacman -R meltype-bin
```

---

## テストの実行

`tests/test_install_meltype.py` では、`curl`・`pacman`・`sudo`・`makepkg` などを一時ディレクトリ内のモックに差し替えることで、ネットワーク接続・root 権限・システム変更なしで `install-meltype.fish` の動作を検証できます。

```fish
python3 -m unittest discover -s tests -v
```
