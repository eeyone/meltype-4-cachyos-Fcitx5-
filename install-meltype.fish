#!/usr/bin/env fish
# =============================================================================
# Meltype for Arch Linux インストーラー / 診断ツール（エントリーポイント）
#
# 各機能の実装は機能別に lib/ 配下へ分割しています:
#   - lib/common.fish  : ログ・ヘルプ・バージョン正規化などの共通処理
#   - lib/release.fish : GitHub Releases 照会 (-s / --status、最新取得、.deb 解決)
#   - lib/doctor.fish  : 環境・設定診断レポート (-d / --doctor) と機密マスク
#   - lib/install.fish : パッケージのダウンロード・ビルド・インストール・掃除
#   - lib/py/*.py      : JSON 解析・環境チェック・マスク処理の Python ヘルパー
# =============================================================================

set -g SCRIPT_NAME (status filename)
set -g BASE_DIR (realpath (status dirname))
set -g LIB_DIR "$BASE_DIR/lib"
set -g PY_DIR "$LIB_DIR/py"
set -g SCRIPT_DIR (pwd)
set -g REPO "yksr-melt/Meltype"

set -l FORCE false
set -l SHOW_STATUS false
set -l SHOW_DOCTOR false
set -g MASK_SENSITIVE true
set -g DOCTOR_DELAY 0
set -g APP_FILTERS
set -g VERBOSE false
set -g FAILED false
set -g WORK_DIR ""
set -l TARGET_VER ""

# 機能モジュールを読み込む
source "$LIB_DIR/common.fish"
source "$LIB_DIR/release.fish"
source "$LIB_DIR/doctor.fish"
source "$LIB_DIR/install.fish"

# -----------------------------------------------------------------------------
# 0. 引数のパース
# -----------------------------------------------------------------------------
set -l EXPECT_APP false
set -l EXPECT_DELAY false
for arg in $argv
    if test "$EXPECT_APP" = true
        set -a APP_FILTERS "$arg"
        set EXPECT_APP false
        continue
    end
    if test "$EXPECT_DELAY" = true
        set DOCTOR_DELAY "$arg"
        set EXPECT_DELAY false
        continue
    end
    switch $arg
        case -s --status -l --list
            set SHOW_STATUS true
        case -d --doctor --report
            set SHOW_DOCTOR true
        case --no-mask --raw
            set MASK_SENSITIVE false
        case -m --mask-home --redact
            set MASK_SENSITIVE true
        case -a --app
            set EXPECT_APP true
        case '--app=*'
            set -a APP_FILTERS (string replace -r '^--app=' '' -- $arg)
        case --delay
            set EXPECT_DELAY true
        case '--delay=*'
            set DOCTOR_DELAY (string replace -r '^--delay=' '' -- $arg)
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

if test "$EXPECT_APP" = true
    echo "エラー: --app / -a にはアプリ名を指定してください。" >&2
    show_usage >&2
    exit 1
end

if test "$EXPECT_DELAY" = true
    echo "エラー: --delay には待機秒数（0 以上の整数）を指定してください。" >&2
    show_usage >&2
    exit 1
end

if not string match -qr '^[0-9]+$' -- "$DOCTOR_DELAY"
    echo "エラー: --delay は 0 以上の整数で指定してください: $DOCTOR_DELAY" >&2
    exit 1
end

log_debug "FORCE=$FORCE SHOW_STATUS=$SHOW_STATUS SHOW_DOCTOR=$SHOW_DOCTOR MASK_SENSITIVE=$MASK_SENSITIVE DOCTOR_DELAY=$DOCTOR_DELAY APP_FILTERS='$APP_FILTERS' VERBOSE=$VERBOSE TARGET_VER='$TARGET_VER' SCRIPT_DIR='$SCRIPT_DIR'"

# -----------------------------------------------------------------------------
# 1. 現在インストールされているバージョンを確認
# -----------------------------------------------------------------------------
set -l CURRENT_VER (get_installed_version)
if test -n "$CURRENT_VER"
    echo "==> インストール済みバージョン: v$CURRENT_VER"
else
    echo "==> Meltype は現在システムにインストールされていません。"
end

# 診断レポート (-d / --doctor) の実行
if test "$SHOW_DOCTOR" = true
    if test "$DOCTOR_DELAY" -gt 0
        echo "==> $DOCTOR_DELAY 秒後に診断を実行します（対象アプリへフォーカスを移してください）..." >&2
        sleep $DOCTOR_DELAY
    end
    if test "$MASK_SENSITIVE" = true
        show_bug_report_info "$CURRENT_VER" | redact_report_stream
        exit $pipestatus[1]
    else
        show_bug_report_info "$CURRENT_VER"
        exit $status
    end
end

# リリース状況確認 (-s / --status) の実行
if test "$SHOW_STATUS" = true
    show_release_status "$CURRENT_VER"
    exit $status
end

# -----------------------------------------------------------------------------
# 2. 導入対象のバージョンを決定
# -----------------------------------------------------------------------------
set -l VERSION ""
if test -n "$TARGET_VER"
    set VERSION "$TARGET_VER"
    echo "==> 指定されたバージョン: v$VERSION"
else
    set VERSION (fetch_latest_version)
    if test $status -ne 0 -o -z "$VERSION"
        exit 1
    end
    echo "==> GitHub 最新リリース: v$VERSION"
end

set -l PKGVER (normalize_pkgver "$VERSION")
log_debug "VERSION=$VERSION PKGVER=$PKGVER"

# -----------------------------------------------------------------------------
# 3. バージョン比較（インストール済みかつ --force がない場合）
# -----------------------------------------------------------------------------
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

# -----------------------------------------------------------------------------
# 4. パッケージ作成・インストール・クリーンアップ
# -----------------------------------------------------------------------------
install_meltype_version "$VERSION" "$PKGVER"
exit $status
