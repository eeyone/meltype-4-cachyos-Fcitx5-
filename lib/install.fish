# =============================================================================
# パッケージのダウンロード・PKGBUILD 生成・ビルド・インストール・クリーンアップ
# =============================================================================

# スクリプト終了時に一時作業ディレクトリ ($WORK_DIR) を削除する
# ただしエラー発生時かつ -v / --verbose 指定時は原因調査のためディレクトリを保持する
function cleanup --on-event fish_exit
    if test -z "$WORK_DIR"
        return
    end
    if test "$FAILED" = true -a "$VERBOSE" = true
        echo "==> [DEBUG] エラー調査のため作業ディレクトリを保持しました: $WORK_DIR" >&2
    else
        rm -rf $WORK_DIR
    end
end

# 指定バージョンをダウンロードし、Arch パッケージとしてビルド・インストール・後片付けを行う
# 引数:
#   target_ver: 導入対象のバージョン（例: 1.8.0-pre.3）
#   pkgver    : PKGBUILD 用に正規化したバージョン（例: 1.8.0pre.3）
function install_meltype_version --argument-names target_ver pkgver
    set -g WORK_DIR (mktemp -d /tmp/meltype-build-XXXXXX)
    log_debug "WORK_DIR=$WORK_DIR"

    echo "==> 作業ディレクトリを作成: $WORK_DIR"
    cd $WORK_DIR

    echo "==> 前提パッケージの確認..."
    sudo pacman -S --needed --noconfirm gtk4 python-gobject fcitx5 curl
    set -l PACMAN_DEP_STATUS $status
    if test $PACMAN_DEP_STATUS -ne 0
        echo "エラー: 前提パッケージの確認・インストールに失敗しました (終了コード: $PACMAN_DEP_STATUS)" >&2
        set FAILED true
        return 1
    end

    echo "==> リリースアセットを確認中 (v$target_ver)..."
    set -l DOWNLOAD_URL (resolve_deb_asset "$target_ver")
    set -l RESOLVE_STATUS $status
    if test $RESOLVE_STATUS -eq 2
        set FAILED true
        return 1
    end

    set -l CURL_OPTS -fLO
    if test "$VERBOSE" = true
        set CURL_OPTS -fLOv
    end

    set -l DEB_NAME ""
    if test $RESOLVE_STATUS -eq 0 -a -n "$DOWNLOAD_URL"
        set DEB_NAME (basename "$DOWNLOAD_URL")
        log_debug "解決されたアセット: DEB_NAME=$DEB_NAME DOWNLOAD_URL=$DOWNLOAD_URL"
        echo "==> Meltype v$target_ver のダウンロード中..."
        echo "    URL: $DOWNLOAD_URL"
        log_debug "実行コマンド: curl $CURL_OPTS $DOWNLOAD_URL"
        curl $CURL_OPTS "$DOWNLOAD_URL"
        set -l CURL_STATUS $status
        if test $CURL_STATUS -ne 0
            echo "エラー: v$target_ver のダウンロードに失敗しました (curl 終了コード: $CURL_STATUS)" >&2
            echo "  リクエスト URL: $DOWNLOAD_URL" >&2
            set FAILED true
            return 1
        end
    else
        # GitHub API が利用できない場合の候補ファイル名フォールバック
        set -l VER_DOT (string replace -a -- '-' '.' "$target_ver")
        set -l VER_TILDE (string replace -a -- '-' '~' "$target_ver")
        set -l VER_UNDER (string replace -a -- '-' '_' "$target_ver")
        set -l CANDIDATE_NAMES
        for v in "$target_ver" "$VER_DOT" "$VER_TILDE" "$VER_UNDER"
            set -l cand "meltype_"$v"_amd64.deb"
            if not contains -- "$cand" $CANDIDATE_NAMES
                set -a CANDIDATE_NAMES "$cand"
            end
        end

        echo "==> Meltype v$target_ver のダウンロード中 (候補ファイル名を順次試行)..."
        set -l DOWNLOADED false
        set -l TRIED_URLS
        for cand in $CANDIDATE_NAMES
            set -l url "https://github.com/$REPO/releases/download/v$target_ver/$cand"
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
            echo "エラー: v$target_ver のダウンロードに失敗しました。" >&2
            echo "  試行した URL:" >&2
            for u in $TRIED_URLS
                echo "    - $u" >&2
            end
            set FAILED true
            return 1
        end
    end

    echo "==> PKGBUILD を生成中..."
    printf "%s\n" \
    "pkgname=meltype-bin" \
    "pkgver=$pkgver" \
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
        if string match -q -- '*-*' "$target_ver"
            echo "  ヒント: pkgver ('$target_ver') にハイフン '-' が含まれている場合、Arch の PKGBUILD 仕様によりビルドエラーになります。" >&2
        end
        set FAILED true
        return 1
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
            return 1
        end
    else
        echo "エラー: パッケージファイルが見つかりませんでした ($WORK_DIR)。" >&2
        set FAILED true
        return 1
    end

    # 不要な旧バージョンファイルのクリーンアップ
    echo "==> 古いバージョンの残骸ファイルをクリーンアップ中..."
    # (A) 旧 install.sh で /usr/local 等に手動配置されたファイルを安全に削除
    sudo sh -c 'rm -rf /usr/local/bin/meltype* /usr/local/lib/*meltype* /usr/local/share/fcitx5/addon/*meltype* /usr/local/share/fcitx5/inputmethod/*meltype* /usr/local/share/meltype /usr/lib/x86_64-linux-gnu/fcitx5/meltype.so 2>/dev/null'

    # (B) スクリプト実行元ディレクトリにある古い .deb や .pkg.tar.zst を整理
    cd $SCRIPT_DIR
    for f in (find "$SCRIPT_DIR" -maxdepth 1 \( -name "meltype_*_amd64.deb" -o -name "meltype-bin-*-x86_64.pkg.tar.zst" \) 2>/dev/null)
        rm -f "$f"
        echo "    -> 旧パッケージファイルを削除しました: "(basename $f)
    end

    # 反映と再ログインの案内
    if pgrep -x fcitx5 >/dev/null; and type -q fcitx5-remote
        # 設定ファイルの変更があれば安全に再読み込み（プロセスは切断しない）
        fcitx5-remote -r >/dev/null 2>&1
    end

    echo ""
    echo "==> 完了しました: Meltype v$target_ver"
    echo "------------------------------------------------------------------"
    echo "【重要】新バージョンのバイナリを完全に反映するため、"
    echo "        一度デスクトップからログアウトして再ログインしてください。"
    echo "        (Wayland 環境では Fcitx5 とコンポジタの再接続が必要です)"
    echo "------------------------------------------------------------------"
    return 0
end
