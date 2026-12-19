#!/usr/bin/env python3
"""Serve the same rolling measurements window on every poll."""
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
import json

STAMP = datetime.now(timezone.utc).isoformat(timespec="milliseconds")


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        measurements = [{
            "timestamp": STAMP,
            "T1": 0.12,
            "T2": 0.34,
            "status": "OK",
        }]
        payload = json.dumps(measurements).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *_args):
        pass


HTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
