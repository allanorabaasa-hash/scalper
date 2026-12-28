#!/usr/bin/env python3
"""Local XScanner dashboard. Serves index.html and the status file XScanner writes.

Runs on your own machine only (binds to 127.0.0.1). It never sees broker logins.
Usage:
  python3 dashboard/server.py --status "/path/to/MQL5/Files/XScanner_status.json"
Then open http://127.0.0.1:8765 in a browser on the same machine.
"""
import argparse
import http.server
import json
import os
import socketserver

HERE = os.path.dirname(os.path.abspath(__file__))


def make_handler(status_path):
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path in ("/", "/index.html"):
                self._send(200, "text/html; charset=utf-8", open(os.path.join(HERE, "index.html"), "rb").read())
            elif self.path == "/api/status":
                try:
                    with open(status_path, "rb") as f:
                        body = f.read()
                    json.loads(body.decode("utf-8-sig"))  # make sure the file is complete JSON
                    self._send(200, "application/json", body)
                except FileNotFoundError:
                    self._send(404, "application/json", b'{"error":"status file not found yet"}')
                except (ValueError, UnicodeDecodeError):
                    # the EA may be mid-write; the page retries
                    self._send(503, "application/json", b'{"error":"status file busy"}')
            else:
                self._send(404, "text/plain", b"not found")

        def _send(self, code, ctype, body):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, fmt, *args):
            pass  # keep the terminal quiet

    return Handler


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--status", required=True, help="path to XScanner_status.json in MQL5/Files")
    ap.add_argument("--port", type=int, default=8765)
    args = ap.parse_args()
    socketserver.TCPServer.allow_reuse_address = True
    with socketserver.TCPServer(("127.0.0.1", args.port), make_handler(args.status)) as srv:
        print(f"XScanner dashboard: http://127.0.0.1:{args.port}  (reading {args.status})")
        srv.serve_forever()


if __name__ == "__main__":
    main()
