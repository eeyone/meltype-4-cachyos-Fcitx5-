# =============================================================================
# 共通ヘルパー（ログ出力・ヘルプ表示・バージョン取得・pkgver 正規化）
# =============================================================================

# -v / --verbose が有効な場合のみ、デバッグメッセージを標準エラー出力へ表示する
function log_debug
    if test "$VERBOSE" = true
        echo "[DEBUG] $argv" >&2
    end
end

# コマンドの使い方と利用可能なオプション一覧を表示する
function show_usage
    echo "使い方: $SCRIPT_NAME [オプション] [バージョン]"
    echo ""
    echo "オプション:"
    echo "  -s, --status      インストール済みバージョンと GitHub リリース状況を表示"
    echo "  -d, --doctor      設置ファイル・設定値・バグ報告用の環境情報を一括表示（既定で機密情報をマスク）"
    echo "  -a, --app <名前>  -d 実行時に AppRules を指定アプリ名で絞り込み（カンマ区切り・複数指定可）"
    echo "  --delay <秒>      -d 実行前に指定秒数待機（別アプリへフォーカス移動して fcitx5 DebugInfo を取得する用途）"
    echo "  --no-mask         -d 実行時のマスク（ホームディレクトリ・認証情報・プライベートIP等）を解除"
    echo "  -f, --force       同じバージョンやダウングレードでも強制的に再インストール"
    echo "  -v, --verbose     詳細なデバッグログを表示（エラー時は作業ディレクトリも保持）"
    echo "  -h, --help        このヘルプを表示"
end

# 現在インストール済みの meltype-bin バージョンを取得して標準出力へ返す（未導入時は空）
function get_installed_version
    if pacman -Q meltype-bin >/dev/null 2>&1
        pacman -Q meltype-bin | awk '{print $2}' | cut -d'-' -f1
    end
end

# GitHub のバージョン文字列を Arch PKGBUILD の pkgver 形式へ正規化する
# プレリリース表記 (例: 1.8.0-pre.3 -> 1.8.0pre.3) はハイフンを除去して vercmp で 1.8.0 > 1.8.0pre.3 となるようにする
function normalize_pkgver --argument-names raw_ver
    set -l pkgver (string replace -ri -- '-(alpha|beta|rc|pre)' '$1' "$raw_ver")
    string replace -ra -- '[:/\-\s]' '.' "$pkgver"
end
