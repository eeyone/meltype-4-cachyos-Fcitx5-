#!/usr/bin/env fish

set -l FORCE false
set -g VERBOSE false
set -l TARGET_VER ""
set -l SCRIPT_DIR (pwd)
set -g REPO "yksr-melt/Meltype"
set -g FAILED false

function log_debug
    if test "$VERBOSE" = true
        echo "[DEBUG] $argv" >&2
    end
end

function show_usage
    echo "使い方: "(status filename)" [オプション] [バージョン]"
    echo ""
    echo "オプション:"
    echo "  -f, --force    同じバージョンやダウングレードでも強制的に再インストール"
    echo "  -v, --verbose  詳細なデバッグログを表示（エラー時は作業ディレクトリも保持）"
    echo "  -h, --help     このヘルプを表示"
end

# 引数のパース（バージョン指定またはオプション）
for arg in $argv
    switch $arg
        case -f --force
            set FORCE true
        case -v --verbose
            set VERBOSE true
        case -h --help
            show_usage
            exit 0
        case '-*'
            echo "エラー: 不明なオプションです: $arg" >&2
            show_usage >&2
            exit 1
        case '*'
            set TARGET_VER (string replace -r '^v' '' -- $arg)
    end
end

log_debug "FORCE=$FORCE VERBOSE=$VERBOSE TARGET_VER='$TARGET_VER' SCRIPT_DIR='$SCRIPT_DIR'"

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
    set -l API_URL "https://api.github.com/repos/$REPO/releases/latest"
    echo "==> GitHub API から Meltype の最新リリースを確認中..."
    log_debug "GET $API_URL"

    set -l API_TMP (mktemp /tmp/meltype-api-XXXXXX.json)
    set -l HTTP_CODE (curl -sS -L -o "$API_TMP" -w "%{http_code}" "$API_URL")
    set -l CURL_STATUS $status
    log_debug "HTTP_CODE=$HTTP_CODE CURL_STATUS=$CURL_STATUS"

    set -l LATEST_TAG ""
    if test $CURL_STATUS -eq 0 -a "$HTTP_CODE" = "200"
        set LATEST_TAG (sed -nE 's/.*"tag_name":\s*"v?([^"]+)".*/\1/p' "$API_TMP" | head -n 1)
    end

    if test -z "$LATEST_TAG"
        echo "エラー: 最新バージョンの取得に失敗しました。" >&2
        echo "  API URL: $API_URL" >&2
        echo "  HTTP ステータス: $HTTP_CODE (curl 終了コード: $CURL_STATUS)" >&2
        if test "$VERBOSE" = true -a -s "$API_TMP"
            echo "  レスポンス先頭:" >&2
            head -n 20 "$API_TMP" >&2
        end
        rm -f "$API_TMP"
        exit 1
    end

    rm -f "$API_TMP"
    set VERSION $LATEST_TAG
    echo "==> GitHub 最新リリース: v$VERSION"
end

# Arch PKGBUILD の pkgver はハイフン '-' を含められないため正規化
# プレリリース表記 (例: 1.8.0-pre.3 -> 1.8.0pre.3) はハイフンを除去して vercmp で 1.8.0 > 1.8.0pre.3 となるようにする
set -l PKGVER (string replace -ri -- '-(alpha|beta|rc|pre)' '$1' "$VERSION")
set PKGVER (string replace -ra -- '[:/\-\s]' '.' "$PKGVER")
log_debug "VERSION=$VERSION PKGVER=$PKGVER"

# 3. バージョン比較（インストール済みかつ --force がない場合）
if test -n "$CURRENT_VER" -a "$FORCE" = false
    set -l CMP (vercmp $PKGVER $CURRENT_VER)
    log_debug "vercmp $PKGVER $CURRENT_VER -> $CMP"

    if test $CMP -eq 0
        echo "==> すでに最新バージョン (v$CURRENT_VER) がインストールされています。処理を終了します。"
        echo "    (強制的に再ビルド・再インストールする場合は --force を付けてください)"
        exit 0
    else if test $CMP -lt 0
        echo "==> インストール済み (v$CURRENT_VER) の方が新しいバージョンです (対象: v$VERSION / pkgver: $PKGVER)。"
        echo "    (ダウングレードする場合は --force を付けてください)"
        exit 0
    else
        echo "==> 新しいバージョンが見つかりました: v$CURRENT_VER -> v$VERSION (アップデートを実行します)"
    end
end

# 4. パッケージ作成とインストール
set -g WORK_DIR (mktemp -d /tmp/meltype-build-XXXXXX)
log_debug "WORK_DIR=$WORK_DIR"

function cleanup --on-event fish_exit
    if test "$FAILED" = true -a "$VERBOSE" = true
        echo "==> [DEBUG] エラー調査のため作業ディレクトリを保持しました: $WORK_DIR" >&2
    else
        rm -rf $WORK_DIR
    end
end

function show_recent_release_tags
    set -l LIST_API_URL "https://api.github.com/repos/$REPO/releases?per_page=10"
    set -l LIST_JSON "$WORK_DIR/releases-list.json"
    log_debug "GET $LIST_API_URL"
    set -l LIST_HTTP (curl -sS -L -o "$LIST_JSON" -w "%{http_code}" "$LIST_API_URL")
    if test "$LIST_HTTP" = "200"
        set -l TAGS (sed -nE 's/.*"tag_name":\s*"([^"]+)".*/\1/p' "$LIST_JSON")
        if test (count $TAGS) -gt 0
            echo "  -> 最近のリリース タグ一覧 (プレリリース含む):" >&2
            for t in $TAGS
                echo "     - $t" >&2
            end
        end
    end
end

function resolve_deb_asset --argument-names target_ver
    set -l TAG_CANDIDATES "v$target_ver" "$target_ver"
    set -l TAG_JSON "$WORK_DIR/release-tag.json"
    set -l FOUND_TAG ""
    set -l LAST_HTTP ""

    for tag in $TAG_CANDIDATES
        set -l TAG_API_URL "https://api.github.com/repos/$REPO/releases/tags/$tag"
        log_debug "GET $TAG_API_URL"
        set LAST_HTTP (curl -sS -L -o "$TAG_JSON" -w "%{http_code}" "$TAG_API_URL")
        log_debug "TAG=$tag HTTP=$LAST_HTTP"
        if test "$LAST_HTTP" = "200"
            set FOUND_TAG "$tag"
            break
        else if test "$LAST_HTTP" != "404"
            break
        end
    end

    if test -n "$FOUND_TAG"
        set -l ASSETS (sed -nE 's/.*"browser_download_url":\s*"([^"]+)".*/\1/p' "$TAG_JSON")
        # 1) meltype*amd64.deb に一致するアセットを優先検索
        for asset in $ASSETS
            if string match -qi -- '*/meltype*amd64.deb' "$asset"
                echo "$asset"
                return 0
            end
        end
        # 2) その他の *_amd64.deb / *-amd64.deb にフォールバック
        for asset in $ASSETS
            if string match -qi -- '*amd64.deb' "$asset"
                echo "$asset"
                return 0
            end
        end

        echo "エラー: リリース '$FOUND_TAG' に amd64 向け .deb アセットが見つかりませんでした。" >&2
        if test (count $ASSETS) -gt 0
            echo "  -> このリリースに存在するアセット一覧:" >&2
            for asset in $ASSETS
                echo "     - $asset" >&2
            end
        else
            echo "  -> このリリースにはアセット（添付ファイル）が存在しません。" >&2
        end
        return 2
    else if test "$LAST_HTTP" = "404"
        echo "エラー: リリース タグ 'v$target_ver' (または '$target_ver') が GitHub に見つかりませんでした (HTTP 404)。" >&2
        echo "  確認先: https://github.com/$REPO/releases" >&2
        show_recent_release_tags
        return 2
    else
        # API レート制限等の一時エラー時は候補ファイル名によるフォールバックを許可
        log_debug "GitHub Releases API の照会に失敗 (HTTP $LAST_HTTP)。候補ファイル名へフォールバックします。"
        return 1
    end
end

echo "==> 作業ディレクトリを作成: $WORK_DIR"
cd $WORK_DIR

echo "==> 前提パッケージの確認..."
sudo pacman -S --needed --noconfirm gtk4 python-gobject fcitx5 curl
set -l PACMAN_DEP_STATUS $status
if test $PACMAN_DEP_STATUS -ne 0
    echo "エラー: 前提パッケージの確認・インストールに失敗しました (終了コード: $PACMAN_DEP_STATUS)" >&2
    set FAILED true
    exit 1
end

echo "==> リリースアセットを確認中 (v$VERSION)..."
set -l DOWNLOAD_URL (resolve_deb_asset "$VERSION")
set -l RESOLVE_STATUS $status
if test $RESOLVE_STATUS -eq 2
    set FAILED true
    exit 1
end

set -l CURL_OPTS -fLO
if test "$VERBOSE" = true
    set CURL_OPTS -fLOv
end

set -l DEB_NAME ""
if test $RESOLVE_STATUS -eq 0 -a -n "$DOWNLOAD_URL"
    set DEB_NAME (basename "$DOWNLOAD_URL")
    log_debug "解決されたアセット: DEB_NAME=$DEB_NAME DOWNLOAD_URL=$DOWNLOAD_URL"
    echo "==> Meltype v$VERSION のダウンロード中..."
    echo "    URL: $DOWNLOAD_URL"
    log_debug "実行コマンド: curl $CURL_OPTS $DOWNLOAD_URL"
    curl $CURL_OPTS "$DOWNLOAD_URL"
    set -l CURL_STATUS $status
    if test $CURL_STATUS -ne 0
        echo "エラー: v$VERSION のダウンロードに失敗しました (curl 終了コード: $CURL_STATUS)" >&2
        echo "  リクエスト URL: $DOWNLOAD_URL" >&2
        set FAILED true
        exit 1
    end
else
    # GitHub API が利用できない場合の候補ファイル名フォールバック
    set -l VER_DOT (string replace -a -- '-' '.' "$VERSION")
    set -l VER_TILDE (string replace -a -- '-' '~' "$VERSION")
    set -l VER_UNDER (string replace -a -- '-' '_' "$VERSION")
    set -l CANDIDATE_NAMES
    for v in "$VERSION" "$VER_DOT" "$VER_TILDE" "$VER_UNDER"
        set -l cand "meltype_"$v"_amd64.deb"
        if not contains -- "$cand" $CANDIDATE_NAMES
            set -a CANDIDATE_NAMES "$cand"
        end
    end

    echo "==> Meltype v$VERSION のダウンロード中 (候補ファイル名を順次試行)..."
    set -l DOWNLOADED false
    set -l TRIED_URLS
    for cand in $CANDIDATE_NAMES
        set -l url "https://github.com/$REPO/releases/download/v$VERSION/$cand"
        set -a TRIED_URLS "$url"
        echo "    URL: $url"
        log_debug "実行コマンド: curl $CURL_OPTS $url"
        if curl $CURL_OPTS "$url"
            set DEB_NAME "$cand"
            set DOWNLOAD_URL "$url"
            set DOWNLOADED true
            break
        end
    end

    if test "$DOWNLOADED" = false
        echo "エラー: v$VERSION のダウンロードに失敗しました。" >&2
        echo "  試行した URL:" >&2
        for u in $TRIED_URLS
            echo "    - $u" >&2
        end
        set FAILED true
        exit 1
    end
end

echo "==> PKGBUILD を生成中..."
printf "%s\n" \
"pkgname=meltype-bin" \
"pkgver=$PKGVER" \
"pkgrel=1" \
"pkgdesc=\"Meltype IME binary\"" \
"arch=('x86_64')" \
"url=\"https://github.com/$REPO\"" \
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

if test "$VERBOSE" = true
    log_debug "生成された PKGBUILD:"
    cat PKGBUILD >&2
end

echo "==> パッケージをビルド中..."
makepkg -sf --noconfirm
set -l MAKEPKG_STATUS $status
if test $MAKEPKG_STATUS -ne 0
    echo "エラー: makepkg によるビルドに失敗しました (終了コード: $MAKEPKG_STATUS)" >&2
    if string match -q -- '*-*' "$VERSION"
        echo "  ヒント: pkgver ('$VERSION') にハイフン '-' が含まれている場合、Arch の PKGBUILD 仕様によりビルドエラーになります。" >&2
    end
    set FAILED true
    exit 1
end

echo "==> システムへ上書きインストール中..."
set -l PKG_FILE (command ls -1 meltype-bin-*-x86_64.pkg.tar.zst 2>/dev/null | head -n 1)
if test -f "$PKG_FILE"
    log_debug "PKG_FILE=$PKG_FILE"
    sudo pacman -U --overwrite '*' --noconfirm "$PKG_FILE"
    set -l PACMAN_U_STATUS $status
    if test $PACMAN_U_STATUS -ne 0
        echo "エラー: pacman によるインストールに失敗しました (終了コード: $PACMAN_U_STATUS)" >&2
        set FAILED true
        exit 1
    end
else
    echo "エラー: パッケージファイルが見つかりませんでした ($WORK_DIR)。" >&2
    set FAILED true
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
