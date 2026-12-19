# =============================================================================
# 環境・インストール診断レポート (-d / --doctor) と機密情報マスク
# =============================================================================

# 標準入力に含まれる機密・個人情報（ホームディレクトリ・認証情報・プライベート IP 等）をマスクする
function redact_report_stream
    python3 "$PY_DIR/redact.py" "$HOME"
end

# 現在のインストール状況（各ファイルの設置状況・設定値）およびバグ報告用の環境情報を一括表示する
# 引数:
#   current_ver: 現在インストール済みのパッケージバージョン（未導入時は空文字）
# 備考: 読み取り専用で実行され、sudo・ネットワーク通信・システム変更は行わない
function show_bug_report_info --argument-names current_ver
    set -l SYS_ROOT ""
    if set -q MELTYPE_SYS_ROOT
        set SYS_ROOT "$MELTYPE_SYS_ROOT"
    end

    set -l CONFIG_BASE "$HOME/.config"
    if test -n "$XDG_CONFIG_HOME"
        set CONFIG_BASE "$XDG_CONFIG_HOME"
    end

    set -l DATA_BASE "$HOME/.local/share"
    if test -n "$XDG_DATA_HOME"
        set DATA_BASE "$XDG_DATA_HOME"
    end

    echo "=================================================================="
    echo " Meltype 環境・インストール診断レポート (Bug Report 用)"
    echo "=================================================================="
    echo "生成日時: "(date -Iseconds)
    if test "$MASK_SENSITIVE" = true
        echo "マスク  : 有効 (ホームディレクトリ・認証情報・プライベートIP等をマスク / 解除は --no-mask)"
    else
        echo "マスク  : 無効 (--no-mask 指定。公開前に機密情報が含まれないか確認してください)"
    end
    echo ""

    echo "### 1. システム・デスクトップ環境"
    set -l OS_NAME "不明"
    if test -r "$SYS_ROOT/etc/os-release"
        set -l PRETTY (sed -nE 's/^PRETTY_NAME="?([^"]+)"?$/\1/p' "$SYS_ROOT/etc/os-release" | head -n 1)
        if test -n "$PRETTY"
            set OS_NAME "$PRETTY"
        end
    end
    printf "  %-20s: %s\n" "OS" "$OS_NAME"
    printf "  %-20s: %s (%s)\n" "カーネル" (uname -r) (uname -m)
    printf "  %-20s: %s\n" "Fish" (fish --version)
    printf "  %-20s: %s\n" "XDG_SESSION_TYPE" (test -n "$XDG_SESSION_TYPE"; and echo "$XDG_SESSION_TYPE"; or echo "(未設定)")
    printf "  %-20s: %s\n" "XDG_CURRENT_DESKTOP" (test -n "$XDG_CURRENT_DESKTOP"; and echo "$XDG_CURRENT_DESKTOP"; or echo "(未設定)")
    printf "  %-20s: %s\n" "DESKTOP_SESSION" (test -n "$DESKTOP_SESSION"; and echo "$DESKTOP_SESSION"; or echo "(未設定)")
    printf "  %-20s: %s\n" "GTK_IM_MODULE" (test -n "$GTK_IM_MODULE"; and echo "$GTK_IM_MODULE"; or echo "(未設定)")
    printf "  %-20s: %s\n" "QT_IM_MODULE" (test -n "$QT_IM_MODULE"; and echo "$QT_IM_MODULE"; or echo "(未設定)")
    printf "  %-20s: %s\n" "XMODIFIERS" (test -n "$XMODIFIERS"; and echo "$XMODIFIERS"; or echo "(未設定)")
    printf "  %-20s: %s\n" "SDL_IM_MODULE" (test -n "$SDL_IM_MODULE"; and echo "$SDL_IM_MODULE"; or echo "(未設定)")
    printf "  %-20s: %s\n" "GLFW_IM_MODULE" (test -n "$GLFW_IM_MODULE"; and echo "$GLFW_IM_MODULE"; or echo "(未設定)")

    # Wayland / GTK_IM_MODULE 競合チェック & 設定元ファイル探索
    python3 "$PY_DIR/doctor_check.py" wayland "$SYS_ROOT" "$CONFIG_BASE" "$HOME" "$XDG_SESSION_TYPE" "$GTK_IM_MODULE"
    echo ""

    echo "### 2. パッケージ情報"
    for pkg in meltype-bin fcitx5 fcitx5-gtk fcitx5-qt fcitx5-configtool gtk4 python-gobject curl
        set -l PKG_INFO (pacman -Q "$pkg" 2>/dev/null)
        if test $status -eq 0 -a -n "$PKG_INFO"
            printf "  %-18s: %s\n" "$pkg" "$PKG_INFO"
        else
            printf "  %-18s: 未インストール\n" "$pkg"
        end
    end
    echo ""

    echo "### 3. プロセス・稼働状況"
    set -l FCITX_PROC (pgrep -a -x fcitx5 2>/dev/null)
    if test $status -eq 0 -a -n "$FCITX_PROC"
        echo "  fcitx5            : 稼働中 ($FCITX_PROC)"
        if type -q fcitx5-remote
            set -l CUR_IM (fcitx5-remote -n 2>/dev/null)
            if test $status -eq 0 -a -n "$CUR_IM"
                echo "  fcitx5-remote -n  : $CUR_IM"
            else
                echo "  fcitx5-remote -n  : 応答なし"
            end
        end
        if type -q dbus-send
            set -l DBUS_DEBUG (dbus-send --session --print-reply --dest=org.fcitx.Fcitx5 /controller org.fcitx.Fcitx.Controller1.DebugInfo 2>/dev/null)
            if test $status -eq 0 -a (count $DBUS_DEBUG) -gt 0
                echo "  fcitx5 DebugInfo  :"
                for line in $DBUS_DEBUG
                    echo "    $line"
                end
            else
                echo "  fcitx5 DebugInfo  : (取得不可)"
            end
        end
    else
        echo "  fcitx5            : 停止中"
    end

    set -l MOZC_PROC (pgrep -a -f '/opt/meltype/mozc/' 2>/dev/null)
    if test $status -eq 0 -a -n "$MOZC_PROC"
        echo "  mozc_helper       : 稼働中 ($MOZC_PROC)"
    else
        echo "  mozc_helper       : 停止中"
    end

    set -l ZENZAI_PROC (pgrep -a -f '/opt/meltype/zenzai/llama-server' 2>/dev/null)
    if test $status -eq 0 -a -n "$ZENZAI_PROC"
        echo "  zenzai(llama)     : 稼働中 ($ZENZAI_PROC)"
    else
        echo "  zenzai(llama)     : 停止中"
    end
    echo ""

    echo "### 4. ファイル設置状況"
    if test -n "$current_ver"
        set -l PKG_FILES (pacman -Ql meltype-bin 2>/dev/null)
        set -l PKG_FILE_COUNT (count $PKG_FILES)
        echo "  pacman 管理ファイル数: $PKG_FILE_COUNT 件"

        set -l QKK_OUT (pacman -Qkk meltype-bin 2>&1)
        set -l QKK_STATUS $status
        if test $QKK_STATUS -eq 0
            echo "  pacman -Qkk 整合性  : OK"
        else
            echo "  pacman -Qkk 整合性  : 警告あり"
            set -l QKK_LIMIT 20
            if test "$VERBOSE" = true
                set QKK_LIMIT (count $QKK_OUT)
            end
            set -l shown 0
            for line in $QKK_OUT
                set shown (math $shown + 1)
                if test $shown -le $QKK_LIMIT
                    echo "    $line"
                end
            end
            if test (count $QKK_OUT) -gt $QKK_LIMIT
                echo "    ... (他 "(math (count $QKK_OUT) - $QKK_LIMIT)" 行省略。全件表示は -d -v を使用)"
                echo "    $QKK_OUT[-1]"
            end
        end
    end

    set -l APP_FILTER_CSV (string join ',' -- $APP_FILTERS)
    python3 "$PY_DIR/doctor_check.py" files "$SYS_ROOT" "$CONFIG_BASE" "$DATA_BASE" "$VERBOSE" "$APP_FILTER_CSV"

    if test "$VERBOSE" = true -a -n "$current_ver"
        echo ""
        echo "### 6. pacman 管理ファイル一覧 (-v)"
        pacman -Ql meltype-bin 2>/dev/null | sed 's/^/  /'
    end

    return 0
end
