#!/usr/bin/env python3
"""Simulated Keygen API and file host. Usage: mock_keygen.py PORT_FILE FILES_DIR LOG_DIR"""
import json
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

PORT_FILE, FILES, LOGS = map(Path, sys.argv[1:4])
ACCOUNT = "1ded5600-356d-4dad-b4bd-760264e32100"
PRODUCT = "34eedf91-05ec-48d8-b5ab-43287512bed4"
# Ordered by creation date, as Keygen does: the newest version is not first.
RELEASES = [("1.9.0", "PUBLISHED"), ("1.10.0", "PUBLISHED"), ("1.2.0", "PUBLISHED"),
            ("1.3.0", "PUBLISHED"), ("2.0.0-beta.1", "PUBLISHED"), ("3.0.0", "DRAFT")]


class Base(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, body=b"", headers=None):
        self.send_response(status)
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class Storage(Base):
    def do_GET(self):
        if self.headers.get("Authorization"):
            (LOGS / "credential-leaked").touch()
            return self.reply(400)
        (LOGS / "storage-used").touch()
        return self.reply(200, (FILES / self.path.strip("/")).read_bytes())


class Api(Base):
    def do_GET(self):
        def error(status, detail):
            self.reply(status, json.dumps({"errors": [{"detail": detail}]}).encode())
        url = urlsplit(self.path)
        credential = self.headers.get("Authorization")
        if credential == "License SUSPENDED-KEY":
            return error(403, "License is \x1b[31msuspended")
        if credential != "License VALID-KEY":
            return error(401, "You must be authenticated")
        prefix = f"/v1/accounts/{ACCOUNT}/releases"
        if url.path == prefix:
            assert parse_qs(url.query)["product"] == [PRODUCT]
            data = [{"id": f"rel-{number}", "attributes": {"version": number, "status": status}}
                    for number, status in RELEASES]
            return self.reply(200, json.dumps({"data": data}).encode())
        name = url.path.rsplit("/", 1)[-1]
        number = name.removeprefix("atrium-code-").removesuffix(".sha256").removesuffix(".tar.gz")
        if url.path != f"{prefix}/rel-{number}/artifacts/{name}" or not (FILES / name).exists():
            return error(404, "The requested artifact was not found")
        return self.reply(303, headers={"Location": f"http://127.0.0.1:{STORAGE_PORT}/{name}"})


storage = ThreadingHTTPServer(("127.0.0.1", 0), Storage)
STORAGE_PORT = storage.server_address[1]
threading.Thread(target=storage.serve_forever, daemon=True).start()
api = ThreadingHTTPServer(("127.0.0.1", 0), Api)
PORT_FILE.with_suffix(".tmp").write_text(str(api.server_address[1]))
PORT_FILE.with_suffix(".tmp").rename(PORT_FILE)
api.serve_forever()
