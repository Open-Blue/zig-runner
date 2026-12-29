"""forge-live.sh's lost-answer check: an HTTP proxy in front of the instance that loses one answer.

    python3 -I forge-live-proxy.py LISTEN_HOST LISTEN_PORT UPSTREAM_HOST UPSTREAM_PORT LOG

Every request is passed to the instance and its answer back, one request a connection. The first
FetchTask answer that has a task is not passed back: the connection is closed unanswered, after the
instance assigned the task, as a cut connection or a timeout would lose it. Each FetchTask is said in
LOG, with whether it had the lost answer's request key (`x-runner-request-key`) and how many tasks
its answer had: forge-live.sh looks for the lost task answered again to the same key. No key is
written anywhere.
"""

import http.client
import http.server
import json
import sys
import threading

listen_host, listen_port, upstream_host, upstream_port, log_path = sys.argv[1:6]
lock = threading.Lock()
lost_key = None
lost_once = False


def say(line):
    with lock, open(log_path, "a", encoding="utf-8") as f:
        f.write(line + "\n")


def tasks_in(data):
    try:
        answer = json.loads(data)
    except ValueError:
        return 0
    return (1 if answer.get("task") else 0) + len(answer.get("additionalTasks") or [])


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):  # noqa: A002 - BaseHTTPRequestHandler's own name
        pass

    def do_POST(self):
        global lost_key, lost_once
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        skip = ("host", "connection", "content-length", "transfer-encoding")
        headers = {k: v for k, v in self.headers.items() if k.lower() not in skip}
        upstream = http.client.HTTPConnection(upstream_host, int(upstream_port), timeout=120)
        upstream.request("POST", self.path, body, headers)
        r = upstream.getresponse()
        data = r.read()
        upstream.close()
        self.close_connection = True
        if self.path.endswith("/FetchTask"):
            key = self.headers.get("x-runner-request-key") or ""
            n = tasks_in(data) if r.status == 200 else 0
            with lock:
                lose = n > 0 and not lost_once
                if lose:
                    lost_once, lost_key = True, key
                same = lost_key is not None and key != "" and key == lost_key
            if lose:
                say(f"proxy: lost an answer of {n} task(s); request key: {'yes' if key else 'none'}")
                return
            say(f"proxy: FetchTask {r.status}, {n} task(s); the lost answer's key: {'yes' if same else 'no'}")
        self.send_response(r.status)
        for k, v in r.getheaders():
            if k.lower() not in skip + ("date", "server"):
                self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)


server = http.server.ThreadingHTTPServer((listen_host, int(listen_port)), Handler)
say(f"proxy: up on {listen_host}:{listen_port}")
server.serve_forever()
