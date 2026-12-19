#!/usr/bin/env python3
"""
-d / --doctor 診断レポート用の環境チェック・ファイル設置確認・設定値ダンプを行うヘルパー。

サブコマンド:
  wayland <sys_root> <config_base> <home_dir> <session_type> <gtk_im>
      KDE 仮想キーボード設定・Wayland + GTK_IM_MODULE=fcitx 競合警告・IM 定義元ファイルを出力する。
  files <sys_root> <config_base> <data_base> <verbose:true|false> <app_filter_csv>
      主要ファイルの設置状況・旧残骸チェック・Fcitx5/Meltype 設定ファイル（AppRules 抽出含む）を出力する。
"""

import glob
import json
import os
import re
import stat
import sys
from pathlib import Path


def join_root(sys_root: str, rel_abs: str) -> Path:
    """テスト用の仮想ルート (MELTYPE_SYS_ROOT) が指定されていれば先頭に結合する。"""
    if not sys_root:
        return Path(rel_abs)
    return Path(sys_root) / rel_abs.lstrip("/")


def cmd_wayland(
    sys_root: str,
    config_base: str,
    home_dir: str,
    session_type: str,
    gtk_im: str,
) -> None:
    """Wayland / IM 環境変数の整合性と定義元ファイルを診断する。"""
    # KDE Plasma の仮想キーボード設定 (kwinrc [Wayland] InputMethod)
    kwinrc = Path(config_base) / "kwinrc"
    if kwinrc.is_file():
        try:
            in_wayland = False
            im_val = None
            for line in kwinrc.read_text(encoding="utf-8", errors="replace").splitlines():
                s = line.strip()
                if s.startswith("[") and s.endswith("]"):
                    in_wayland = s == "[Wayland]"
                elif in_wayland and s.startswith("InputMethod"):
                    im_val = s
                    break
            if im_val:
                print(f"  KDE VirtualKeyboard : {im_val}")
        except OSError:
            pass

    # Wayland セッションで GTK_IM_MODULE=fcitx が残っている場合の警告
    if session_type.lower() == "wayland" and gtk_im.lower() in ("fcitx", "fcitx5"):
        print(f"  [警告] Wayland セッションで GTK_IM_MODULE={gtk_im} が設定されています。")
        print("         KDE 仮想キーボードで Fcitx 5 Wayland を選んでいても、GTK4 アプリ (Ghostty 等) は")
        print("         Wayland ネイティブ (waylandim) ではなく fcitx5-gtk 経由になります (fcitx/fcitx5-gtk#50)。")
        print("         確認/回避: GTK_IM_MODULE=wayland ghostty で起動するか、下の定義元から GTK_IM_MODULE を削除してください。")

    # GTK_IM_MODULE / QT_IM_MODULE の定義元ファイルを探索
    candidate_globs = [
        str(join_root(sys_root, "/etc/environment")),
        str(join_root(sys_root, "/etc/environment.d/*.conf")),
        str(join_root(sys_root, "/etc/profile")),
        str(join_root(sys_root, "/etc/profile.d/*.sh")),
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
                        display = str(p)[len(sys_root):] if (sys_root and str(p).startswith(sys_root)) else str(p)
                        hits.append(f"{display}:{lineno}: {stripped}")
            except OSError:
                pass

    if hits:
        print("  IM 環境変数の定義元候補:")
        for h in hits:
            print(f"    - {h}")


def is_linux_app_rule(key, val) -> bool:
    """AppRules の 1 エントリが Linux 向けかどうかを判定する（Windows/macOS 固有を除外）。"""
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
        texts.extend(v for v in val.values() if isinstance(v, str))
    elif isinstance(val, str):
        texts.append(val)

    for t in texts:
        lt = t.strip().lower()
        if lt.endswith(".exe") or lt.endswith(".app") or lt.startswith("com.apple."):
            return False
    return True


def matches_app_filter(key, val, filters: list[str]) -> bool:
    """AppRules の 1 エントリが -a / --app の指定キーワードに一致するか判定する。"""
    haystack = (f"{key} " if key is not None else "") + json.dumps(val, ensure_ascii=False)
    lh = haystack.lower()
    return any(f in lh for f in filters)


def dump_text_file(label: str, path: Path, max_lines: int = 120) -> None:
    """テキスト設定ファイルの内容を行数上限付きで出力する。"""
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


def dump_meltype_config_json(path: Path, app_filters: list[str], verbose: bool) -> None:
    """Meltype の config.json を基本設定と AppRules に分けて見やすく出力する。"""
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
    for line in json.dumps(base_data, ensure_ascii=False, indent=2).splitlines():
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
        mode_label = f"指定アプリ絞込: {', '.join(app_filters)}"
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
        print(
            f"      ... (他 {total - len(filtered)} 件の非 Linux 向けルールを省略。"
            "全件表示は -d -v、特定アプリは -d -a <名前>)"
        )


def cmd_files(
    sys_root: str,
    config_base: str,
    data_base: str,
    verbose_str: str,
    app_filter_csv: str,
) -> None:
    """主要ファイルの設置状況・旧残骸チェック・設定ファイル内容を出力する。"""
    verbose = verbose_str == "true"
    app_filters = [s.strip().lower() for s in app_filter_csv.split(",") if s.strip()]

    key_files = [
        "/usr/lib/fcitx5/meltype.so",
        "/usr/share/fcitx5/addon/meltype.conf",
        "/usr/share/fcitx5/inputmethod/meltype.conf",
        "/usr/bin/meltype-settings",
        "/opt/meltype/meltype-settings",
        "/opt/meltype/libMeltypeNative.so",
        "/opt/meltype/zenzai/llama-server",
    ]

    print("  主要ファイル:")
    for rel in key_files:
        p = join_root(sys_root, rel)
        if p.is_symlink():
            target = os.readlink(p)
            status = "[OK]  " if p.exists() else "[壊れ]"
            print(f"    {status} {rel} -> {target}")
        elif p.is_file():
            size = p.stat().st_size
            mode = oct(stat.S_IMODE(p.stat().st_mode))
            print(f"    [OK]   {rel} ({size} bytes, mode={mode})")
        else:
            print(f"    [欠損] {rel}")

    # Mozc ヘルパー（v1.9+ は mozc_server、v1.8 以前は meltype_mozc_helper）
    mozc_candidates = [
        "/opt/meltype/mozc/mozc_server",
        "/opt/meltype/mozc/meltype_mozc_helper",
    ]
    mozc_found = False
    for rel in mozc_candidates:
        p = join_root(sys_root, rel)
        if p.is_file():
            size = p.stat().st_size
            mode = oct(stat.S_IMODE(p.stat().st_mode))
            print(f"    [OK]   {rel} ({size} bytes, mode={mode})")
            mozc_found = True
            break
    if not mozc_found:
        print("    [欠損] /opt/meltype/mozc/mozc_server (または meltype_mozc_helper)")

    # Zenzai モデルファイル (*.gguf)
    zenzai_dir = join_root(sys_root, "/opt/meltype/zenzai")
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
        for matched in sorted(glob.glob(str(join_root(sys_root, pat)))):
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

    # システム側 Fcitx5 定義ファイル
    dump_text_file("/usr/share/fcitx5/addon/meltype.conf", join_root(sys_root, "/usr/share/fcitx5/addon/meltype.conf"))
    dump_text_file(
        "/usr/share/fcitx5/inputmethod/meltype.conf",
        join_root(sys_root, "/usr/share/fcitx5/inputmethod/meltype.conf"),
    )

    # ユーザー側 Fcitx5 設定
    cfg_dir = Path(config_base)
    dump_text_file(f"{cfg_dir}/fcitx5/profile", cfg_dir / "fcitx5" / "profile")
    dump_text_file(f"{cfg_dir}/fcitx5/conf/meltype.conf", cfg_dir / "fcitx5" / "conf" / "meltype.conf")
    if verbose:
        dump_text_file(f"{cfg_dir}/fcitx5/config", cfg_dir / "fcitx5" / "config")

    # ユーザー側 Meltype 設定ディレクトリ (meltype / Meltype の両方を確認)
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
                        dump_meltype_config_json(p, app_filters, verbose)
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
            dump_meltype_config_json(meltype_data_dir / "config.json", app_filters, verbose)
        entries = sorted(p for p in meltype_data_dir.rglob("*") if p.is_file())
        print(f"  - {meltype_data_dir}: ({len(entries)} ファイル)")
        for p in entries[:30]:
            print(f"      {p.relative_to(meltype_data_dir)} ({p.stat().st_size} bytes)")
        if len(entries) > 30:
            print(f"      ... (他 {len(entries) - 30} ファイル)")
    else:
        print(f"  - {meltype_data_dir}: (存在しません)")


def main() -> int:
    if len(sys.argv) < 2:
        print("usage: doctor_check.py <wayland|files> <args...>", file=sys.stderr)
        return 1

    subcmd = sys.argv[1]
    if subcmd == "wayland":
        cmd_wayland(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6])
    elif subcmd == "files":
        cmd_files(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6])
    else:
        print(f"unknown subcommand: {subcmd}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
