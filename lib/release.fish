# =============================================================================
# GitHub Releases 照会（-s / --status、最新タグ取得、.deb アセット解決）
# =============================================================================

# GitHub Releases API から最新のリリース一覧を取得し、導入済みバージョンと併せて表示する
# 引数:
#   current_ver: 現在インストール済みのパッケージバージョン（未導入時は空文字）
# 戻り値: 0=成功, 1=API 取得または JSON 解析失敗
function show_release_status --argument-names current_ver
    set -l API_URL "https://api.github.com/repos/$REPO/releases?per_page=10"
    echo "==> GitHub API からリリース状況を取得中..."
    log_debug "GET $API_URL"

    set -l API_TMP (mktemp /tmp/meltype-status-XXXXXX.json)
    set -l HTTP_CODE (curl -sS -L -o "$API_TMP" -w "%{http_code}" "$API_URL")
    set -l CURL_STATUS $status
    log_debug "HTTP_CODE=$HTTP_CODE CURL_STATUS=$CURL_STATUS"

    if test $CURL_STATUS -ne 0 -o "$HTTP_CODE" != "200"
        echo "エラー: リリース情報の取得に失敗しました。" >&2
        echo "  API URL: $API_URL" >&2
        echo "  HTTP ステータス: $HTTP_CODE (curl 終了コード: $CURL_STATUS)" >&2
        if test "$VERBOSE" = true -a -s "$API_TMP"
            echo "  レスポンス先頭:" >&2
            head -n 20 "$API_TMP" >&2
        end
        rm -f "$API_TMP"
        return 1
    end

    python3 "$PY_DIR/parse_release.py" status "$API_TMP" "$current_ver" "$REPO" "$VERBOSE"
    set -l PY_STATUS $status
    rm -f "$API_TMP"
    return $PY_STATUS
end

# GitHub Releases API から最新正式リリースのバージョン（先頭の 'v' なし）を取得する
# 出力: 取得したバージョン文字列（標準出力）
# 戻り値: 0=成功, 1=取得失敗
function fetch_latest_version
    set -l API_URL "https://api.github.com/repos/$REPO/releases/latest"
    echo "==> GitHub API から Meltype の最新リリースを確認中..." >&2
    log_debug "GET $API_URL"

    set -l API_TMP (mktemp /tmp/meltype-api-XXXXXX.json)
    set -l HTTP_CODE (curl -sS -L -o "$API_TMP" -w "%{http_code}" "$API_URL")
    set -l CURL_STATUS $status
    log_debug "HTTP_CODE=$HTTP_CODE CURL_STATUS=$CURL_STATUS"

    set -l LATEST_TAG ""
    if test $CURL_STATUS -eq 0 -a "$HTTP_CODE" = "200"
        set LATEST_TAG (python3 "$PY_DIR/parse_release.py" latest "$API_TMP" 2>/dev/null)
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
        return 1
    end

    rm -f "$API_TMP"
    echo "$LATEST_TAG"
    return 0
end

# タグ未発見時のエラー診断用に、GitHub の最近のリリース タグ一覧（プレリリース含む）を標準エラー出力へ表示する
function show_recent_release_tags
    set -l LIST_API_URL "https://api.github.com/repos/$REPO/releases?per_page=10"
    set -l LIST_JSON "$WORK_DIR/releases-list.json"
    log_debug "GET $LIST_API_URL"
    set -l LIST_HTTP (curl -sS -L -o "$LIST_JSON" -w "%{http_code}" "$LIST_API_URL")
    if test "$LIST_HTTP" = "200"
        set -l TAGS (python3 "$PY_DIR/parse_release.py" tags "$LIST_JSON" 2>/dev/null)
        if test (count $TAGS) -gt 0
            echo "  -> 最近のリリース タグ一覧 (プレリリース含む):" >&2
            for t in $TAGS
                echo "     - $t" >&2
            end
        end
    end
end

# 指定バージョンの GitHub リリースから amd64 向け .deb のダウンロード URL を解決する
# タグ名は 'v<target_ver>' -> '<target_ver>' の順で照会し、アセットは meltype*amd64.deb を優先する
# 引数:
#   target_ver: 対象バージョン文字列（先頭の 'v' を除いたもの）
# 出力: 見つかった .deb のダウンロード URL（標準出力）
# 戻り値: 0=解決成功, 1=API 一時エラー（候補ファイル名フォールバック可）, 2=タグまたは .deb 不在（致命的エラー）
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
        set -l ASSETS (python3 "$PY_DIR/parse_release.py" assets "$TAG_JSON" 2>/dev/null)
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
