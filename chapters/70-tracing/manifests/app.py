# One service of the shop. On every request it works for WORK_MS, calls each
# URL in CALLS in turn, and answers with the trace headers it got. It copies the
# request headers named in FORWARD to its own calls: that is all that tracing
# asks of it.
import os, time, urllib.error, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NAME = os.environ["NAME"]
CALLS = os.environ.get("CALLS", "").split()
FORWARD = os.environ.get("FORWARD", "").replace(",", " ").split()
WORK_MS = int(os.environ.get("WORK_MS", "0"))
FAIL_FOR = os.environ.get("FAIL_FOR", "")


class Service(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        time.sleep(WORK_MS / 1000)
        seen = [f"{h}={self.headers.get(h, '-')}" for h in ("traceparent", "x-request-id")]
        status, lines = 200, [" ".join([NAME, *seen])]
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
