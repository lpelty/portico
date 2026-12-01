#!/usr/bin/env python3
"""Post one fixed example of the month's spend to a running Portico gateway.

A stand-in for a deployment's own spend source. It finds the gateway the way
any producer does: the state folder is ``$PORTICO_HOME`` or ``~/.portico``;
``ledger.json`` there has the host and port, ``token`` the per-launch token.

    python3 post_spend.py          # post the example
    python3 post_spend.py --read   # GET /v1/spend: the app's switch and the last accepted body

Standard library only.
"""

from __future__ import annotations

import json
import os
import sys
import urllib.error
import urllib.request
from datetime import datetime
from pathlib import Path

# The numbers are made up. A real source works them out from its own records.
EXAMPLE = {
    "total": 350.20,
    "today": 18.40,
    "models": [
        {"name": "Opus 5.5", "tokens": 41_200_000, "dollars": 310.20},
        {"name": "Sonnet 5.5", "tokens": 12_000_000, "dollars": 40.00},
    ],
    "thresholds": [2200, 5000],
    "note": "Example figures, not real spend",
}


def body(now: datetime) -> dict:
    """The example as a ``POST /v1/spend`` body: this month, worked out ``now`` (a time with its zone)."""
    return {"month": now.strftime("%Y-%m"), **EXAMPLE, "as_of": now.isoformat(timespec="seconds")}


def gateway() -> tuple[str, str]:
    """The running gateway's ``http://host:port`` and its token."""
    home = Path(os.environ.get("PORTICO_HOME") or Path.home() / ".portico")
    ledger = json.loads((home / "ledger.json").read_text())
    return f"http://{ledger.get('host', '127.0.0.1')}:{ledger['port']}", (home / "token").read_text().strip()


def main(argv: list[str]) -> int:
    try:
        base, token = gateway()
    except (OSError, ValueError, KeyError) as e:
        print(f"no running gateway found: {e}", file=sys.stderr)
        return 1
    data = None if "--read" in argv else json.dumps(body(datetime.now().astimezone())).encode()
    request = urllib.request.Request(
        base + "/v1/spend",
        data=data,
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(request, timeout=5) as response:
            print(response.read().decode())
        return 0
    except urllib.error.HTTPError as e:
        print(f"{e.code}: {e.read().decode()}", file=sys.stderr)
    except OSError as e:
        print(f"could not reach the gateway at {base}: {e}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
