#!/usr/bin/env python3
"""
GitHub Releases API の JSON レスポンスを解析するヘルパースクリプト。

サブコマンド:
  latest <json_path>
      最新リリース JSON から先頭の 'v' を除いた tag_name を出力する。
  tags <json_path>
      リリース一覧 JSON から各リリースの tag_name を 1 行ずつ出力する。
  assets <json_path>
      単一リリース JSON から各アセットの browser_download_url を 1 行ずつ出力する。
  status <json_path> <current_ver> <repo> <verbose:true|false>
      -s / --status 用のリリース状況サマリーと一覧を整形出力する。
"""

import json
import re
import sys


def to_pkgver(tag: str) -> str:
    """GitHub タグ名を Arch PKGBUILD の pkgver 形式へ正規化する。"""
    v = re.sub(r"^v", "", tag or "")
    v = re.sub(r"-(alpha|beta|rc|pre)", r"\1", v, flags=re.IGNORECASE)
    v = re.sub(r"[:/\-\s]", ".", v)
    return v


def find_deb(assets: list) -> str | None:
    """リリースアセット一覧から amd64 向け .deb のファイル名を探す。"""
    for a in assets:
        name = a.get("name", "")
        if re.match(r"^meltype.*amd64\.deb$", name, re.IGNORECASE):
            return name
    for a in assets:
        name = a.get("name", "")
        if re.search(r"amd64\.deb$", name, re.IGNORECASE):
            return name
    return None


def cmd_latest(json_path: str) -> None:
    with open(json_path, "r", encoding="utf-8") as f:
        data = json.load(f)
    tag = data.get("tag_name", "") if isinstance(data, dict) else ""
    print(re.sub(r"^v", "", tag))


def cmd_tags(json_path: str) -> None:
    with open(json_path, "r", encoding="utf-8") as f:
        data = json.load(f)
    if isinstance(data, list):
        for r in data:
            t = r.get("tag_name", "")
            if t:
                print(t)


def cmd_assets(json_path: str) -> None:
    with open(json_path, "r", encoding="utf-8") as f:
        data = json.load(f)
    if isinstance(data, dict):
        for a in data.get("assets", []):
            u = a.get("browser_download_url", "")
            if u:
                print(u)


def cmd_status(json_path: str, current_ver: str, repo: str, verbose_str: str) -> None:
    verbose = verbose_str == "true"
    with open(json_path, "r", encoding="utf-8") as f:
        releases = json.load(f)

    releases = [r for r in releases if not r.get("draft")]
    latest_stable = next((r for r in releases if not r.get("prerelease")), None)
    latest_pre = next((r for r in releases if r.get("prerelease")), None)

    print("")
    print(f"==> リリース状況 (https://github.com/{repo}/releases)")
    installed_str = ("v" + current_ver) if current_ver else "未インストール"
    print(f"  インストール済み : {installed_str}")
    if latest_stable:
        dt = (latest_stable.get("published_at") or "")[:10]
        print(f"  最新正式版       : {latest_stable.get('tag_name')} ({dt})")
    else:
        print("  最新正式版       : なし")
    if latest_pre:
        dt = (latest_pre.get("published_at") or "")[:10]
        print(f"  最新プレリリース : {latest_pre.get('tag_name')} ({dt})")

    print("")
    print(f"==> 最近のリリース一覧 (最新 {len(releases)} 件):")
    for r in releases:
        tag = r.get("tag_name", "")
        dt = (r.get("published_at") or "")[:10]
        kind = "[プレリリース]" if r.get("prerelease", False) else "[正式版]      "
        badges = []
        if latest_stable and r is latest_stable:
            badges.append("[最新]")
        if current_ver and to_pkgver(tag) == current_ver:
            badges.append("[導入済]")
        deb_name = find_deb(r.get("assets", []))
        deb_status = "amd64.deb あり" if deb_name else "amd64.deb なし"

        line = f"  {tag:<16} {dt}  {kind}  ({deb_status})"
        if badges:
            line += "  " + " ".join(badges)
        print(line)

        if verbose:
            if deb_name:
                print(f"      asset: {deb_name}")
            if r.get("html_url"):
                print(f"      url  : {r.get('html_url')}")


def main() -> int:
    if len(sys.argv) < 3:
        print("usage: parse_release.py <latest|tags|assets|status> <args...>", file=sys.stderr)
        return 1

    subcmd = sys.argv[1]
    if subcmd == "latest":
        cmd_latest(sys.argv[2])
    elif subcmd == "tags":
        cmd_tags(sys.argv[2])
    elif subcmd == "assets":
        cmd_assets(sys.argv[2])
    elif subcmd == "status":
        cmd_status(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5])
    else:
        print(f"unknown subcommand: {subcmd}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
