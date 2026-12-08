#!/usr/bin/env python3
"""Offline mock of the OpenCode Console Batch API, for smoke tests.

Emulates the bits the milk-run harvest depends on:
  * POST /inference/v1/batches            -> 202 {id, status: in_progress}
  * GET  /inference/v1/batches/{id}       -> status advances after N polls
  * GET  /inference/v1/batches/{id}/results -> 409 until ended, then paginated
  * POST /inference/v1/batches/{id}/cancel
  * GET  /inference/v1/batches
  * DELETE /inference/v1/batches/{id}

Every request gets a response; one custom_id per batch may be forced to fail.

Env:
  MOCK_POLLS_UNTIL_DONE  polls before a batch completes (default 2)
  MOCK_PAGE_SIZE         max rows per results page (default 2)
  MOCK_FAIL_IDS          comma-separated custom_ids that return an error row
  MOCK_STATUS            force an end status: completed|failed|cancelled|expired
  MOCK_NO_BATCH_PRICE    when model has no batch price, mimic a 400

Usage: python3 scripts/mock-opencode.py [--port 8787]
"""
import json
import os
import socketserver
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOCK = threading.Lock()
BATCHES = {}
COUNTER = [0]
PAGE_SIZE = int(os.environ.get("MOCK_PAGE_SIZE", "2"))
FAIL_IDS = set(filter(None, os.environ.get("MOCK_FAIL_IDS", "bad-item").split(",")))
FORCE_STATUS = os.environ.get("MOCK_STATUS", "")
NO_BATCH_PRICE = os.environ.get("MOCK_NO_BATCH_PRICE", "") not in ("", "0")
POLLS = int(os.environ.get("MOCK_POLLS_UNTIL_DONE", "2"))


def text_for(custom_id):
    # Deterministic pseudo-scores so ranking is observable in tests.
    score = {"triage-1": 3, "triage-2": 2, "triage-3": 0}.get(custom_id, abs(hash(custom_id)) % 4)
    return f"SCORE: {score}\nCandidate {custom_id} is {'worth a milk run' if score >= 2 else 'not worth a milk run'}."


def result_row(custom_id):
    if custom_id in FAIL_IDS:
        return {"custom_id": custom_id, "error": {"code": "provider_error", "message": "mock refusal"}}
    return {
        "custom_id": custom_id,
        "response": {
            "id": f"msg_{custom_id}",
            "type": "message",
            "role": "assistant",
            "content": [{"type": "text", "text": text_for(custom_id)}],
            "usage": {"input_tokens": 10, "output_tokens": 8},
        },
    }


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _send(self, code, payload):
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _err(self, code, message):
        self._send(code, {"error": {"code": code, "message": message}})

    def _body(self):
        n = int(self.headers.get("Content-Length", "0"))
        return json.loads(self.rfile.read(n) or b"{}")

    def _auth(self):
        h = self.headers.get("Authorization", "")
        if not h.startswith("Bearer ") or len(h) <= 7:
            self._err(401, "no credentials")
            return False
        return True

    def _path(self):
        return self.path.split("?")[0]

    def _query(self):
        from urllib.parse import parse_qs, urlparse
        return {k: v[0] for k, v in parse_qs(urlparse(self.path).query).items()}

    def do_POST(self):
        if not self._auth():
            return
        p = self._path()
        try:
            if p == "/inference/v1/batches":
                return self._submit()
            parts = p.strip("/").split("/")
            if len(parts) == 5 and parts[4] == "cancel":
                return self._cancel(parts[3])
        except Exception as exc:  # noqa: BLE001
            self._err(500, str(exc))
            return
        self._err(404, "no such route")

    def do_GET(self):
        if not self._auth():
            return
        p = self._path()
        parts = p.strip("/").split("/")
        try:
            if p == "/inference/v1/batches":
                return self._list()
            if len(parts) == 4:
                return self._get(parts[3])
            if len(parts) == 5 and parts[4] == "results":
                return self._results(parts[3])
        except Exception as exc:  # noqa: BLE001
            self._err(500, str(exc))
            return
        self._err(404, "no such route")

    def do_DELETE(self):
        if not self._auth():
            return
        parts = self._path().strip("/").split("/")
        if len(parts) == 4:
            with LOCK:
                b = BATCHES.get(parts[3])
                if not b:
                    return self._err(404, "no batch")
                if b["status"] not in ("completed", "failed", "cancelled", "expired"):
                    return self._err(409, "batch still running")
                del BATCHES[parts[3]]
            return self._send(200, {"id": parts[3], "object": "batch", "deleted": True})
        self._err(404, "no such route")

    # --- handlers -------------------------------------------------------
    def _submit(self):
        data = self._body()
        if NO_BATCH_PRICE:
            return self._err(400, f"model {data.get('model')} has no batch price")
        for field in ("endpoint", "model", "requests"):
            if field not in data:
                return self._err(400, f"{field} is required")
        if not (1 <= len(data["requests"]) <= 50000):
            return self._err(400, "requests must contain 1 to 50000 items")
        ids = [r["custom_id"] for r in data["requests"]]
        if len(set(ids)) != len(ids):
            return self._err(400, "duplicate custom_id")
        with LOCK:
            COUNTER[0] += 1
            bid = f"batch_mock{COUNTER[0]:04d}"
            BATCHES[bid] = {
                "id": bid,
                "object": "batch",
                "endpoint": data["endpoint"],
                "model": data["model"],
                "completion_window": "24h",
                "status": "in_progress",
                "created_at": int(time.time()),
                "finalized_at": None,
                "expires_at": int(time.time()) + 86400,
                "provider": "mock",
                "request_counts": {"total": len(ids), "completed": 0, "failed": 0},
                "usage": None,
                "results": None,
                "error": None,
                "_polls": 0,
                "_ids": ids,
            }
        self._send(202, self._public(BATCHES[bid]))

    def _public(self, b):
        return {k: v for k, v in b.items() if not k.startswith("_")}

    def _get(self, bid):
        with LOCK:
            b = BATCHES.get(bid)
            if not b:
                return self._err(404, "no batch with that ID")
            if b["status"] in ("in_progress", "validating"):
                b["_polls"] += 1
                if b["_polls"] >= POLLS or FORCE_STATUS:
                    self._finish(b)
            payload = self._public(b)
        self._send(200, payload)

    def _finish(self, b):
        b["status"] = FORCE_STATUS or "completed"
        ids = b["_ids"]
        if b["status"] == "completed":
            rows = [result_row(cid) for cid in ids]
            b["results"] = rows
            b["request_counts"] = {
                "total": len(ids),
                "completed": len(ids),
                "failed": sum(1 for r in rows if "error" in r),
            }
            b["usage"] = {"cost": 0.0042}
        elif b["status"] == "cancelled":
            b["results"] = [{"custom_id": cid, "error": {"code": "cancelled", "message": "cancelled"}} for cid in ids]
        elif b["status"] == "expired":
            b["results"] = [{"custom_id": cid, "error": {"code": "expired", "message": "expired"}} for cid in ids]
        else:
            b["error"] = {"message": "mock whole-batch failure"}
        b["finalized_at"] = int(time.time())

    def _results(self, bid):
        with LOCK:
            b = BATCHES.get(bid)
            if not b:
                return self._err(404, "no batch with that ID")
            if b["status"] not in ("completed", "failed", "cancelled", "expired"):
                return self._err(409, "results are not ready")
            rows = b["results"] or []
            q = self._query()
            limit = min(int(q.get("limit", "500")), PAGE_SIZE)
            start = int(q.get("cursor", "0") or 0)
            page = rows[start:start + limit]
            has_more = start + limit < len(rows)
            next_cursor = str(start + limit) if has_more else None
        self._send(200, {"object": "list", "data": page, "has_more": has_more, "next_cursor": next_cursor})

    def _cancel(self, bid):
        with LOCK:
            b = BATCHES.get(bid)
            if not b:
                return self._err(404, "no batch with that ID")
            if b["status"] in ("completed", "failed", "cancelled", "expired"):
                return self._err(409, "batch already ended")
            self._finish(b)
            b["status"] = "cancelled"
            payload = self._public(b)
        self._send(200, payload)

    def _list(self):
        q = self._query()
        limit = min(int(q.get("limit", "20")), 100)
        with LOCK:
            rows = list(BATCHES.values())[::-1][:limit]
            payload = {
                "object": "list",
                "data": [self._public(b) for b in rows],
                "first_id": rows[0]["id"] if rows else None,
                "last_id": rows[-1]["id"] if rows else None,
                "has_more": False,
            }
        self._send(200, payload)


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def server_bind(self):
        # HTTPServer.server_bind() calls socket.getfqdn(), which can hang for
        # seconds on a machine without working reverse DNS. Skip it.
        socketserver.TCPServer.server_bind(self)
        self.server_name = "mock"
        self.server_port = self.server_address[1]


def main():
    port = 8787
    args = sys.argv[1:]
    if "--port" in args:
        port = int(args[args.index("--port") + 1])
    server = Server(("127.0.0.1", port), Handler)
    print(f"mock batch api on http://127.0.0.1:{port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
