"""A TCP relay whose target can be switched while it runs: for the device
test of certificate pinning (tool/pinning_test.sh). Test helper only.

    python tool/tls_switch.py <listen-port> <control-port> name=port [name=port ...]

Relays 127.0.0.1:<listen-port> to the first target until told otherwise.
On 127.0.0.1:<control-port>, plain HTTP:
    GET /to/<name>   relay new connections to that target from now on
    GET /stats       {"target": name, "connections": {name: count}}
"""
import json
import socket
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

listen, control = int(sys.argv[1]), int(sys.argv[2])
targets = dict((k, int(v)) for k, v in (a.split("=") for a in sys.argv[3:]))
state = {"target": next(iter(targets)), "connections": {k: 0 for k in targets}}
lock = threading.Lock()


def pump(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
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
        threading.Thread(target=pump, args=(c, up), daemon=True).start()
        threading.Thread(target=pump, args=(up, c), daemon=True).start()


class Control(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/to/") and self.path[4:] in targets:
            with lock:
                state["target"] = self.path[4:]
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
