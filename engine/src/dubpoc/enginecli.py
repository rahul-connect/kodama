"""`uv run engine serve`: start the local API (docs/API.md) for the app.

  engine serve [--port 0]     127.0.0.1 only; port 0 = a random free port. Prints one JSON line
                              {"api", "port", "token", "pid", "url"} (also in <app-data>/engine.json).
                              Ctrl-C / SIGTERM / POST /v1/shutdown stop it cleanly.
"""

from __future__ import annotations

import argparse


def main() -> None:
    ap = argparse.ArgumentParser(prog="engine", description="AI Dub Studio engine")
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("serve", help="run the local API for the app (127.0.0.1)")
    s.add_argument("--port", type=int, default=0, help="default: a random free port")
    s.add_argument("--host", default="127.0.0.1", help=argparse.SUPPRESS)
    a = ap.parse_args()
    if a.cmd == "serve":
        from .server import serve  # noqa: PLC0415

        serve(a.host, a.port)


if __name__ == "__main__":
    main()
