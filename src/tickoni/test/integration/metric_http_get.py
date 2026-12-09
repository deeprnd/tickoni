#!/usr/bin/env python3
"""Simple HTTP GET client for metric tile integration tests.

Usage: metric_http_get.py <host> <port> <path> [timeout_ms]
Output: JSON with status_code, body, error (if any), and elapsed_us: the
request's own duration (connect to last body byte), measured here so the
interpreter's start-up is not part of it.
Exit 0 on success, 1 on failure.
"""

import sys
import json
import urllib.request
import urllib.error
import socket
import time

def main():
    if len(sys.argv) < 4:
        print(json.dumps({"error": "usage: metric_http_get.py <host> <port> <path> [timeout_ms]"}))
        sys.exit(1)

    host = sys.argv[1]
    port = int(sys.argv[2])
    path = sys.argv[3]
    timeout_s = float(sys.argv[4]) / 1000.0 if len(sys.argv) > 4 else 10.0

    url = f"http://{host}:{port}{path}"

    import os
    stderr_log = os.environ.get("METRIC_HTTP_DEBUG", "1")
    if stderr_log != "0":
        sys.stderr.write(f"[metric-http] DEBUG: host={host!r} port={port} path={path!r} timeout_s={timeout_s} url={url}\n")
        sys.stderr.flush()

    try:
        req = urllib.request.Request(url)
        start = time.perf_counter()
        with urllib.request.urlopen(req, timeout=timeout_s) as resp:
            body = resp.read().decode("utf-8", errors="replace")
            elapsed_us = int((time.perf_counter() - start) * 1e6)
            print(json.dumps({
                "status_code": resp.status,
                "body": body,
                "error": None,
                "elapsed_us": elapsed_us,
            }))
            sys.exit(0)
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", errors="replace")
        print(json.dumps({
            "status_code": e.code,
            "body": body,
            "error": None,
        }))
        sys.exit(0)  # 404 etc. are not failures
    except Exception as e:
        print(json.dumps({
            "status_code": 0,
            "body": "",
            "error": str(e),
        }))
        sys.exit(1)

if __name__ == "__main__":
    main()
