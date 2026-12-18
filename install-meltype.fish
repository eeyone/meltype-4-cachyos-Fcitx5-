#!/usr/bin/env fish

set -l FORCE false
set -l SHOW_STATUS false
set -l SHOW_DOCTOR false
set -g MASK_SENSITIVE true
set -g DOCTOR_DELAY 0
set -g APP_FILTERS
set -g VERBOSE false
set -l TARGET_VER ""
set -l SCRIPT_DIR (pwd)
set -g REPO "yksr-melt/Meltype"
set -g FAILED false

# -v / --verbose が有効な場合のみ、デバッグメッセージを標準エラー出力へ表示する
function log_debug
    if test "$VERBOSE" = true
        echo "[DEBUG] $argv" >&2
    end
end

# コマンドの使い方と利用可能なオプション一覧を表示する
function show_usage
    echo "使い方: "(status filename)" [オプション] [バージョン]"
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

# 標準入力に含まれる機密・個人情報（ホームディレクトリ・シークレット系設定値・URL 認証情報・
# プロセス引数の機密フラグ・プライベート IP）をマスクして出力する
# GitHub Issue 等への投稿時に安全に共有するためのフィルタとして使用する
function redact_report_stream
    python3 -c '
import re, sys

home = sys.argv[1].rstrip("/")
data = sys.stdin.read()

# 1. ホームディレクトリパスを ~ に置換
if home:
    data = data.replace(home, "~")

# 2. JSON 形式のシークレット系キー値をマスク
secret_keys = r"(?:api[_-]?key|token|secret|password|passwd|credential|authorization|access[_-]?key|private[_-]?key)"
data = re.sub(
    rf"(\"[A-Za-z0-9_.-]*{secret_keys}[A-Za-z0-9_.-]*\"\s*:\s*)\"[^\"]*\"",
    lambda m: m.group(1) + "\"<REDACTED>\"",
    data,
    flags=re.IGNORECASE,
)

# 3. INI / conf 形式 (Key=Value) のシークレット系キー値をマスク
data = re.sub(
    rf"^(\s*[A-Za-z0-9_.-]*{secret_keys}[A-Za-z0-9_.-]*\s*=\s*).+$",
    r"\1<REDACTED>",
    data,
    flags=re.IGNORECASE | re.MULTILINE,
)

# 4. URL 内の認証情報 (scheme://user:pass@host) をマスク
data = re.sub(
    r"([a-zA-Z][a-zA-Z0-9+.-]*://)([^/\s:@\"\x27]+:[^/\s@\"\x27]+)@",
    r"\1<REDACTED>@",
    data,
)

# 5. URL クエリパラメータ内の認証トークン (?api_key=... 等) をマスク
data = re.sub(
    r"([?&](?:api[_-]?key|token|access_token|secret|password|key)=)([^&\s\"\x27]+)",
    r"\1<REDACTED>",
    data,
    flags=re.IGNORECASE,
)

# 6. プロセス引数 (pgrep -a) に含まれる機密フラグ (--api-key xxx 等) をマスク
data = re.sub(
    r"(--?(?:api[_-]?key|token|secret|password|passwd|auth)(?:=|\s+))([^\s\"\x27)]+)",
    r"\1<REDACTED>",
    data,
    flags=re.IGNORECASE,
)

# 7. プライベート IP アドレスをマスク (127.0.0.1 は除外)
data = re.sub(
    r"\b(?:10(?:\.\d{1,3}){3}|192\.168(?:\.\d{1,3}){2}|172\.(?:1[6-9]|2\d|3[01])(?:\.\d{1,3}){2})\b",
    "<PRIVATE_IP>",
    data,
)

sys.stdout.write(data)
' "$HOME"
end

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

    python3 -c '
import json, re, sys

json_path, current_ver, repo, verbose = sys.argv[1:5]
verbose = (verbose == "true")

with open(json_path, "r", encoding="utf-8") as f:
    releases = json.load(f)

releases = [r for r in releases if not r.get("draft")]

def to_pkgver(tag):
    v = re.sub(r"^v", "", tag or "")
    v = re.sub(r"-(alpha|beta|rc|pre)", r"\1", v, flags=re.IGNORECASE)
    v = re.sub(r"[:/\-\s]", ".", v)
    return v

def find_deb(assets):
    for a in assets:
        name = a.get("name", "")
        if re.match(r"^meltype.*amd64\.deb$", name, re.IGNORECASE):
            return name
    for a in assets:
        name = a.get("name", "")
        if re.search(r"amd64\.deb$", name, re.IGNORECASE):
            return name
    return None

latest_stable = next((r for r in releases if not r.get("prerelease")), None)
latest_pre = next((r for r in releases if r.get("prerelease")), None)

print("")
print(f"==> リリース状況 (https://github.com/{repo}/releases)")
installed_str = ("v" + current_ver) if current_ver else "未インストール"
print(f"  インストール済み : {installed_str}")
if latest_stable:
    dt = (latest_stable.get("published_at") or "")[:10]
    tag = latest_stable.get("tag_name")
    print(f"  最新正式版       : {tag} ({dt})")
else:
    print("  最新正式版       : なし")
if latest_pre:
    dt = (latest_pre.get("published_at") or "")[:10]
    tag = latest_pre.get("tag_name")
    print(f"  最新プレリリース : {tag} ({dt})")

print("")
print(f"==> 最近のリリース一覧 (最新 {len(releases)} 件):")
for r in releases:
    tag = r.get("tag_name", "")
    dt = (r.get("published_at") or "")[:10]
    is_pre = r.get("prerelease", False)
    kind = "[プレリリース]" if is_pre else "[正式版]      "
    badges = []
    if latest_stable and r is latest_stable:
        badges.append("[最新]")
    if current_ver and to_pkgver(tag) == current_ver:
        badges.append("[導入済]")
    badge_str = " ".join(badges)
    deb_name = find_deb(r.get("assets", []))
    deb_status = "amd64.deb あり" if deb_name else "amd64.deb なし"
    line = f"  {tag:<16} {dt}  {kind}  ({deb_status})"
    if badge_str:
        line += f"  {badge_str}"
    print(line)
    if verbose:
        if deb_name:
            print(f"      asset: {deb_name}")
        if r.get("html_url"):
            url = r.get("html_url")
            print(f"      url  : {url}")
' "$API_TMP" "$current_ver" "$REPO" "$VERBOSE"
    set -l PY_STATUS $status
    rm -f "$API_TMP"
    return $PY_STATUS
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
    python3 -c '
import glob, os, re, sys
from pathlib import Path

sys_root, config_base, home_dir, session_type, gtk_im = sys.argv[1:6]

def join_root(rel_abs):
    if not sys_root:
        return Path(rel_abs)
    return Path(sys_root) / rel_abs.lstrip("/")

# KDE Plasma の仮想キーボード設定 (kwinrc [Wayland] InputMethod) を確認
kwinrc = Path(config_base) / "kwinrc"
if kwinrc.is_file():
    try:
        in_wayland = False
        im_val = None
        for line in kwinrc.read_text(encoding="utf-8", errors="replace").splitlines():
            s = line.strip()
            if s.startswith("[") and s.endswith("]"):
                in_wayland = (s == "[Wayland]")
            elif in_wayland and s.startswith("InputMethod"):
                im_val = s
                break
        if im_val:
            print(f"  KDE VirtualKeyboard : {im_val}")
    except OSError:
        pass

# Wayland セッションで GTK_IM_MODULE=fcitx が残っている場合の警告
if session_type.lower() == "wayland" and gtk_im.lower() in ("fcitx", "fcitx5"):
    print("  [警告] Wayland セッションで GTK_IM_MODULE=" + gtk_im + " が設定されています。")
    print("         KDE 仮想キーボードで Fcitx 5 Wayland を選んでいても、GTK4 アプリ (Ghostty 等) は")
    print("         Wayland ネイティブ (waylandim) ではなく fcitx5-gtk 経由になります (fcitx/fcitx5-gtk#50)。")
    print("         確認/回避: GTK_IM_MODULE=wayland ghostty で起動するか、下の定義元から GTK_IM_MODULE を削除してください。")

# GTK_IM_MODULE / QT_IM_MODULE の定義元ファイルを探索
candidate_globs = [
    str(join_root("/etc/environment")),
    str(join_root("/etc/environment.d/*.conf")),
    str(join_root("/etc/profile")),
    str(join_root("/etc/profile.d/*.sh")),
    str(Path(config_base) / "environment.d" / "*.conf"),
    str(Path(config_base) / "fish" / "config.fish"),
    str(Path(config_base) / "fish" / "conf.d" / "*.fish"),
]
if home_dir:
    for rc in (".profile", ".bash_profile", ".bashrc", ".zprofile", ".zshrc", ".pam_environment"):
        candidate_globs.append(str(Path(home_dir) / rc))

im_pattern = re.compile(r"^\s*(?:export\s+|set\s+(?:-[a-zA-Z]+\s+)*)?(GTK_IM_MODULE|QT_IM_MODULE)\b")
hits = []
seen = set()
for g in candidate_globs:
    for fpath in sorted(glob.glob(g)):
        p = Path(fpath)
        if not p.is_file() or str(p) in seen:
            continue
        seen.add(str(p))
        try:
            for lineno, line in enumerate(p.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
                stripped = line.strip()
                if not stripped or stripped.startswith("#"):
                    continue
                if im_pattern.search(stripped):
                    display_path = str(p)[len(sys_root):] if (sys_root and str(p).startswith(sys_root)) else str(p)
                    hits.append(f"{display_path}:{lineno}: {stripped}")
        except OSError:
            pass

if hits:
    print("  IM 環境変数の定義元候補:")
    for h in hits:
        print(f"    - {h}")
' "$SYS_ROOT" "$CONFIG_BASE" "$HOME" "$XDG_SESSION_TYPE" "$GTK_IM_MODULE"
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

    set -l MOZC_PROC (pgrep -a -f meltype_mozc_helper 2>/dev/null)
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
    python3 -c '
import glob, json, os, stat, sys
from pathlib import Path

sys_root, config_base, data_base, verbose, app_filter_csv = sys.argv[1:6]
verbose = (verbose == "true")
app_filters = [s.strip().lower() for s in app_filter_csv.split(",") if s.strip()]

def join_root(rel_abs_path):
    if not sys_root:
        return Path(rel_abs_path)
    return Path(sys_root) / rel_abs_path.lstrip("/")

key_files = [
    "/usr/lib/fcitx5/meltype.so",
    "/usr/share/fcitx5/addon/meltype.conf",
    "/usr/share/fcitx5/inputmethod/meltype.conf",
    "/usr/bin/meltype-settings",
    "/opt/meltype/meltype-settings",
    "/opt/meltype/libMeltypeNative.so",
    "/opt/meltype/mozc/meltype_mozc_helper",
    "/opt/meltype/zenzai/llama-server",
]

print("  主要ファイル:")
for rel in key_files:
    p = join_root(rel)
    if p.is_symlink():
        target = os.readlink(p)
        exists = p.exists()
        status = "[OK]  " if exists else "[壊れ]"
        print(f"    {status} {rel} -> {target}")
    elif p.is_file():
        size = p.stat().st_size
        mode = oct(stat.S_IMODE(p.stat().st_mode))
        print(f"    [OK]   {rel} ({size} bytes, mode={mode})")
    else:
        print(f"    [欠損] {rel}")

# Zenzai モデルファイル (*.gguf) の設置状況
zenzai_dir = join_root("/opt/meltype/zenzai")
gguf_files = sorted(zenzai_dir.glob("*.gguf")) if zenzai_dir.is_dir() else []
if gguf_files:
    for g in gguf_files:
        mb = g.stat().st_size / (1024 * 1024)
        print(f"    [OK]   /opt/meltype/zenzai/{g.name} ({mb:.1f} MiB)")
else:
    print("    [欠損] /opt/meltype/zenzai/*.gguf")

# 旧手動インストールの残骸チェック
remnant_patterns = [
    "/usr/local/bin/meltype*",
    "/usr/local/lib/*meltype*",
    "/usr/local/share/fcitx5/addon/*meltype*",
    "/usr/local/share/fcitx5/inputmethod/*meltype*",
    "/usr/local/share/meltype",
    "/usr/lib/x86_64-linux-gnu/fcitx5/meltype.so",
]
remnants = []
for pat in remnant_patterns:
    full_pat = str(join_root(pat))
    for matched in sorted(glob.glob(full_pat)):
        display = matched[len(sys_root):] if (sys_root and matched.startswith(sys_root)) else matched
        remnants.append(display)

if remnants:
    print("  旧バージョンの残骸ファイル: [警告] 以下が残存しています")
    for r in remnants:
        print(f"    - {r}")
else:
    print("  旧バージョンの残骸ファイル: なし")

print("")
print("### 5. 設定ファイルと設定値")

def dump_text_file(label, path, max_lines=120):
    if not path.is_file():
        print(f"  - {label}: (存在しません)")
        return
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError as e:
        print(f"  - {label}: (読み取り不可: {e})")
        return
    lines = text.splitlines()
    print(f"  - {label} ({len(lines)} 行):")
    for line in lines[:max_lines]:
        print(f"      {line}")
    if len(lines) > max_lines:
        print(f"      ... (以下 {len(lines) - max_lines} 行省略)")

# システム側 Fcitx5 定義ファイル
dump_text_file("/usr/share/fcitx5/addon/meltype.conf", join_root("/usr/share/fcitx5/addon/meltype.conf"))
dump_text_file("/usr/share/fcitx5/inputmethod/meltype.conf", join_root("/usr/share/fcitx5/inputmethod/meltype.conf"))

# ユーザー側 Fcitx5 設定
cfg_dir = Path(config_base)
dump_text_file(f"{cfg_dir}/fcitx5/profile", cfg_dir / "fcitx5" / "profile")
dump_text_file(f"{cfg_dir}/fcitx5/conf/meltype.conf", cfg_dir / "fcitx5" / "conf" / "meltype.conf")
if verbose:
    dump_text_file(f"{cfg_dir}/fcitx5/config", cfg_dir / "fcitx5" / "config")

# ユーザー側 Meltype 設定ディレクトリ (meltype / Meltype の両方を確認)
def is_linux_app_rule(key, val):
    if isinstance(val, dict):
        for k, v in val.items():
            if k.lower() in ("platform", "os") and isinstance(v, str):
                lv = v.strip().lower()
                if lv in ("windows", "win", "win32", "macos", "mac", "darwin", "osx"):
                    return False
                if lv in ("linux", "all", ""):
                    return True
    texts = []
    if key is not None:
        texts.append(str(key))
    if isinstance(val, dict):
        for k, v in val.items():
            if isinstance(v, str):
                texts.append(v)
    elif isinstance(val, str):
        texts.append(val)
    for t in texts:
        lt = t.strip().lower()
        if lt.endswith(".exe") or lt.endswith(".app") or lt.startswith("com.apple."):
            return False
    return True

def matches_app_filter(key, val, filters):
    haystack = (str(key) + " " if key is not None else "") + json.dumps(val, ensure_ascii=False)
    lh = haystack.lower()
    return any(f in lh for f in filters)

def dump_meltype_config_json(path):
    try:
        data = json.loads(path.read_text(encoding="utf-8", errors="replace"))
    except Exception:
        dump_text_file(str(path), path)
        return
    if not isinstance(data, dict):
        dump_text_file(str(path), path)
        return

    app_rules_key = next((k for k in data.keys() if k.lower() in ("apprules", "app_rules")), None)
    base_data = {k: v for k, v in data.items() if k != app_rules_key}
    print(f"  - {path} (基本設定):")
    formatted = json.dumps(base_data, ensure_ascii=False, indent=2)
    for line in formatted.splitlines():
        print(f"      {line}")

    if app_rules_key is None:
        print(f"  - {path} (AppRules): (未設定)")
        return

    raw_rules = data[app_rules_key]
    if isinstance(raw_rules, list):
        items = [(None, item) for item in raw_rules]
    elif isinstance(raw_rules, dict):
        items = list(raw_rules.items())
    else:
        print(f"  - {path} ({app_rules_key}): {json.dumps(raw_rules, ensure_ascii=False)}")
        return

    total = len(items)
    if app_filters:
        filtered = [(k, v) for (k, v) in items if matches_app_filter(k, v, app_filters)]
        joined = ", ".join(app_filters)
        mode_label = f"指定アプリ絞込: {joined}"
    elif verbose:
        filtered = items
        mode_label = "全件 (-v)"
    else:
        filtered = [(k, v) for (k, v) in items if is_linux_app_rule(k, v)]
        mode_label = "Linux 向けのみ抽出"

    print(f"  - {path} ({app_rules_key}: {len(filtered)}/{total} 件表示, {mode_label}):")
    if not filtered:
        print("      (該当するアプリ別設定なし)")
    else:
        for k, v in filtered:
            val_str = json.dumps(v, ensure_ascii=False)
            if k is not None:
                print(f"      {k}: {val_str}")
            else:
                print(f"      - {val_str}")
    if not app_filters and not verbose and len(filtered) < total:
        print(f"      ... (他 {total - len(filtered)} 件の非 Linux 向けルールを省略。全件表示は -d -v、特定アプリは -d -a <名前>)")

meltype_cfg_dirs = []
for name in ("meltype", "Meltype"):
    d = cfg_dir / name
    if d.is_dir() and d.resolve() not in [x.resolve() for x in meltype_cfg_dirs]:
        meltype_cfg_dirs.append(d)

found_config_json = False
if meltype_cfg_dirs:
    text_exts = {".json", ".toml", ".conf", ".ini", ".yaml", ".yml", ".cfg", ".txt"}
    for meltype_cfg_dir in meltype_cfg_dirs:
        entries = sorted(p for p in meltype_cfg_dir.rglob("*") if p.is_file())
        if entries:
            for p in entries:
                if p.name.lower() == "config.json":
                    found_config_json = True
                    dump_meltype_config_json(p)
                elif p.suffix.lower() in text_exts and p.stat().st_size <= 65536:
                    dump_text_file(str(p), p)
                else:
                    print(f"  - {p}: ({p.stat().st_size} bytes, 内容表示対象外)")
        else:
            print(f"  - {meltype_cfg_dir}: (空のディレクトリ)")
else:
    print(f"  - {cfg_dir}/meltype: (存在しません)")

# ユーザーデータディレクトリ (辞書本体の中身は個人情報保護のため表示せずファイル一覧のみ)
meltype_data_dir = Path(data_base) / "meltype"
if meltype_data_dir.is_dir():
    if not found_config_json and (meltype_data_dir / "config.json").is_file():
        dump_meltype_config_json(meltype_data_dir / "config.json")
    entries = sorted(p for p in meltype_data_dir.rglob("*") if p.is_file())
    print(f"  - {meltype_data_dir}: ({len(entries)} ファイル)")
    for p in entries[:30]:
        print(f"      {p.relative_to(meltype_data_dir)} ({p.stat().st_size} bytes)")
    if len(entries) > 30:
        print(f"      ... (他 {len(entries) - 30} ファイル)")
else:
    print(f"  - {meltype_data_dir}: (存在しません)")
' "$SYS_ROOT" "$CONFIG_BASE" "$DATA_BASE" "$VERBOSE" "$APP_FILTER_CSV"

    if test "$VERBOSE" = true -a -n "$current_ver"
        echo ""
        echo "### 6. pacman 管理ファイル一覧 (-v)"
        pacman -Ql meltype-bin 2>/dev/null | sed 's/^/  /'
    end

    return 0
end

# 引数のパース（バージョン指定またはオプション）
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

# 1. 現在インストールされているバージョンを確認
set -l CURRENT_VER ""
if pacman -Q meltype-bin >/dev/null 2>&1
    set CURRENT_VER (pacman -Q meltype-bin | awk '{print $2}' | cut -d'-' -f1)
    echo "==> インストール済みバージョン: v$CURRENT_VER"
else
    echo "==> Meltype は現在システムにインストールされていません。"
end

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

if test "$SHOW_STATUS" = true
    show_release_status "$CURRENT_VER"
    exit $status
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
        set LATEST_TAG (python3 -c '
import json, re, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)
tag = data.get("tag_name", "") if isinstance(data, dict) else ""
print(re.sub(r"^v", "", tag))
' "$API_TMP" 2>/dev/null)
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

# スクリプト終了時に一時作業ディレクトリ ($WORK_DIR) を削除する
# ただしエラー発生時かつ -v / --verbose 指定時は原因調査のためディレクトリを保持する
function cleanup --on-event fish_exit
    if test "$FAILED" = true -a "$VERBOSE" = true
        echo "==> [DEBUG] エラー調査のため作業ディレクトリを保持しました: $WORK_DIR" >&2
    else
        rm -rf $WORK_DIR
    end
end

# タグ未発見時のエラー診断用に、GitHub の最近のリリース タグ一覧（プレリリース含む）を標準エラー出力へ表示する
function show_recent_release_tags
    set -l LIST_API_URL "https://api.github.com/repos/$REPO/releases?per_page=10"
    set -l LIST_JSON "$WORK_DIR/releases-list.json"
    log_debug "GET $LIST_API_URL"
    set -l LIST_HTTP (curl -sS -L -o "$LIST_JSON" -w "%{http_code}" "$LIST_API_URL")
    if test "$LIST_HTTP" = "200"
        set -l TAGS (python3 -c '
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)
if isinstance(data, list):
    for r in data:
        t = r.get("tag_name", "")
        if t:
            print(t)
' "$LIST_JSON" 2>/dev/null)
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
        set -l ASSETS (python3 -c '
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)
if isinstance(data, dict):
    for a in data.get("assets", []):
        u = a.get("browser_download_url", "")
        if u:
            print(u)
' "$TAG_JSON" 2>/dev/null)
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
