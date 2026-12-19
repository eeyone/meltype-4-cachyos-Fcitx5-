#!/usr/bin/env python3
"""
install-meltype.fish の自動テストスイート。

外部コマンド (curl, pacman, sudo, makepkg, pgrep, fcitx5-remote) を一時ディレクトリ上の
モックに差し替えることで、ネットワーク接続・root 権限・システム変更なしで全フローを検証します。

実行方法:
    python3 -m unittest discover -s tests -v
"""

import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "install-meltype.fish"


# =============================================================================
# 外部コマンドのモックスクリプト定義
# =============================================================================

# sudo モック: 呼び出し履歴を記録し、root 権限なしでコマンドをそのまま実行する
# （/usr/local 削除コマンドだけは安全のため実行をスキップする）
MOCK_SUDO = """#!/usr/bin/env python3
import os, subprocess, sys

log_path = os.environ["MOCK_LOG"]
with open(log_path, "a", encoding="utf-8") as f:
    f.write("sudo " + " ".join(sys.argv[1:]) + "\\n")

args = sys.argv[1:]
if not args:
    sys.exit(0)

# /usr/local などのクリーンアップ用 sudo sh -c 'rm -rf ...' は実際には実行せず記録のみ行う
if args[0] == "sh" and len(args) >= 3 and args[1] == "-c" and "/usr/local/" in args[2]:
    sys.exit(0)

res = subprocess.run(args)
sys.exit(res.returncode)
"""

# pacman モック: -Q で仮想インストール済みバージョンを返し、-S / -U の成否を環境変数で制御する
MOCK_PACMAN = """#!/usr/bin/env python3
import os, sys

log_path = os.environ["MOCK_LOG"]
with open(log_path, "a", encoding="utf-8") as f:
    f.write("pacman " + " ".join(sys.argv[1:]) + "\\n")

args = sys.argv[1:]
if "-Ql" in args:
    installed = os.environ.get("MOCK_INSTALLED_VER", "")
    if installed:
        print("meltype-bin /usr/lib/fcitx5/meltype.so")
        print("meltype-bin /opt/meltype/meltype-settings")
        sys.exit(0)
    sys.exit(1)

if "-Qkk" in args:
    installed = os.environ.get("MOCK_INSTALLED_VER", "")
    if installed:
        print("meltype-bin: 2 total files, 0 altered files")
        sys.exit(0)
    sys.exit(1)

if "-Q" in args:
    installed = os.environ.get("MOCK_INSTALLED_VER", "")
    pkg = args[-1] if args else ""
    if pkg == "meltype-bin":
        if installed:
            print(f"meltype-bin {installed}-1")
            sys.exit(0)
        sys.exit(1)
    if pkg in ("fcitx5", "gtk4", "python-gobject", "curl"):
        print(f"{pkg} 1.0.0-1")
        sys.exit(0)
    sys.exit(1)

if "-S" in args:
    if os.environ.get("MOCK_PACMAN_S_FAIL") == "1":
        sys.exit(1)
    sys.exit(0)

if "-U" in args:
    if os.environ.get("MOCK_PACMAN_U_FAIL") == "1":
        sys.exit(1)
    sys.exit(0)

sys.exit(0)
"""

# makepkg モック: 生成された PKGBUILD の pkgver 禁止文字・source ファイル存在を検証し、ダミーパッケージを出力する
MOCK_MAKEPKG = """#!/usr/bin/env python3
import os, re, sys
from pathlib import Path

log_path = os.environ["MOCK_LOG"]
with open(log_path, "a", encoding="utf-8") as f:
    f.write("makepkg " + " ".join(sys.argv[1:]) + "\\n")

pkgbuild_path = Path("PKGBUILD")
if not pkgbuild_path.is_file():
    print("ERROR: PKGBUILD not found", file=sys.stderr)
    sys.exit(1)

content = pkgbuild_path.read_text(encoding="utf-8")
copy_path = os.environ.get("MOCK_PKGBUILD_COPY")
if copy_path:
    Path(copy_path).write_text(content, encoding="utf-8")

if os.environ.get("MOCK_MAKEPKG_FAIL") == "1":
    print("==> ERROR: mock makepkg failure", file=sys.stderr)
    sys.exit(1)

m_ver = re.search(r'^pkgver=(.+)$', content, re.MULTILINE)
m_src = re.search(r'^source=\\("([^"]+)"\\)$', content, re.MULTILINE)
if not m_ver:
    print("ERROR: pkgver missing", file=sys.stderr)
    sys.exit(1)

pkgver = m_ver.group(1).strip()
if re.search(r'[:/\\-\\s]', pkgver):
    print(f"==> ERROR: pkgver is not allowed to contain colons, forward slashes, hyphens or whitespace: {pkgver}", file=sys.stderr)
    sys.exit(1)

if m_src:
    deb_file = Path(m_src.group(1))
    if not deb_file.is_file():
        print(f"==> ERROR: source file not found: {deb_file}", file=sys.stderr)
        sys.exit(1)

pkg_out = Path(f"meltype-bin-{pkgver}-1-x86_64.pkg.tar.zst")
pkg_out.write_bytes(b"mock-pkg-data")
sys.exit(0)
"""

# curl モック: routes.json の定義に従って GitHub API レスポンスや .deb ダウンロードを擬似的に返す
MOCK_CURL = """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

log_path = os.environ["MOCK_LOG"]
with open(log_path, "a", encoding="utf-8") as f:
    f.write("curl " + " ".join(sys.argv[1:]) + "\\n")

args = sys.argv[1:]
out_file = None
write_out = None
remote_name = False
fail_on_error = False
url = None

i = 0
while i < len(args):
    a = args[i]
    if a == "-o" and i + 1 < len(args):
        out_file = args[i + 1]
        i += 2
        continue
    if a == "-w" and i + 1 < len(args):
        write_out = args[i + 1]
        i += 2
        continue
    if a.startswith("-") and not a.startswith("--"):
        if "O" in a:
            remote_name = True
        if "f" in a:
            fail_on_error = True
        i += 1
        continue
    if a.startswith("http://") or a.startswith("https://"):
        url = a
    i += 1

routes = json.loads(Path(os.environ["MOCK_CURL_ROUTES"]).read_text(encoding="utf-8"))
resp = routes.get(url)
if resp is None:
    status = 404
    body = "Not Found"
else:
    status = int(resp.get("status", 200))
    body = resp.get("body", "")
    if not isinstance(body, str):
        body = json.dumps(body)

if out_file:
    Path(out_file).write_text(body, encoding="utf-8")
elif remote_name and status == 200 and url:
    filename = url.rsplit("/", 1)[-1]
    Path(filename).write_text(body, encoding="utf-8")
elif not write_out:
    sys.stdout.write(body)

if write_out:
    sys.stdout.write(write_out.replace("%{http_code}", str(status)))

if fail_on_error and status >= 400:
    print(f"curl: (22) The requested URL returned error: {status}", file=sys.stderr)
    sys.exit(22)

sys.exit(0)
"""

# pgrep / fcitx5-remote / dbus-send モック: テスト環境で実 Fcitx5 プロセスへ影響させないためのダミー
MOCK_PGREP = """#!/usr/bin/env python3
import os, sys

args = " ".join(sys.argv[1:])
fcitx_out = os.environ.get("MOCK_PGREP_FCITX5", "")
if fcitx_out and "fcitx5" in args:
    print(fcitx_out)
    sys.exit(0)
zenzai_out = os.environ.get("MOCK_PGREP_ZENZAI", "")
if zenzai_out and "llama-server" in args:
    print(zenzai_out)
    sys.exit(0)
sys.exit(1)
"""

MOCK_DBUS_SEND = """#!/usr/bin/env python3
import os, sys

out = os.environ.get("MOCK_DBUS_DEBUGINFO", "")
if out:
    print(out)
    sys.exit(0)
sys.exit(1)
"""

MOCK_FCITX5_REMOTE = """#!/usr/bin/env python3
import sys
sys.exit(0)
"""


# テスト用の GitHub Releases API レスポンスサンプル
# - v1.8.0-pre.3: プレリリース（アセット名がハイフンではなくドット区切り meltype_1.8.0.pre.3_amd64.deb）
# - v1.7.1      : 最新正式版（標準的な meltype_1.7.1_amd64.deb）
# - v1.7.0      : アセットなし（amd64.deb なし表示の確認用）
SAMPLE_RELEASES = [
    {
        "tag_name": "v1.8.0-pre.3",
        "prerelease": True,
        "draft": False,
        "published_at": "2026-12-06T10:00:00Z",
        "html_url": "https://github.com/yksr-melt/Meltype/releases/tag/v1.8.0-pre.3",
        "assets": [
            {
                "name": "Meltype-1.8.0-pre.3-linux.zip",
                "browser_download_url": "https://github.com/yksr-melt/Meltype/releases/download/v1.8.0-pre.3/Meltype-1.8.0-pre.3-linux.zip",
            },
            {
                "name": "meltype_1.8.0.pre.3_amd64.deb",
                "browser_download_url": "https://github.com/yksr-melt/Meltype/releases/download/v1.8.0-pre.3/meltype_1.8.0.pre.3_amd64.deb",
            },
            {
                "name": "meltype_1.8.0.pre.3_arm64.deb",
                "browser_download_url": "https://github.com/yksr-melt/Meltype/releases/download/v1.8.0-pre.3/meltype_1.8.0.pre.3_arm64.deb",
            },
        ],
    },
    {
        "tag_name": "v1.7.1",
        "prerelease": False,
        "draft": False,
        "published_at": "2026-11-20T09:00:00Z",
        "html_url": "https://github.com/yksr-melt/Meltype/releases/tag/v1.7.1",
        "assets": [
            {
                "name": "meltype_1.7.1_amd64.deb",
                "browser_download_url": "https://github.com/yksr-melt/Meltype/releases/download/v1.7.1/meltype_1.7.1_amd64.deb",
            }
        ],
    },
    {
        "tag_name": "v1.7.0",
        "prerelease": False,
        "draft": False,
        "published_at": "2026-10-01T09:00:00Z",
        "html_url": "https://github.com/yksr-melt/Meltype/releases/tag/v1.7.0",
        "assets": [],
    },
]


class InstallMeltypeTest(unittest.TestCase):
    def setUp(self):
        self.tmp_dir = Path(tempfile.mkdtemp(prefix="meltype-test-"))
        self.mock_bin = self.tmp_dir / "mock_bin"
        self.mock_bin.mkdir()
        self.work_cwd = self.tmp_dir / "cwd"
        self.work_cwd.mkdir()
        self.xdg_dir = self.tmp_dir / "xdg"
        self.xdg_dir.mkdir()
        self.log_path = self.tmp_dir / "mock.log"
        self.routes_path = self.tmp_dir / "routes.json"
        self.pkgbuild_copy = self.tmp_dir / "captured_PKGBUILD"
        self.preserved_workdirs = []

        self._write_mock("sudo", MOCK_SUDO)
        self._write_mock("pacman", MOCK_PACMAN)
        self._write_mock("makepkg", MOCK_MAKEPKG)
        self._write_mock("curl", MOCK_CURL)
        self._write_mock("pgrep", MOCK_PGREP)
        self._write_mock("fcitx5-remote", MOCK_FCITX5_REMOTE)
        self._write_mock("dbus-send", MOCK_DBUS_SEND)

    def tearDown(self):
        for d in self.preserved_workdirs:
            shutil.rmtree(d, ignore_errors=True)
        shutil.rmtree(self.tmp_dir, ignore_errors=True)

    def _write_mock(self, name: str, content: str):
        p = self.mock_bin / name
        p.write_text(content, encoding="utf-8")
        p.chmod(p.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

    def _run_script(
        self,
        args,
        *,
        installed_ver="",
        routes=None,
        extra_env=None,
    ):
        self.routes_path.write_text(json.dumps(routes or {}), encoding="utf-8")
        if self.log_path.exists():
            self.log_path.unlink()
        if self.pkgbuild_copy.exists():
            self.pkgbuild_copy.unlink()

        env = os.environ.copy()
        env["PATH"] = f"{self.mock_bin}:{env.get('PATH', '')}"
        env["XDG_DATA_HOME"] = str(self.xdg_dir / "data")
        env["XDG_CONFIG_HOME"] = str(self.xdg_dir / "config")
        env["MOCK_LOG"] = str(self.log_path)
        env["MOCK_CURL_ROUTES"] = str(self.routes_path)
        env["MOCK_INSTALLED_VER"] = installed_ver
        env["MOCK_PKGBUILD_COPY"] = str(self.pkgbuild_copy)
        if extra_env:
            env.update(extra_env)

        proc = subprocess.run(
            ["fish", str(SCRIPT_PATH), *args],
            cwd=str(self.work_cwd),
            env=env,
            text=True,
            capture_output=True,
        )

        # -v エラー時に保持された /tmp/meltype-build-* を tearDown で回収
        for m in re.finditer(r"作業ディレクトリを保持しました:\s*(/tmp/meltype-build-\S+)", proc.stderr):
            self.preserved_workdirs.append(m.group(1))

        return proc

    def _read_log(self) -> str:
        if not self.log_path.exists():
            return ""
        return self.log_path.read_text(encoding="utf-8")

    # --- 1. 構文チェック・CLI オプション ---

    def test_fish_syntax_is_valid(self):
        """install-meltype.fish および lib/*.fish の構文エラー・lib/py/*.py のコンパイルエラーがないことを検証する"""
        fish_files = [SCRIPT_PATH, *sorted((REPO_ROOT / "lib").glob("*.fish"))]
        for f in fish_files:
            proc = subprocess.run(["fish", "-n", str(f)], text=True, capture_output=True)
            self.assertEqual(proc.returncode, 0, msg=f"{f}: {proc.stderr}")

        py_files = sorted((REPO_ROOT / "lib" / "py").glob("*.py"))
        self.assertGreater(len(py_files), 0)
        for f in py_files:
            proc = subprocess.run(["python3", "-m", "py_compile", str(f)], text=True, capture_output=True)
            self.assertEqual(proc.returncode, 0, msg=f"{f}: {proc.stderr}")

    def test_help_option(self):
        """--help 指定時に使い方と各オプションを表示し、外部コマンドを実行せず正常終了することを検証する"""
        proc = self._run_script(["--help"])
        self.assertEqual(proc.returncode, 0)
        self.assertIn("-s, --status", proc.stdout)
        self.assertIn("-d, --doctor", proc.stdout)
        self.assertIn("-f, --force", proc.stdout)
        self.assertIn("-v, --verbose", proc.stdout)
        self.assertEqual(self._read_log(), "")

    def test_unknown_option_fails(self):
        """未定義のオプションを指定した際にバージョン名と誤認せずエラー終了することを検証する"""
        proc = self._run_script(["--unknown-flag"])
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("不明なオプション", proc.stderr)

    # --- 2. リリース状況確認 (-s / --status) ---

    def test_status_option_shows_releases_and_badges(self):
        """-s 指定時に導入済み/最新正式版/最新プレリリース一覧と [最新]/[導入済] バッジ・deb有無を表示し、インストール処理を行わないことを検証する"""
        routes = {
            "https://api.github.com/repos/yksr-melt/Meltype/releases?per_page=10": {
                "status": 200,
                "body": SAMPLE_RELEASES,
            }
        }
        proc = self._run_script(["-s"], installed_ver="1.8.0pre.3", routes=routes)
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("インストール済み : v1.8.0pre.3", proc.stdout)
        self.assertIn("最新正式版       : v1.7.1 (2026-11-20)", proc.stdout)
        self.assertIn("最新プレリリース : v1.8.0-pre.3 (2026-12-06)", proc.stdout)
        self.assertIn("v1.8.0-pre.3", proc.stdout)
        self.assertIn("[導入済]", proc.stdout)
        self.assertIn("[最新]", proc.stdout)
        self.assertIn("amd64.deb あり", proc.stdout)
        self.assertIn("amd64.deb なし", proc.stdout)
        # 読み取り専用オプションのため、インストール系コマンドが呼ばれないことを確認
        log = self._read_log()
        self.assertNotIn("sudo", log)
        self.assertNotIn("makepkg", log)

    def test_status_verbose_includes_asset_and_url(self):
        """--status -v 指定時に各リリースの .deb アセット名とリリースページ URL も追加表示されることを検証する"""
        routes = {
            "https://api.github.com/repos/yksr-melt/Meltype/releases?per_page=10": {
                "status": 200,
                "body": SAMPLE_RELEASES,
            }
        }
        proc = self._run_script(["--status", "-v"], installed_ver="", routes=routes)
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("asset: meltype_1.8.0.pre.3_amd64.deb", proc.stdout)
        self.assertIn("url  : https://github.com/yksr-melt/Meltype/releases/tag/v1.8.0-pre.3", proc.stdout)

    def test_status_api_error(self):
        """-s 実行時に GitHub API がエラー (403) を返した場合、HTTP ステータスを出力して異常終了することを検証する"""
        routes = {
            "https://api.github.com/repos/yksr-melt/Meltype/releases?per_page=10": {
                "status": 403,
                "body": {"message": "API rate limit exceeded"},
            }
        }
        proc = self._run_script(["-s", "-v"], routes=routes)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("HTTP ステータス: 403", proc.stderr)

    # --- 3. バージョン比較 (vercmp) ---

    def test_skip_when_already_latest_without_force(self):
        """--force なしで導入済みと同じバージョンを指定した場合、ビルドせずスキップ終了することを検証する"""
        proc = self._run_script(["1.7.1"], installed_ver="1.7.1")
        self.assertEqual(proc.returncode, 0)
        self.assertIn("すでに最新バージョン", proc.stdout)
        self.assertNotIn("sudo", self._read_log())

    def test_skip_when_installed_is_newer_without_force(self):
        """--force なしで導入済みより古いバージョンを指定した場合、ダウングレードを抑止して終了することを検証する"""
        proc = self._run_script(["1.7.1"], installed_ver="1.8.0")
        self.assertEqual(proc.returncode, 0)
        self.assertIn("の方が新しいバージョン", proc.stdout)
        self.assertNotIn("sudo", self._read_log())

    def test_upgrade_from_prerelease_to_stable(self):
        """プレリリース版 (1.8.0pre.3) 導入済みの状態で正式版 (1.8.0) が公開されている場合、最新版へ自動アップグレードされることを検証する"""
        routes = {
            "https://api.github.com/repos/yksr-melt/Meltype/releases/latest": {
                "status": 200,
                "body": {"tag_name": "v1.8.0"},
            },
            "https://api.github.com/repos/yksr-melt/Meltype/releases/tags/v1.8.0": {
                "status": 200,
                "body": {
                    "tag_name": "v1.8.0",
                    "assets": [
                        {
                            "name": "meltype_1.8.0_amd64.deb",
                            "browser_download_url": "https://github.com/yksr-melt/Meltype/releases/download/v1.8.0/meltype_1.8.0_amd64.deb",
                        }
                    ],
                },
            },
            "https://github.com/yksr-melt/Meltype/releases/download/v1.8.0/meltype_1.8.0_amd64.deb": {
                "status": 200,
                "body": "mock-deb",
            },
        }
        proc = self._run_script([], installed_ver="1.8.0pre.3", routes=routes)
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("新しいバージョンが見つかりました", proc.stdout)
        self.assertIn("完了しました: Meltype v1.8.0", proc.stdout)

    # --- 4. インストール E2E (正式版・プレリリース・フォールバック) ---

    def test_prerelease_install_resolves_dot_deb_and_normalizes_pkgver(self):
        """プレリリース指定時にドット区切り .deb を自動解決し、pkgver のハイフン正規化・ビルド・インストール・旧ファイル掃除まで完走することを検証する"""
        # 実行ディレクトリに残っている旧 .deb ファイルが最後に削除されることも確認する
        old_deb = self.work_cwd / "meltype_1.7.1_amd64.deb"
        old_deb.write_text("old", encoding="utf-8")

        routes = {
            "https://api.github.com/repos/yksr-melt/Meltype/releases/tags/v1.8.0-pre.3": {
                "status": 200,
                "body": SAMPLE_RELEASES[0],
            },
            "https://github.com/yksr-melt/Meltype/releases/download/v1.8.0-pre.3/meltype_1.8.0.pre.3_amd64.deb": {
                "status": 200,
                "body": "mock-deb-binary",
            },
        }
        # 先頭に v が付いたバージョン指定 (v1.8.0-pre.3) でも vv にならず正しく処理されることも併せて確認
        proc = self._run_script(["-v", "--force", "v1.8.0-pre.3"], installed_ver="1.7.1", routes=routes)
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("完了しました: Meltype v1.8.0-pre.3", proc.stdout)

        pkgbuild = self.pkgbuild_copy.read_text(encoding="utf-8")
        self.assertIn("pkgver=1.8.0pre.3", pkgbuild)
        self.assertIn('source=("meltype_1.8.0.pre.3_amd64.deb")', pkgbuild)

        log = self._read_log()
        self.assertIn("makepkg -sf --noconfirm", log)
        self.assertIn("pacman -U --overwrite * --noconfirm meltype-bin-1.8.0pre.3-1-x86_64.pkg.tar.zst", log)
        self.assertFalse(old_deb.exists(), "旧 .deb ファイルがクリーンアップされていること")

    def test_fallback_candidates_when_github_api_rate_limited(self):
        """GitHub API が 403 (レート制限等) で失敗した場合、候補ファイル名 (ハイフン→ドット置換等) へフォールバックしてダウンロード成功することを検証する"""
        routes = {
            "https://api.github.com/repos/yksr-melt/Meltype/releases/tags/v1.8.0-pre.3": {
                "status": 403,
                "body": {"message": "rate limit"},
            },
            # 1つ目 (ハイフン) は 404、2つ目 (ドット) で 200
            "https://github.com/yksr-melt/Meltype/releases/download/v1.8.0-pre.3/meltype_1.8.0.pre.3_amd64.deb": {
                "status": 200,
                "body": "mock-deb-fallback",
            },
        }
        proc = self._run_script(["--force", "1.8.0-pre.3"], installed_ver="1.7.1", routes=routes)
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("候補ファイル名を順次試行", proc.stdout)
        self.assertIn("完了しました: Meltype v1.8.0-pre.3", proc.stdout)

    # --- 5. エラー診断・異常系 ---

    def test_missing_tag_shows_recent_tags_and_preserves_workdir_in_verbose(self):
        """存在しないタグを指定した際に最近のリリース一覧を表示し、-v 指定時は調査用に作業ディレクトリを保持することを検証する"""
        routes = {
            "https://api.github.com/repos/yksr-melt/Meltype/releases?per_page=10": {
                "status": 200,
                "body": SAMPLE_RELEASES,
            }
        }
        proc = self._run_script(["-v", "--force", "9.9.9"], installed_ver="1.7.1", routes=routes)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("見つかりませんでした (HTTP 404)", proc.stderr)
        self.assertIn("最近のリリース タグ一覧", proc.stderr)
        self.assertIn("v1.8.0-pre.3", proc.stderr)
        self.assertEqual(len(self.preserved_workdirs), 1)
        self.assertTrue(Path(self.preserved_workdirs[0]).is_dir())

    def test_missing_deb_asset_lists_available_assets(self):
        """リリース自体は存在するが amd64.deb が含まれない場合、存在するアセット一覧を表示して異常終了することを検証する"""
        routes = {
            "https://api.github.com/repos/yksr-melt/Meltype/releases/tags/v1.7.0": {
                "status": 200,
                "body": {
                    "tag_name": "v1.7.0",
                    "assets": [
                        {
                            "name": "Meltype-1.7.0-mac.dmg",
                            "browser_download_url": "https://github.com/yksr-melt/Meltype/releases/download/v1.7.0/Meltype-1.7.0-mac.dmg",
                        }
                    ],
                },
            }
        }
        proc = self._run_script(["--force", "1.7.0"], installed_ver="1.7.1", routes=routes)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("amd64 向け .deb アセットが見つかりませんでした", proc.stderr)
        self.assertIn("Meltype-1.7.0-mac.dmg", proc.stderr)

    def test_makepkg_failure_stops_before_pacman_install(self):
        """makepkg によるビルドが失敗した場合、エラー表示して停止し pacman -U を実行しないことを検証する"""
        routes = {
            "https://api.github.com/repos/yksr-melt/Meltype/releases/tags/v1.7.1": {
                "status": 200,
                "body": SAMPLE_RELEASES[1],
            },
            "https://github.com/yksr-melt/Meltype/releases/download/v1.7.1/meltype_1.7.1_amd64.deb": {
                "status": 200,
                "body": "mock-deb",
            },
        }
        proc = self._run_script(
            ["--force", "1.7.1"],
            installed_ver="1.7.1",
            routes=routes,
            extra_env={"MOCK_MAKEPKG_FAIL": "1"},
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("makepkg によるビルドに失敗しました", proc.stderr)
        self.assertNotIn("pacman -U", self._read_log())

    # --- 6. 環境・インストール診断レポート (-d / --doctor) ---

    def test_doctor_option_shows_environment_files_and_configs(self):
        """-d 指定時に環境情報・ファイル設置状況・残骸警告・設定ファイル内容を一括表示し、sudo/curl/makepkg を実行しないことを検証する"""
        sys_root = self.tmp_dir / "sysroot"
        (sys_root / "etc").mkdir(parents=True)
        (sys_root / "etc" / "os-release").write_text('PRETTY_NAME="Test Arch Linux"\n', encoding="utf-8")

        # 設置済み主要ファイルと設定ファイルを用意
        (sys_root / "usr" / "lib" / "fcitx5").mkdir(parents=True)
        (sys_root / "usr" / "lib" / "fcitx5" / "meltype.so").write_bytes(b"elf")
        (sys_root / "usr" / "share" / "fcitx5" / "addon").mkdir(parents=True)
        (sys_root / "usr" / "share" / "fcitx5" / "addon" / "meltype.conf").write_text("[Addon]\nName=Meltype\n", encoding="utf-8")
        (sys_root / "opt" / "meltype" / "zenzai").mkdir(parents=True)
        (sys_root / "opt" / "meltype" / "zenzai" / "zenz-test.gguf").write_bytes(b"0" * 1024)

        # 旧バージョンの残骸ファイルを配置
        (sys_root / "usr" / "local" / "bin").mkdir(parents=True)
        (sys_root / "usr" / "local" / "bin" / "meltype-old").write_text("old", encoding="utf-8")

        # ユーザー設定ファイルを用意
        cfg_root = self.xdg_dir / "config"
        (cfg_root / "fcitx5").mkdir(parents=True)
        (cfg_root / "fcitx5" / "profile").write_text("[Groups/0]\nName=Default\n", encoding="utf-8")
        (cfg_root / "meltype").mkdir(parents=True)
        (cfg_root / "meltype" / "settings.json").write_text('{"zenzai": true}\n', encoding="utf-8")

        proc = self._run_script(
            ["-d"],
            installed_ver="1.8.0pre.3",
            extra_env={
                "MELTYPE_SYS_ROOT": str(sys_root),
                "XDG_SESSION_TYPE": "wayland",
                "GTK_IM_MODULE": "fcitx",
            },
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("Test Arch Linux", proc.stdout)
        self.assertIn("wayland", proc.stdout)
        self.assertIn("meltype-bin 1.8.0pre.3-1", proc.stdout)
        self.assertIn("pacman -Qkk 整合性  : OK", proc.stdout)
        self.assertIn("[OK]   /usr/lib/fcitx5/meltype.so", proc.stdout)
        self.assertIn("[OK]   /opt/meltype/zenzai/zenz-test.gguf", proc.stdout)
        self.assertIn("[欠損] /opt/meltype/meltype-settings", proc.stdout)
        self.assertIn("[警告] 以下が残存しています", proc.stdout)
        self.assertIn("/usr/local/bin/meltype-old", proc.stdout)
        self.assertIn("Name=Meltype", proc.stdout)
        self.assertIn('{"zenzai": true}', proc.stdout)
        # 読み取り専用のため sudo / curl / makepkg は一切実行されないこと
        log_lines = self._read_log().splitlines()
        self.assertFalse(any(line.startswith("sudo ") for line in log_lines))
        self.assertFalse(any(line.startswith("curl ") for line in log_lines))
        self.assertFalse(any(line.startswith("makepkg ") for line in log_lines))

    def test_doctor_verbose_includes_fcitx5_config_and_package_file_list(self):
        """--report -v 指定時に fcitx5/config の内容と pacman 管理ファイル一覧も追加表示されることを検証する"""
        sys_root = self.tmp_dir / "sysroot_v"
        sys_root.mkdir()
        cfg_root = self.xdg_dir / "config"
        (cfg_root / "fcitx5").mkdir(parents=True)
        (cfg_root / "fcitx5" / "config").write_text("[Hotkey]\nTriggerKeys=Control+space\n", encoding="utf-8")

        proc = self._run_script(
            ["--report", "-v"],
            installed_ver="1.8.0pre.3",
            extra_env={"MELTYPE_SYS_ROOT": str(sys_root)},
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("TriggerKeys=Control+space", proc.stdout)
        self.assertIn("### 6. pacman 管理ファイル一覧 (-v)", proc.stdout)
        self.assertIn("meltype-bin /usr/lib/fcitx5/meltype.so", proc.stdout)

    def test_doctor_apprules_filters_linux_and_specific_apps(self):
        """-d で config.json の AppRules から Linux 向けアプリ (ghostty/alacritty) のみ抽出し、-a で特定アプリ絞込・-v で全件表示できることを検証する"""
        sys_root = self.tmp_dir / "sysroot_apprules"
        sys_root.mkdir()
        cfg_root = self.xdg_dir / "config"
        (cfg_root / "meltype").mkdir(parents=True)

        config_data = {
            "ZenzaiEnabled": True,
            "AppRules": [
                {"AppName": "powershell.exe", "Mode": "Direct"},
                {"AppName": "com.apple.Terminal", "Mode": "Direct"},
                {"AppName": "com.mitchellh.ghostty", "Mode": "Direct"},
                {"AppName": "Alacritty", "Mode": "Direct"},
            ],
        }
        (cfg_root / "meltype" / "config.json").write_text(
            json.dumps(config_data, indent=2),
            encoding="utf-8",
        )

        # 1) デフォルト (-d): Linux 向けのみ抽出し Windows (.exe) / macOS (com.apple.*) は除外されること
        proc_default = self._run_script(
            ["-d"],
            installed_ver="1.8.0pre.3",
            extra_env={"MELTYPE_SYS_ROOT": str(sys_root)},
        )
        self.assertEqual(proc_default.returncode, 0, msg=proc_default.stderr)
        self.assertIn("AppRules: 2/4 件表示, Linux 向けのみ抽出", proc_default.stdout)
        self.assertIn("com.mitchellh.ghostty", proc_default.stdout)
        self.assertIn("Alacritty", proc_default.stdout)
        self.assertNotIn("powershell.exe", proc_default.stdout)
        self.assertNotIn("com.apple.Terminal", proc_default.stdout)

        # 2) 特定アプリ指定 (-d -a ghostty): ghostty のみ表示されること
        proc_app = self._run_script(
            ["-d", "-a", "ghostty"],
            installed_ver="1.8.0pre.3",
            extra_env={"MELTYPE_SYS_ROOT": str(sys_root)},
        )
        self.assertEqual(proc_app.returncode, 0, msg=proc_app.stderr)
        self.assertIn("AppRules: 1/4 件表示, 指定アプリ絞込: ghostty", proc_app.stdout)
        self.assertIn("com.mitchellh.ghostty", proc_app.stdout)
        self.assertNotIn("Alacritty", proc_app.stdout)

        # 3) 詳細表示 (-d -v): 全 4 件が表示されること
        proc_verbose = self._run_script(
            ["-d", "-v"],
            installed_ver="1.8.0pre.3",
            extra_env={"MELTYPE_SYS_ROOT": str(sys_root)},
        )
        self.assertEqual(proc_verbose.returncode, 0, msg=proc_verbose.stderr)
        self.assertIn("AppRules: 4/4 件表示, 全件 (-v)", proc_verbose.stdout)
        self.assertIn("powershell.exe", proc_verbose.stdout)
        self.assertIn("com.apple.Terminal", proc_verbose.stdout)

    def test_doctor_masks_by_default_and_unmasks_with_no_mask(self):
        """-d の既定動作でホームディレクトリ・シークレットキー・URL認証・プロセス機密引数・プライベートIPがマスクされ、--no-mask 指定時は生値が表示されることを検証する"""
        sys_root = self.tmp_dir / "sysroot_mask"
        sys_root.mkdir()
        fake_home = self.tmp_dir / "home_secret_user"
        cfg_dir = fake_home / ".config"
        data_dir = fake_home / ".local" / "share"
        (cfg_dir / "meltype").mkdir(parents=True)
        (data_dir / "meltype").mkdir(parents=True)

        config_data = {
            "UserDictPath": f"{fake_home}/.local/share/meltype/user.dict",
            "ApiKey": "sk-live-secret-12345",
            "ProxyUrl": "http://alice:s3cr3t@192.168.1.50:8080/api?token=tok_abc",
            "LocalEndpoint": "http://127.0.0.1:8081",
            "AppRules": [
                {"AppName": "com.mitchellh.ghostty", "Mode": "Direct"},
            ],
        }
        (cfg_dir / "meltype" / "config.json").write_text(
            json.dumps(config_data, indent=2),
            encoding="utf-8",
        )

        common_env = {
            "MELTYPE_SYS_ROOT": str(sys_root),
            "HOME": str(fake_home),
            "XDG_CONFIG_HOME": str(cfg_dir),
            "XDG_DATA_HOME": str(data_dir),
            "MOCK_PGREP_ZENZAI": "12345 /opt/meltype/zenzai/llama-server --host 10.0.0.15 --api-key my-llama-secret",
        }

        # 1) デフォルト (-d): オプションなしで自動マスクされること
        proc = self._run_script(["-d"], installed_ver="1.8.0pre.3", extra_env=common_env)
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("マスク  : 有効", proc.stdout)
        self.assertIn("~/.config/meltype/config.json", proc.stdout)
        self.assertIn("~/.local/share/meltype/user.dict", proc.stdout)
        self.assertNotIn(str(fake_home), proc.stdout)
        self.assertNotIn("home_secret_user", proc.stdout)
        self.assertIn('"ApiKey": "<REDACTED>"', proc.stdout)
        self.assertNotIn("sk-live-secret-12345", proc.stdout)
        self.assertIn("http://<REDACTED>@<PRIVATE_IP>:8080/api?token=<REDACTED>", proc.stdout)
        self.assertNotIn("alice:s3cr3t", proc.stdout)
        self.assertNotIn("tok_abc", proc.stdout)
        self.assertIn("--host <PRIVATE_IP> --api-key <REDACTED>", proc.stdout)
        self.assertNotIn("my-llama-secret", proc.stdout)
        self.assertNotIn("10.0.0.15", proc.stdout)
        self.assertNotIn("192.168.1.50", proc.stdout)
        # ループバック (127.0.0.1) は診断上必要なためマスクしない
        self.assertIn("http://127.0.0.1:8081", proc.stdout)

        # 2) --no-mask 指定時: マスク解除され生値が表示されること
        proc_raw = self._run_script(["-d", "--no-mask"], installed_ver="1.8.0pre.3", extra_env=common_env)
        self.assertEqual(proc_raw.returncode, 0, msg=proc_raw.stderr)
        self.assertIn("マスク  : 無効", proc_raw.stdout)
        self.assertIn(str(fake_home), proc_raw.stdout)
        self.assertIn("sk-live-secret-12345", proc_raw.stdout)
        self.assertIn("10.0.0.15", proc_raw.stdout)
        self.assertIn("my-llama-secret", proc_raw.stdout)

    def test_doctor_wayland_gtk_im_module_warning_and_dbus_debuginfo(self):
        """Wayland + GTK_IM_MODULE=fcitx 時の警告・kwinrc・環境変数定義元の検出、および fcitx5 DebugInfo 出力を検証する"""
        sys_root = self.tmp_dir / "sysroot_wayland"
        (sys_root / "etc").mkdir(parents=True)
        (sys_root / "etc" / "environment").write_text("GTK_IM_MODULE=fcitx\nQT_IM_MODULE=fcitx\n", encoding="utf-8")

        fake_home = self.tmp_dir / "home_wl"
        cfg_dir = fake_home / ".config"
        cfg_dir.mkdir(parents=True)
        (cfg_dir / "kwinrc").write_text(
            "[Wayland]\nInputMethod[$e]=/usr/share/applications/fcitx5-wayland-launcher.desktop\n",
            encoding="utf-8",
        )

        proc = self._run_script(
            ["-d", "--delay", "0"],
            installed_ver="1.8.0pre.3",
            extra_env={
                "MELTYPE_SYS_ROOT": str(sys_root),
                "HOME": str(fake_home),
                "XDG_CONFIG_HOME": str(cfg_dir),
                "XDG_DATA_HOME": str(fake_home / ".local" / "share"),
                "XDG_SESSION_TYPE": "wayland",
                "GTK_IM_MODULE": "fcitx",
                "MOCK_PGREP_FCITX5": "2222 /usr/bin/fcitx5",
                "MOCK_DBUS_DEBUGINFO": "Group [1] has 1 InputContext(s)\n  IC [abc] program: frontend:fcitx5-gtk",
            },
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("KDE VirtualKeyboard : InputMethod[$e]=/usr/share/applications/fcitx5-wayland-launcher.desktop", proc.stdout)
        self.assertIn("[警告] Wayland セッションで GTK_IM_MODULE=fcitx が設定されています。", proc.stdout)
        self.assertIn("GTK_IM_MODULE=wayland ghostty", proc.stdout)
        self.assertIn("/etc/environment:1: GTK_IM_MODULE=fcitx", proc.stdout)
        self.assertIn("fcitx5 DebugInfo  :", proc.stdout)
        self.assertIn("IC [abc] program: frontend:fcitx5-gtk", proc.stdout)


if __name__ == "__main__":
    unittest.main()
