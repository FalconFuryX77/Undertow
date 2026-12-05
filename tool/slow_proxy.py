"""A slow TCP relay, for device tests that need an upload still running
when something else happens (tool/lock_upload_test.sh).

    python tool/slow_proxy.py <listen-port> <target-port> <bytes-per-second>

Relays 127.0.0.1:<listen-port> to 127.0.0.1:<target-port>, holding the
phone-to-server direction to <bytes-per-second>. Test helper only.
"""
import socket
import sys
import threading
import time


def pump(src, dst, rate):
    chunk = 16 * 1024
    try:
        while True:
            data = src.recv(chunk)
            if not data:
                break
            dst.sendall(data)
            if rate:
                time.sleep(len(data) / rate)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            s.close()


def main():
    listen, target, rate = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(('127.0.0.1', listen))
    srv.listen(16)
    print('slow proxy %d -> %d at %d B/s' % (listen, target, rate), flush=True)
    while True:
        c, _ = srv.accept()
        print('%s connection' % time.strftime('%H:%M:%S'), flush=True)
        s = socket.create_connection(('127.0.0.1', target))
        threading.Thread(target=pump, args=(c, s, rate), daemon=True).start()
        threading.Thread(target=pump, args=(s, c, 0), daemon=True).start()


if __name__ == '__main__':
    main()
