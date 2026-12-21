# One service of the exam's shop. On every request it works for WORK_MS, calls
# each URL in CALLS in turn, and answers with the trace headers it got. It copies
# the request headers named in FORWARD to its own calls. FAIL_FOR names a
# customer who gets a 500. With FLAKY=1, every other request gets a 503 on its
# first try (a retry carries the same request ID and works).
import collections, itertools, os, time, urllib.error, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NAME = os.environ["NAME"]
CALLS = os.environ.get("CALLS", "").split()
FORWARD = os.environ.get("FORWARD", "").replace(",", " ").split()
WORK_MS = int(os.environ.get("WORK_MS") or "0")
FAIL_FOR = os.environ.get("FAIL_FOR", "")
FLAKY = os.environ.get("FLAKY") == "1"
seen = collections.deque(maxlen=1000)
count = itertools.count()


class Service(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        time.sleep(WORK_MS / 1000)
        got = [f"{h}={self.headers.get(h, '-')}" for h in ("traceparent", "x-request-id")]
        status, lines = 200, [" ".join([NAME, *got])]
        rid = self.headers.get("x-request-id")
        if FLAKY and rid and rid not in seen:
            seen.append(rid)
            if next(count) % 2 == 0:
                status = 503
        if FAIL_FOR and self.headers.get("x-customer") == FAIL_FOR:
            status = 500
        headers = {h: self.headers[h] for h in FORWARD if self.headers.get(h)}
        for url in CALLS:
            try:
                with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=5) as r:
                    lines.append(r.read().decode().rstrip())
            except urllib.error.HTTPError as e:
                status = e.code
                lines.append(e.read().decode().rstrip())
            except OSError as e:
                status = 502
                lines.append(f"{NAME} cannot reach {url}: {e}")
        body = ("\n".join(lines) + "\n").encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("", 8080), Service).serve_forever()
