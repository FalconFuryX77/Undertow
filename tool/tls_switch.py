"""A TCP relay whose target can be switched while it runs: for the device
test of certificate pinning (tool/pinning_test.sh). Test helper only.

    python tool/tls_switch.py <listen-port> <control-port> name=port [name=port ...]

Relays 127.0.0.1:<listen-port> to the first target until told otherwise.
On 127.0.0.1:<control-port>, plain HTTP:
    GET /to/<name>   relay new connections to that target from now on
    GET /stats       {"target": name, "connections": {name: count},
                      "traffic": [{"to": name, "up": bytes, "down": bytes, "open": bool}, ...]}
    GET /reset       forget the traffic so far

"traffic" counts, per connection, the bytes relayed each way: what the TLS
connection carries (handshake, records, alerts), without TCP/IP headers
(tool/remote_erase_test.py measures a check-in with it). A target named
"down" whose port refuses stands for no network.
"""
import json
import socket
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

listen, control = int(sys.argv[1]), int(sys.argv[2])
targets = dict((k, int(v)) for k, v in (a.split("=") for a in sys.argv[3:]))
state = {"target": next(iter(targets)), "connections": {k: 0 for k in targets}, "traffic": []}
lock = threading.Lock()


def pump(src, dst, count=None, way=None):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
            if count is not None:
                with lock:
                    count[way] += len(data)
    except OSError:
        pass
    finally:
        if count is not None:
            with lock:
                count["open"] = False
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def relay():
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", listen))
    srv.listen(64)
    while True:
        c, _ = srv.accept()
        with lock:
            name = state["target"]
            state["connections"][name] += 1
        try:
            up = socket.create_connection(("127.0.0.1", targets[name]))
        except OSError:
            c.close()
            continue
        count = {"to": name, "up": 0, "down": 0, "open": True}
        with lock:
            state["traffic"].append(count)
        threading.Thread(target=pump, args=(c, up, count, "up"), daemon=True).start()
        threading.Thread(target=pump, args=(up, c, count, "down"), daemon=True).start()


class Control(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/to/") and self.path[4:] in targets:
            with lock:
                state["target"] = self.path[4:]
        elif self.path == "/reset":
            with lock:
                state["traffic"] = []
        elif self.path != "/stats":
            self.send_response(404)
            self.end_headers()
            return
        with lock:
            body = json.dumps(state).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


threading.Thread(target=relay, daemon=True).start()
print(f"tls switch on {listen}, control on {control}, targets {targets}", flush=True)
ThreadingHTTPServer(("127.0.0.1", control), Control).serve_forever()
