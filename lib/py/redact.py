#!/usr/bin/env python3
"""
GitHub Issue 等への投稿向けに、標準入力のテキストから機密・個人情報をマスクするフィルタ。

使い方:
    ... | python3 lib/py/redact.py "$HOME"

マスク対象:
  1. ホームディレクトリパス ($HOME) -> ~
  2. JSON / INI 形式のシークレット系キー値 -> <REDACTED>
  3. URL 内の認証情報 (scheme://user:pass@host) -> <REDACTED>
  4. URL クエリパラメータ内の認証トークン (?api_key= 等) -> <REDACTED>
  5. プロセス引数 (pgrep -a) の機密フラグ (--api-key 等) -> <REDACTED>
  6. プライベート IP アドレス (127.0.0.1 は除外) -> <PRIVATE_IP>
"""

import re
import sys

SECRET_KEYS = (
    r"(?:api[_-]?key|token|secret|password|passwd|credential"
    r"|authorization|access[_-]?key|private[_-]?key)"
)


def redact_text(data: str, home: str) -> str:
    """テキスト内の機密情報・個人情報を一括マスクして返す。"""
    home_trimmed = home.rstrip("/")
    if home_trimmed:
        data = data.replace(home_trimmed, "~")

    # JSON 形式のシークレット系キー値
    data = re.sub(
        rf'("[A-Za-z0-9_.-]*{SECRET_KEYS}[A-Za-z0-9_.-]*"\s*:\s*)"[^"]*"',
        lambda m: m.group(1) + '"<REDACTED>"',
        data,
        flags=re.IGNORECASE,
    )

    # INI / conf 形式 (Key=Value) のシークレット系キー値
    data = re.sub(
        rf"^(\s*[A-Za-z0-9_.-]*{SECRET_KEYS}[A-Za-z0-9_.-]*\s*=\s*).+$",
        r"\1<REDACTED>",
        data,
        flags=re.IGNORECASE | re.MULTILINE,
    )

    # URL 内の認証情報 (scheme://user:pass@host)
    data = re.sub(
        r"([a-zA-Z][a-zA-Z0-9+.-]*://)([^/\s:@\"']+:[^/\s@\"']+)@",
        r"\1<REDACTED>@",
        data,
    )

    # URL クエリパラメータ内の認証トークン (?api_key=... 等)
    data = re.sub(
        r"([?&](?:api[_-]?key|token|access_token|secret|password|key)=)([^&\s\"']+)",
        r"\1<REDACTED>",
        data,
        flags=re.IGNORECASE,
    )

    # プロセス引数 (pgrep -a) に含まれる機密フラグ (--api-key xxx 等)
    data = re.sub(
        r"(--?(?:api[_-]?key|token|secret|password|passwd|auth)(?:=|\s+))([^\s\"')]+)",
        r"\1<REDACTED>",
        data,
        flags=re.IGNORECASE,
    )

    # プライベート IP アドレス (127.0.0.1 は診断上必要なため除外)
    data = re.sub(
        r"\b(?:10(?:\.\d{1,3}){3}|192\.168(?:\.\d{1,3}){2}|172\.(?:1[6-9]|2\d|3[01])(?:\.\d{1,3}){2})\b",
        "<PRIVATE_IP>",
        data,
    )

    return data


def main() -> int:
    home = sys.argv[1] if len(sys.argv) > 1 else ""
    data = sys.stdin.read()
    sys.stdout.write(redact_text(data, home))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
