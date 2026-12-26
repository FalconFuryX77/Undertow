"""A slow TCP relay, for device tests that need an upload still running
when something else happens (tool/lock_upload_test.sh).

    python tool/slow_proxy.py <listen-port> <target-port> <bytes-per-second> [down]

Relays 127.0.0.1:<listen-port> to 127.0.0.1:<target-port>, holding the
phone-to-server direction to <bytes-per-second>; with "down", the
server-to-phone direction, all connections together, for downloads that go
on for a while (tool/restore_left_test.sh). That prints every 5 s how much
has gone through. Test helper only.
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


down_lock = threading.Lock()
down_sent = 0


def pump_down(src, dst, rate):
    global down_sent
    try:
        while True:
            data = src.recv(4 * 1024)
            if not data:
                break
            with down_lock:
                time.sleep(len(data) / rate)
            dst.sendall(data)
            down_sent += len(data)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            s.close()


def report():
    while True:
        time.sleep(5)
        print('%s sent %d KB' % (time.strftime('%H:%M:%S'), down_sent // 1000), flush=True)


def main():
    listen, target, rate = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
    down = sys.argv[4:] == ['down']
    if down:
        threading.Thread(target=report, daemon=True).start()
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(('127.0.0.1', listen))
    srv.listen(16)
    print('slow proxy %d -> %d at %d B/s' % (listen, target, rate), flush=True)
    while True:
        c, _ = srv.accept()
        print('%s connection' % time.strftime('%H:%M:%S'), flush=True)
        s = socket.create_connection(('127.0.0.1', target))
        if down:
            threading.Thread(target=pump, args=(c, s, 0), daemon=True).start()
            threading.Thread(target=pump_down, args=(s, c, rate), daemon=True).start()
            continue
        threading.Thread(target=pump, args=(c, s, rate), daemon=True).start()
        threading.Thread(target=pump, args=(s, c, 0), daemon=True).start()


if __name__ == '__main__':
    main()
