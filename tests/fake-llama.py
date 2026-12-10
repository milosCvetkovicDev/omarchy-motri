#!/usr/bin/python3
"""Fake llama-server for the milos.llama regression tests. Loopback only, test use only.

Usage: fake-llama.py <scenario> <port-file>
  scenario:
    good       well-formed answers with one busy slot
    hostile    markup, wrong types, out-of-range numbers, junk metric lines, too many slots
    huge       a good /props, then oversized /metrics and /slots with a Content-Length header
               (curl refuses them up front)
    nolen      the same without Content-Length, streamed until the client hangs up (only the
               head -c cap can stop them)
    huge-props, nolen-props   /props over 2 MiB (with and without Content-Length); /metrics and
               /slots would answer well if asked
    props-500  /props answers 500; /metrics and /slots would answer well if asked
    props-junk /props answers 200 with a body that is not JSON; the rest as props-500
    sleeping   a single server whose /props says is_sleeping (it must not be asked for /slots)
    slow-health   /health answers after 3 s (a real timeout)
    loading    /health answers 503 while the model loads
    notllama   another web app on the port: /health answers 404 with HTML
    auth       a server started with --api-key: /health is public, everything else 401
    disabled   a server without --metrics and with --no-slots: /metrics and /slots answer 501
    router     llama-server in router mode: one loaded model with a busy slot, one loaded model
               whose per-model endpoints answer 501 (/metrics) and 401 (/slots, /props), and
               unloaded, failed, sleeping, loading and downloading models plus hostile ids
    router-many   20 models, two loaded: m03 (inside the first 16) and m17 (past the cap)
    router-crowd  18 loaded models (more than the 16 listed), a loaded one with a markup id, an
                  unloaded one with a bad id, an entry that is not an object and a duplicate id
    router-auth   router whose /models answers 401
    router-refuse router that answers 400 with markup to /models/load and /models/unload
    router-models-500, router-models-junk, router-models-shape, router-models-huge
                  /models answers 500, 200 with a body that is not JSON, 200 JSON without a
                  "data" array, or 200 over 256 KiB
    router-odd    a loaded model, a sleeping one, an unknown status value, a model without a
                  status and one whose status is a bare string
    router-slow   four loaded models whose per-model GETs answer after 3 s (uses up the
                  helper's shared time budget)
    slow       /health answers at once, every other GET after 3 s (tests the helper's time budget)
Binds 127.0.0.1 on a free port, creates an empty <port-file>.log (so a missing log means the
fake never started), writes the port number to <port-file>, serves until killed.
The canary metric line names <dir of port-file>/pwned; that file must never appear.
Every request is appended to <port-file>.log as "METHOD PATH" (POST adds " BODY"), so the suite
can assert which requests a helper sent (autoload=false on every per-model GET, nothing for a
model that is not loaded).
"""
import http.server
import json
import os
import sys
import time
import urllib.parse

SCENARIO = sys.argv[1]
PORT_FILE = sys.argv[2]
LOG_FILE = PORT_FILE + ".log"
CANARY = os.path.join(os.path.dirname(os.path.abspath(PORT_FILE)), "pwned")

MARKUP = '<img src="http://127.0.0.1:9/leak.png">'

GOOD_PROPS = {
    "model_alias": "qwen4",
    "model_path": "/home/user/models/qwen4/Qwen4-35B-A3B-Q4_K_M.gguf",
    "default_generation_settings": {"n_ctx": 65536},
    "total_slots": 1,
    "build_info": "b12977-abc1234",
    "is_sleeping": False,
    "modalities": {"vision": True, "audio": False},
    "chat_template_caps": {"reasoning_effort_levels": ["low", "medium", "high"]},
}

GOOD_METRICS = "\n".join([
    "# HELP llamacpp:prompt_tokens_total Number of prompt tokens processed.",
    "# TYPE llamacpp:prompt_tokens_total counter",
    "llamacpp:prompt_tokens_total 1200",
    "llamacpp:prompt_tokens_seconds 850.25",
    "llamacpp:tokens_predicted_total 640",
    "llamacpp:predicted_tokens_seconds 31.5",
    "llamacpp:requests_processing 1",
    "llamacpp:requests_deferred 0",
    "llamacpp:n_tokens_max 4096",
    "",
])

# Shapes seen from the real b12977 server on 2026-12-04: a busy slot sends next_token as an array
# of one object; an idle slot sends only id, is_processing, n_ctx and speculative.
GOOD_SLOTS = [
    {"id": 0, "id_task": 12, "n_ctx": 65536, "is_processing": True,
     "n_prompt_tokens": 41, "n_prompt_tokens_cache": 0, "n_prompt_tokens_processed": 41,
     "next_token": [{"has_next_token": True, "has_new_line": False, "n_remain": 464, "n_decoded": 136}],
     "params": {}, "speculative": False},
    {"id": 1, "is_processing": False, "n_ctx": 65536, "speculative": False},
]

HOSTILE_PROPS = {
    "model_alias": MARKUP,
    "model_path": "/models/<b>bold</b>.gguf",
    "default_generation_settings": {"n_ctx": "65536"},
    "total_slots": -5,
    "build_info": "b1-<script>",
    "is_sleeping": "yes",
    "modalities": {"vision": "true"},
    "chat_template_caps": {"reasoning_effort_levels": ["low", "<i>x</i>", "high", 7]},
}

HOSTILE_METRICS = "\n".join([
    "# HELP llamacpp:predicted_tokens_seconds Average generation throughput in tokens/s.",
    "llamacpp:predicted_tokens_seconds 21.5",
    "llamacpp:requests_processing 1",
    "llamacpp:evil $(touch " + CANARY + ") 1",
    "llamacpp:n_tokens_max 1e999",
    "llamacpp:prompt_tokens_total -5",
    "llamacpp:unknown_metric 5",
    'llamacpp:spec_decode_num_accepted_tokens_per_pos_total{position="0"} 3',
    "",
])

HOSTILE_SLOTS = [
    {"id": i, "id_task": 7, "n_ctx": 65536, "is_processing": i == 0,
     "next_token": {"n_decoded": 42 if i == 0 else "many", "n_remain": -1}}
    for i in range(20)
] + ["not-an-object"]

ERR_401 = json.dumps({"error": {"code": 401, "message": "Invalid API Key", "type": "authentication_error"}})
ERR_501 = json.dumps({"error": {"code": 501, "message": "This server does not support metrics endpoint.",
                                "type": "not_supported_error"}})
ERR_NOT_LOADED = json.dumps({"error": {"code": 400, "message": "model is not loaded", "type": "invalid_request_error"}})
ERR_NO_MODEL = json.dumps({"error": {"code": 400, "message": "model name is missing from the request",
                                     "type": "invalid_request_error"}})

# Router answers, shaped like the real b12977 router on 2026-12-05 (GET /props, GET /models)
ROUTER_PROPS = {"role": "router", "max_instances": 1, "models_autoload": True, "model_alias": "llama-server",
                "model_path": "none", "default_generation_settings": {"params": None, "n_ctx": 0},
                "build_info": "b12977-1579b0254"}
INKLING_PROPS = dict(GOOD_PROPS, model_alias="inkling-mini",
                     model_path="/home/user/models/Inkling-2-Mini-UD-Q4_K_M.gguf", modalities={})
TINY = "org/tiny-GGUF:Q4_K_M"


def model(mid, value, **extra):
    status = {"value": value, "args": ["llama-server", "--port", "40000"]}
    status.update(extra)
    return {"id": mid, "object": "model", "owned_by": "llamacpp", "status": status}


if SCENARIO == "router-many":
    ROUTER_MODELS = [model("m%02d" % i, "loaded" if i in (3, 17) else "unloaded") for i in range(20)]
elif SCENARIO == "router-crowd":
    ROUTER_MODELS = ([model("h%02d" % i, "loaded") for i in range(18)]
                     + [model(MARKUP, "loaded"), model("bad id", "unloaded"), "not-an-object",
                        model("h00", "unloaded")])
elif SCENARIO == "router-odd":
    ROUTER_MODELS = [
        model("inkling-mini", "loaded"),
        model("sleepy", "sleeping"),
        model("future", "hibernating"),
        {"id": "no-status", "object": "model"},
        {"id": "bare-status", "status": "loaded"},
    ]
elif SCENARIO == "router-slow":
    ROUTER_MODELS = [model("s%d" % i, "loaded") for i in range(4)]
else:
    ROUTER_MODELS = [
        model(MARKUP, "loaded"),
        model("inkling-mini", "loaded"),
        model(TINY, "loaded"),
        model("qwen-small", "unloaded"),
        model("broken", "unloaded", failed=True, exit_code=1),
        model("sleepy", "sleeping"),
        model("warming", "loading"),
        model("fetching", "downloading", progress={"https://x/m.gguf": {"done": 1, "total": 2}}),
        model("x" * 200, "loaded"),
        {"id": 42, "status": {"value": "loaded"}},
        {"id": "weird-status", "status": {"value": "<b>loaded</b>"}},
        "not-an-object",
    ]
LOADED = {m["id"] for m in ROUTER_MODELS
          if isinstance(m, dict) and isinstance(m.get("status"), dict) and m["status"]["value"] == "loaded"}
SLEEPING_PROPS = dict(GOOD_PROPS, is_sleeping=True)


class Handler(http.server.BaseHTTPRequestHandler):
    # HTTP/1.0 (the default): a body without Content-Length ends when the connection closes
    def log_message(self, *args):
        pass

    def send(self, code, body, ctype="application/json"):
        data = body.encode("utf-8") if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            # Expected when the client hangs up at its byte cap
            pass

    def stream(self, prefix, unit, total, ctype="application/json"):
        """Send prefix, then `unit` repeated until `total` bytes, without Content-Length."""
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.end_headers()
        try:
            self.wfile.write(prefix.encode())
            sent = len(prefix)
            chunk = (unit * (65536 // len(unit) + 1)).encode()
            while sent < total:
                self.wfile.write(chunk)
                sent += len(chunk)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def record(self, extra=""):
        with open(LOG_FILE, "a", encoding="utf-8") as fh:
            fh.write(self.command + " " + self.path + (" " + extra if extra else "") + "\n")

    def do_POST(self):
        length = min(int(self.headers.get("Content-Length") or 0), 4096)
        body = self.rfile.read(length).decode("utf-8", "replace") if length else ""
        self.record(body)
        if not SCENARIO.startswith("router") or self.path not in ("/models/load", "/models/unload"):
            return self.send(404, "{}")
        if SCENARIO == "router-refuse":
            return self.send(400, json.dumps({"error": {"code": 400, "message": MARKUP}}))
        return self.send(200, json.dumps({"success": True}))

    def router_get(self, path):
        url = urllib.parse.urlsplit(path)
        query = urllib.parse.parse_qs(url.query)
        if url.path == "/health":
            return self.send(200, json.dumps({"status": "ok"}))
        if url.path == "/models":
            if SCENARIO == "router-auth":
                return self.send(401, ERR_401)
            if SCENARIO == "router-models-500":
                return self.send(500, json.dumps({"error": {"code": 500, "message": "internal"}}))
            if SCENARIO == "router-models-junk":
                return self.send(200, "this is not json", "text/plain")
            if SCENARIO == "router-models-shape":
                return self.send(200, json.dumps({"object": "list", "models": ROUTER_MODELS}))
            if SCENARIO == "router-models-huge":
                pad = [model("pad%05d" % i, "unloaded") for i in range(3000)]
                return self.send(200, json.dumps({"data": ROUTER_MODELS + pad, "object": "list"}))
            return self.send(200, json.dumps({"data": ROUTER_MODELS, "object": "list"}))
        if url.path not in ("/props", "/slots", "/metrics"):
            return self.send(404, "{}")
        mid = query.get("model", [None])[0]
        if SCENARIO == "router-slow" and mid is not None:
            time.sleep(3)
        if mid is None:
            if url.path == "/props":
                return self.send(200, json.dumps(ROUTER_PROPS))
            return self.send(400, ERR_NO_MODEL)
        if mid not in LOADED:
            # The real router would load it here unless autoload=false
            return self.send(400, ERR_NOT_LOADED)
        if mid == TINY:
            return self.send(501, ERR_501) if url.path == "/metrics" else self.send(401, ERR_401)
        if url.path == "/props":
            return self.send(200, json.dumps(INKLING_PROPS))
        if url.path == "/metrics":
            return self.send(200, GOOD_METRICS, "text/plain")
        return self.send(200, json.dumps(GOOD_SLOTS))

    def do_GET(self):
        path = self.path
        self.record()
        if SCENARIO.startswith("router"):
            return self.router_get(path)
        if SCENARIO == "slow":
            if path != "/health":
                time.sleep(3)
            return self.send(200, json.dumps({"status": "ok"}) if path == "/health" else "{}")
        if SCENARIO == "loading":
            if path == "/health":
                return self.send(503, json.dumps({"error": {"code": 503, "message": "Loading model"}}))
            return self.send(503, "{}")
        if SCENARIO == "notllama":
            return self.send(404, "<html><body>Not Found</body></html>", "text/html")
        if SCENARIO == "slow-health" and path == "/health":
            time.sleep(3)
        if path == "/health":
            return self.send(200, json.dumps({"status": "ok"}))
        if path == "/props":
            if SCENARIO == "props-500":
                return self.send(500, json.dumps({"error": {"code": 500, "message": "internal"}}))
            if SCENARIO == "props-junk":
                return self.send(200, "this is not json", "text/plain")
            if SCENARIO == "huge-props":
                return self.send(200, json.dumps({"chat_template": "x" * (3 * 1024 * 1024)}))
            if SCENARIO == "nolen-props":
                return self.stream('{"chat_template": "', "x", 3 * 1024 * 1024)
            if SCENARIO == "sleeping":
                return self.send(200, json.dumps(SLEEPING_PROPS))
            if SCENARIO in ("huge", "nolen", "slow-health"):
                return self.send(200, json.dumps(GOOD_PROPS))
        if SCENARIO in ("props-500", "props-junk", "huge-props", "nolen-props", "sleeping", "slow-health"):
            if path == "/metrics":
                return self.send(200, GOOD_METRICS, "text/plain")
            if path == "/slots":
                return self.send(200, json.dumps(GOOD_SLOTS))
        if SCENARIO == "auth":
            return self.send(401, ERR_401)
        if SCENARIO == "disabled":
            if path in ("/metrics", "/slots"):
                return self.send(501, ERR_501)
            if path == "/props":
                return self.send(200, json.dumps(GOOD_PROPS))
        if SCENARIO == "good":
            if path == "/props":
                return self.send(200, json.dumps(GOOD_PROPS))
            if path == "/metrics":
                return self.send(200, GOOD_METRICS, "text/plain")
            if path == "/slots":
                return self.send(200, json.dumps(GOOD_SLOTS))
        if SCENARIO == "huge":
            if path == "/metrics":
                return self.send(200, "llamacpp:requests_processing 0\n" * 8000, "text/plain")
            if path == "/slots":
                return self.send(200, "[" + ",".join(["{}"] * 400000) + "]")
        if SCENARIO == "nolen":
            if path == "/metrics":
                return self.stream("", "llamacpp:requests_processing 0\n", 128 * 1024, "text/plain")
            if path == "/slots":
                return self.stream("[{}", ",{}", 1258291)
        if path == "/props":
            return self.send(200, json.dumps(HOSTILE_PROPS))
        if path == "/metrics":
            return self.send(200, HOSTILE_METRICS, "text/plain")
        if path == "/slots":
            return self.send(200, json.dumps(HOSTILE_SLOTS))
        return self.send(404, "{}")


def main():
    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    # An empty request log first: the suite treats a missing log as "the fake never started"
    with open(LOG_FILE, "w", encoding="utf-8"):
        pass
    tmp = PORT_FILE + ".part"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as fh:
        fh.write(str(port))
    os.rename(tmp, PORT_FILE)
    server.serve_forever()


if __name__ == "__main__":
    main()
