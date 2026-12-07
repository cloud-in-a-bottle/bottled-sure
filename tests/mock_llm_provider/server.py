"""Mock of the Bifrost app's openai-compat service: lists two models and answers every chat completion with "pong".

Like Bifrost, it refuses service calls without the full_access grant. GET /requests (on the app's own URL, so
owner-only) returns what it was sent, for the tests to inspect.
"""

import json
import time
from http.server import BaseHTTPRequestHandler
from http.server import ThreadingHTTPServer

MODELS = ["anthropic/claude-haiku-5-5", "anthropic/claude-sonnet-4-6", "anthropic/claude-sonnet-5-5"]
REQUESTS: list[dict[str, object]] = []


class Handler(BaseHTTPRequestHandler):
    def _send(self, status: int, payload: object) -> None:
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _service_call(self, body: dict[str, object]) -> bool:
        REQUESTS.append(
            {
                "method": self.command,
                "path": self.path,
                "consumer": self.headers.get("X-OpenHost-Consumer-Name"),
                "authorization_forwarded": "Authorization" in self.headers,
                "model": body.get("model"),
            }
        )
        grants = json.loads(self.headers.get("X-OpenHost-Permissions") or "[]")
        if not any(g.get("grant") == "full_access" for g in grants):
            self._send(
                403, {"error": "permission_required", "required_grant": {"grant": "full_access", "scope": "global"}}
            )
            return False
        return True

    def do_GET(self) -> None:
        if self.path == "/health":
            self._send(200, {"ok": True})
        elif self.path == "/requests":
            self._send(200, REQUESTS)
        elif self.path == "/service/openai/v1/models":
            if self._service_call({}):
                self._send(200, {"object": "list", "data": [{"id": m, "object": "model"} for m in MODELS]})
        else:
            self._send(404, {"error": "not found"})

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length) or b"{}")
        if self.path != "/service/openai/v1/chat/completions":
            self._send(404, {"error": "not found"})
            return
        if not self._service_call(body):
            return
        self._send(
            200,
            {
                "id": "chatcmpl-mock",
                "object": "chat.completion",
                "created": int(time.time()),
                "model": body.get("model"),
                "choices": [
                    {"index": 0, "message": {"role": "assistant", "content": "pong"}, "finish_reason": "stop"}
                ],
                "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
            },
        )


ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
