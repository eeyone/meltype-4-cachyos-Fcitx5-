#!/usr/bin/env fish

set -l FORCE false
set -l TARGET_VER ""
set -l SCRIPT_DIR (pwd)

# 引数のパース（バージョン指定または --force / -f）
for arg in $argv
    switch $arg
        case -f --force
            set FORCE true
        case '*'
            set TARGET_VER $arg
    end
end

# 1. 現在インストールされているバージョンを確認
set -l CURRENT_VER ""
if pacman -Q meltype-bin >/dev/null 2>&1
    set CURRENT_VER (pacman -Q meltype-bin | awk '{print $2}' | cut -d'-' -f1)
    echo "==> インストール済みバージョン: v$CURRENT_VER"
else
    echo "==> Meltype は現在システムにインストールされていません。"
end

# 2. 導入対象のバージョンを決定
if test -n "$TARGET_VER"
    set VERSION $TARGET_VER
    echo "==> 指定されたバージョン: v$VERSION"
else
    echo "==> GitHub API から Meltype の最新リリースを確認中..."
    set -l LATEST_TAG (curl -fsSL https://api.github.com/repos/yksr-melt/Meltype/releases/latest | sed -nE 's/.*"tag_name":\s*"v?([^"]+)".*/\1/p')

    if test -z "$LATEST_TAG"
        echo "エラー: 最新バージョンの取得に失敗しました。ネットワークを確認するか、直接バージョンを指定してください。"
        exit 1
    end

    set VERSION $LATEST_TAG
    echo "==> GitHub 最新リリース: v$VERSION"
end

# 3. バージョン比較（インストール済みかつ --force がない場合）
if test -n "$CURRENT_VER" -a "$FORCE" = false
    set -l CMP (vercmp $VERSION $CURRENT_VER)

    if test $CMP -eq 0
        echo "==> すでに最新バージョン (v$CURRENT_VER) がインストールされています。処理を終了します。"
        echo "    (強制的に再ビルド・再インストールする場合は --force を付けてください)"
        exit 0
    else if test $CMP -lt 0
        echo "==> インストール済み (v$CURRENT_VER) の方が新しいバージョンです (対象: v$VERSION)。"
        echo "    (ダウングレードする場合は --force を付けてください)"
        exit 0
    else
        echo "==> 新しいバージョンが見つかりました: v$CURRENT_VER -> v$VERSION (アップデートを実行します)"
    end
end

# 4. パッケージ作成とインストール
set -l DEB_NAME "meltype_"$VERSION"_amd64.deb"
set -l DOWNLOAD_URL "https://github.com/yksr-melt/Meltype/releases/download/v$VERSION/$DEB_NAME"
set -l WORK_DIR (mktemp -d /tmp/meltype-build-XXXXXX)

function cleanup --on-event fish_exit
    rm -rf $WORK_DIR
end

echo "==> 作業ディレクトリを作成: $WORK_DIR"
cd $WORK_DIR

echo "==> 前提パッケージの確認..."
sudo pacman -S --needed --noconfirm gtk4 python-gobject fcitx5 curl

echo "==> Meltype v$VERSION のダウンロード中..."
if not curl -fLO $DOWNLOAD_URL
    echo "エラー: v$VERSION のダウンロードに失敗しました。"
    exit 1
end

echo "==> PKGBUILD を生成中..."
printf "%s\n" \
"pkgname=meltype-bin" \
"pkgver=$VERSION" \
"pkgrel=1" \
"pkgdesc=\"Meltype IME binary\"" \
"arch=('x86_64')" \
"url=\"https://github.com/yksr-melt/Meltype\"" \
"license=('GPL3')" \
"depends=('gtk4' 'python-gobject')" \
"source=(\"$DEB_NAME\")" \
"sha256sums=('SKIP')" \
"" \
"package() {" \
"    bsdtar -xf data.tar.* -C \"\${pkgdir}/\"" \
"    if [ -d \"\${pkgdir}/usr/lib/x86_64-linux-gnu\" ]; then" \
"        mkdir -p \"\${pkgdir}/usr/lib\"" \
"        cp -a \"\${pkgdir}/usr/lib/x86_64-linux-gnu/.\" \"\${pkgdir}/usr/lib/\"" \
"        rm -rf \"\${pkgdir}/usr/lib/x86_64-linux-gnu\"" \
"    fi" \
"}" > PKGBUILD

echo "==> パッケージをビルド中..."
makepkg -sf --noconfirm

echo "==> システムへ上書きインストール中..."
set -l PKG_FILE (command ls -1 meltype-bin-*-x86_64.pkg.tar.zst | head -n 1)
if test -f "$PKG_FILE"
    sudo pacman -U --overwrite '*' --noconfirm "$PKG_FILE"
else
    echo "エラー: パッケージファイルが見つかりませんでした。"
    exit 1
end

# 5. 不要な旧バージョンファイルのクリーンアップ
echo "==> 古いバージョンの残骸ファイルをクリーンアップ中..."
# (A) 旧 install.sh で /usr/local 等に手動配置されたファイルを安全に削除
sudo sh -c 'rm -rf /usr/local/bin/meltype* /usr/local/lib/*meltype* /usr/local/share/fcitx5/addon/*meltype* /usr/local/share/fcitx5/inputmethod/*meltype* /usr/local/share/meltype /usr/lib/x86_64-linux-gnu/fcitx5/meltype.so 2>/dev/null'

# (B) スクリプト実行元ディレクトリにある古い .deb や .pkg.tar.zst を整理
cd $SCRIPT_DIR
for f in (find "$SCRIPT_DIR" -maxdepth 1 \( -name "meltype_*_amd64.deb" -o -name "meltype-bin-*-x86_64.pkg.tar.zst" \) 2>/dev/null)
    rm -f "$f"
    echo "    -> 旧パッケージファイルを削除しました: "(basename $f)
end

# 6. 反映と再ログインの案内
if pgrep -x fcitx5 > /dev/null -a (type -q fcitx5-remote)
    # 設定ファイルの変更があれば安全に再読み込み（プロセスは切断しない）
    fcitx5-remote -r >/dev/null 2>&1
end

echo ""
echo "==> 完了しました: Meltype v$VERSION"
echo "------------------------------------------------------------------"
echo "【重要】新バージョンのバイナリを完全に反映するため、"
echo "        一度デスクトップからログアウトして再ログインしてください。"
echo "        (Wayland 環境では Fcitx5 とコンポジタの再接続が必要です)"
echo "------------------------------------------------------------------"
