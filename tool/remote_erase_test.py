"""Remote erase on a device (Stage 4d), outside `flutter test` (which
uninstalls the app when its run ends, so an app that must be killed,
started again and looked at from outside could not be):

    python tool/remote_erase_test.py [device-id]     (default emulator-5554)

A local sync server on this PC, with the TEST-ONLY certificate in
packages/sync_core/test/tls, behind tool/tls_switch.py (which counts the
bytes each connection carries and can stand for "no network"), reached from
the phone through `adb reverse`. This script plays the new phone (it holds
the recovery keys: it makes accounts, devices, logins and orders with the
server's own test helpers) and checks receipts against the old phone's
receipt key. The debug app on the phone plays the old phone: debug-only
start-up hooks arm its locked queue as the vault would, and start the job
with no activity left, as on a locked phone. Each case starts from cleared
app data (`pm clear`, this app's only).

Cases:
  measure   check-ins with nothing ordered: bytes on the wire, with TLS
  locked    an order picked up by the locked job: erased, receipt verified
  cut       the phone dies right after the keys and comes back with no
            network: the erase finishes, the receipt waits, the network
            returns, the receipt arrives, nothing is left waiting
  preflag   the phone dies after the order's file is written, before the
            flag: no receipt until the next start has done the erase
  expired   the same, with a retry window already over: nothing is sent,
            the waiting receipt and its key are removed
  window    a retry window of 1 hour, and no network ever again: the receipt
            waits, and a job that needs no network removes it after the hour
            (emulator only: airplane mode, and the clock moved on; both are
            put back)
  forged    an order signed with another key (put in the server's database
            directly, as a hostile server would): ignored, the phone goes on
  other     an order for another phone of the account: ignored (both:
            no notification, the setting being off by default)
  notify    the opt-in notification on: an ignored order shows the cover's
            neutral line; an order carried out shows its own
  off       "cannot be erased remotely" (no listener): a valid order is
            never asked for, nothing is erased
  stopped   the queue stopped (the stop code, or a decoy opened): no
            check-in at all; armed again (the real vault opened): erased
  open      the open app checks in (the open-vault path): the process ends
            right after the keys, the job finishes; receipt verified
  gone      revoked without an order: the 410 answer, and its size

Leaves nothing behind: servers stopped, adb reverse removed, the app
uninstalled, the work folder (build/tmp/remote_erase_test) deleted unless
a case failed (then its logs are kept and named).
"""

from __future__ import annotations

import base64
import json
import os
import re
import shutil
import sqlite3
import struct
import subprocess
import sys
import time
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "server"))
sys.path.insert(0, os.path.join(ROOT, "server", "tests"))

import httpx  # noqa: E402
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey  # noqa: E402

from app.orders import ORDER_TAG, RECEIPT_TAG  # noqa: E402
from conftest import Account, b64, pub_bytes  # noqa: E402

DEVICE = sys.argv[1] if len(sys.argv) > 1 else "emulator-5554"
ADB = os.environ.get("ADB", "adb")
PKG = "com.videotrimmer.local"
ACT = f"{PKG}/com.videotrimmer.local.MainActivity"
SERVER_PORT, RELAY_PORT, CONTROL_PORT = 8463, 8465, 8466
TLS = os.path.join(ROOT, "packages", "sync_core", "test", "tls")
WORK = os.path.join(ROOT, "build", "tmp", "remote_erase_test")
PIN = json.load(open(os.path.join(TLS, "pins.json")))["right"]
URL = f"https://127.0.0.1:{RELAY_PORT}"

procs: list[subprocess.Popen] = []
# Set once the phone guard has passed: only then is the app ours to remove.
touched = False


# ── Plumbing ──

def adb(*args, check=False) -> str:
    # Bounded: "am start -W" can wait for ever for an activity whose process
    # a debug hook has ended on purpose.
    try:
        r = subprocess.run([ADB, "-s", DEVICE, *args], capture_output=True, text=True, timeout=60)
    except subprocess.TimeoutExpired:
        if check:
            raise RuntimeError(f"adb {' '.join(args)}: no answer in 60 s")
        return ""
    if check and r.returncode != 0:
        raise RuntimeError(f"adb {' '.join(args)}: {r.stderr.strip()}")
    return r.stdout.replace("\r", "")


def run_as(*args) -> str:
    return adb("shell", "run-as", PKG, *args)


def no_backup() -> set[str]:
    return set(run_as("ls", "no_backup").split())


def container_hash() -> str:
    return run_as("sha256sum", "files/thumbnails.cache").split(" ")[0]


def running() -> bool:
    return adb("shell", "pidof", PKG).strip() != ""


def start(hook: str | None = None, **extras) -> None:
    # The "arm" hook ends its process at once: nothing to wait for.
    args = ["shell", "am", "start"] + ([] if hook == "arm" else ["-W"]) + ["-n", ACT]
    if hook:
        args += ["--es", "eraseTest", hook]
    for k, v in extras.items():
        args += ["--es", k, v]
    adb(*args)


def stop_app() -> None:
    adb("shell", "am", "force-stop", PKG)


def control(path: str) -> dict:
    with urllib.request.urlopen(f"http://127.0.0.1:{CONTROL_PORT}{path}", timeout=5) as r:
        return json.loads(r.read())


def wait(what: str, cond, seconds: float) -> None:
    end = time.time() + seconds
    while time.time() < end:
        if cond():
            return
        time.sleep(1)
    raise AssertionError(f"timed out after {seconds:.0f} s: {what}")


def today() -> int:
    return int(time.time() // 86400)


# ── The new phone's side ──

class NewPhone:
    """An account with the new phone (its first device) and the old phone,
    as the recovery-code holder sees them."""

    def __init__(self, client: httpx.Client):
        self.acc = Account(client, invite="dev-invite")
        self.new = self.acc.add_device()
        self.old = self.acc.add_device()
        self.old_auth = self.acc.login(self.old)
        r = client.post("/v1/auth/order-token", json={"days": 90}, headers=self.old_auth)
        assert r.status_code == 200, r.text
        self.order_token = r.json()["token"]
        self.seed = os.urandom(32)
        self.receipt_pub = pub_bytes(Ed25519PrivateKey.from_private_bytes(self.seed))

    def arm_state(self, *, listen=True, retry_hours=720, stop_after_keys=False, stop_before_flag=False, notify=False) -> str:
        now_ms = int(time.time() * 1000)
        s = {"server": URL, "pins": [PIN], "token": "", "expires": now_ms + 86400_000}
        if listen:
            s["listen"] = {
                "account": self.acc.id,
                "device": self.old,
                "rpk": b64(pub_bytes(self.acc.recovery[0])),
                "token": self.order_token,
                "expires": now_ms + 90 * 86400_000,
                "seed": b64(self.seed),
                "checkinMinutes": 60,
                "retryHours": retry_hours,
                "testStopAfterKeys": stop_after_keys,
                "testStopBeforeFlag": stop_before_flag,
            }
            if notify:
                s["listen"]["notify"] = True
        return base64.b64encode(json.dumps(s).encode()).decode()

    def order(self, *, key=None, device=None, days=365) -> bytes:
        body = (
            bytes.fromhex(self.acc.id)
            + bytes.fromhex(device or self.old)
            + os.urandom(16)
            + bytes([0, 1])
            + struct.pack(">I", today() + days)
        )
        return body + (key or self.acc.recovery[0]).sign(ORDER_TAG + body)

    def send_order(self, blob: bytes) -> None:
        raw = json.dumps({"order": b64(blob)}).encode()
        r = self.acc.client.post(
            f"/v1/accounts/{self.acc.id}/devices/{self.old}/order",
            content=raw,
            headers={"Content-Type": "application/json", **self.acc.recovery_header(f"order-device:{self.old}", raw)},
        )
        assert r.status_code in (200, 201, 204), r.text

    def put_order_directly(self, blob: bytes) -> None:
        """As a hostile server would: the order goes into its database
        without the server's own check (and the phone is revoked)."""
        day = time.strftime("%Y-%m-%d 00:00:00.000000", time.gmtime(time.time() + 30 * 86400))
        c = sqlite3.connect(os.path.join(WORK, "server", "sync.db"))
        c.execute(
            "insert into orders (id, account_id, device_id, blob, mode, valid_until, created_at) values (?,?,?,?,?,?,?)",
            (blob[32:48].hex(), self.acc.id, self.old, blob, "now", day, "2026-01-01 00:00:00.000000"),
        )
        c.execute("update devices set revoked_at = ? where id = ?", ("2026-01-01 00:00:00.000000", self.old))
        c.commit()
        c.close()

    def revoke(self) -> None:
        r = self.acc.client.delete(
            f"/v1/accounts/{self.acc.id}/devices/{self.old}",
            headers=self.acc.recovery_header(f"revoke-device:{self.old}"),
        )
        assert r.status_code in (200, 204), r.text

    def row(self) -> dict:
        auth = self.acc.login(self.new)
        r = self.acc.client.get(f"/v1/accounts/{self.acc.id}/devices", headers=auth)
        assert r.status_code == 200, r.text
        return next(d for d in r.json() if d["device_id"] == self.old)

    def receipt_checks_out(self) -> bool:
        o = self.row()["order"]
        if not o or not o.get("receipt"):
            return False
        raw = base64.b64decode(o["receipt"])
        body, sig = raw[:49], raw[49:]
        if body[:16] != bytes.fromhex(self.acc.id) or body[16:32] != bytes.fromhex(self.old):
            return False
        if body[32:48].hex() != o["id"]:
            return False
        try:
            Ed25519PublicKey.from_public_bytes(self.receipt_pub).verify(sig, RECEIPT_TAG + body)
        except Exception:
            return False
        return True


# ── Cases ──

def grant_media() -> None:
    """The cover gallery asks for photo and video access at its first start;
    Android's prompt over the app would take the hooks' starts (they would
    go to the app under it). `pm clear` takes the grant back, so after each."""
    for p in ("READ_MEDIA_IMAGES", "READ_MEDIA_VIDEO", "READ_EXTERNAL_STORAGE"):
        adb("shell", "pm", "grant", PKG, "android.permission." + p)


def fresh(phone_state: str) -> str:
    """Cleared app data, something of each kind to erase, the queue armed.
    Returns the container's hash."""
    stop_app()
    adb("shell", "pm", "clear", PKG)
    grant_media()
    start("prepare")
    time.sleep(4)
    stop_app()
    h = container_hash()
    assert h, f"no container after prepare: {run_as('ls', 'files')}"
    arm_with(phone_state)
    assert "rc" in no_backup(), f"not armed: {no_backup()}"
    return h


def erased(h0: str) -> bool:
    nb = no_backup()
    return "tc" not in nb and "rc" not in nb and "media_cache" not in nb and container_hash() not in ("", h0)


def untouched(h0: str) -> None:
    nb = no_backup()
    assert "tc" not in nb and "tr" not in nb, f"an erase started: {nb}"
    assert container_hash() == h0, "the container changed"
    assert "media_cache" in nb and "rc" in nb, f"something went: {nb}"


def connections() -> int:
    return len(control("/stats")["traffic"])


def state_mtime() -> str:
    return run_as("stat", "-c", "%Y", "no_backup/rc/s").strip()


def arm_with(state: str) -> None:
    """The "arm" hook: writes the queue's state and ends its own process.
    Waited for until the state file has been written again (making the
    keystore key can take seconds on an emulator; a force-stop before that
    left a queue without its state), then force-stopped: Android may start
    an activity whose process ended by itself again, so "not running" is
    not something to wait for."""
    before = state_mtime()
    time.sleep(1.1)  # the file's time has a resolution of one second
    start("arm", state=state)
    wait("the arm hook wrote the state", lambda: state_mtime() not in ("", before), 60)
    time.sleep(1)
    stop_app()


def arm(p: NewPhone, **kw) -> None:
    """Armed again, as the vault does at an online unlock (a check-in is due
    at once: nothing was asked since)."""
    arm_with(p.arm_state(**kw))


def case_measure(client):
    p = NewPhone(client)
    fresh(p.arm_state())
    results = []
    for i in range(3):
        if i:
            arm(p)
        control("/reset")
        start("job")
        wait("a check-in", lambda: connections() >= 1, 120)
        time.sleep(4)
        stop_app()  # ends the process, so the connection closes
        wait("the connection closed", lambda: all(not t["open"] for t in control("/stats")["traffic"]), 30)
        t = control("/stats")["traffic"]
        results.append(t)
    return {"per check-in (new process each, full TLS handshake)": results}


def case_locked(client):
    p = NewPhone(client)
    h0 = fresh(p.arm_state())
    p.send_order(p.order())
    start("job")
    wait("erased by the locked job", lambda: erased(h0), 90)
    wait("the receipt", p.receipt_checks_out, 60)
    wait("nothing waiting", lambda: "tr" not in no_backup(), 30)
    row = p.row()
    return {"order": row["order"], "left in no_backup": sorted(no_backup())}


def case_cut(client):
    p = NewPhone(client)
    h0 = fresh(p.arm_state(stop_after_keys=True))
    p.send_order(p.order())
    start("job")
    wait("the process ended after the keys", lambda: not running(), 150)
    nb = no_backup()
    assert "tc" in nb and "tr" in nb, f"after the keys: {nb}"
    assert p.row()["order"]["delivered"], "not handed out"
    control("/to/down")
    start()  # the next start finishes the erase; the receipt finds no network
    wait("erase finished, receipt waiting", lambda: erased(h0) and "tr" in no_backup(), 90)
    time.sleep(10)
    assert not p.row()["order"]["receipt"], "a receipt arrived with no network"
    # Not force-stopped here: that would cancel the app's jobs (Android's rule).
    control("/to/right")
    # Nothing started by hand: the job's own retry (WorkManager's backoff) sends it.
    t0 = time.time()
    wait("the receipt after the network came back", p.receipt_checks_out, 420)
    waited = time.time() - t0
    wait("nothing waiting", lambda: "tr" not in no_backup(), 30)
    return {"receipt came after (s)": round(waited), "order": p.row()["order"], "left in no_backup": sorted(no_backup())}


def case_preflag(client):
    """Killed after the order's file, before the flag: nothing erased yet, and
    no receipt may go until the erase is done.

    WorkManager may start the interrupted job again at once, in a new
    process, which then finds the order's file and the vault keys and
    carries the erase out (Eraser.pending). So the network is cut as soon as
    the order's file is there: either the phone is still as it was killed
    (then the next start erases), or the new job has erased it offline;
    in both cases no receipt has gone, and it goes only after the erase."""
    p = NewPhone(client)
    h0 = fresh(p.arm_state(stop_before_flag=True))
    p.send_order(p.order())
    start("job")
    wait("the order's file written", lambda: "tr" in no_backup(), 150)
    control("/to/down")
    wait("killed before the flag, or erased by the job started again",
         lambda: erased(h0) or (not running() and "tc" not in no_backup()), 150)
    path = "erased by the job started again" if erased(h0) else "killed before the flag, nothing erased"
    if not erased(h0):
        assert container_hash() == h0, "nothing erased yet"
    time.sleep(5)
    assert not p.row()["order"]["receipt"], "a receipt went before the erase was done"
    if not erased(h0):
        start()  # the next start carries the erase out
        wait("erased", lambda: erased(h0), 120)
    assert "tr" in no_backup(), "the receipt still waits (no network)"
    control("/to/right")
    start("job")
    wait("the receipt, after the erase", p.receipt_checks_out, 240)
    wait("nothing waiting", lambda: "tr" not in no_backup(), 30)
    return {"path": path, "order": p.row()["order"]}


def case_expired(client):
    p = NewPhone(client)
    h0 = fresh(p.arm_state(retry_hours=0, stop_after_keys=True))
    p.send_order(p.order())
    start("job")
    wait("the process ended after the keys", lambda: not running(), 150)
    control("/to/down")
    start()
    wait("erase finished", lambda: erased(h0), 90)
    wait("the waiting receipt removed", lambda: "tr" not in no_backup(), 60)
    stop_app()
    control("/to/right")
    before = connections()
    start("job")
    time.sleep(20)
    assert not p.row()["order"]["receipt"], "a receipt was sent after its window"
    return {"connections after the window": connections() - before, "left in no_backup": sorted(no_backup())}


def app_jobs() -> list[dict]:
    """The app's jobs waiting in Android's scheduler, from its dump: id,
    namespace (newer WorkManager uses one), whether it needs a network, and
    the least time it still waits, as the dump writes it."""
    jobs = []
    for part in re.split(r"\n(?=  JOB )", adb("shell", "dumpsys", "jobscheduler", PKG)):
        # "JOB #u0a1/5: ..." or, in a namespace, "JOB name:u0a1/5: ..."
        m = re.match(r"  JOB (?:(\S+):|#)u\d+a\d+/(\d+): ", part)
        if not m or f"{PKG}/androidx.work" not in part.split("\n", 1)[0]:
            continue
        needs = re.search(r"Required constraints:(.*)", part)
        waits = re.search(r"Minimum latency: (\S+)", part)
        jobs.append({"id": m[2], "namespace": m[1], "network": "CONNECTIVITY" in (needs[1] if needs else ""),
                     "waits": waits[1] if waits else ""})
    return jobs


def case_window(client):
    """The shortest window (1 hour) on a phone that never gets a network
    again: the receipt waits, no longer than that, and its file goes. The
    hour isn't waited for: the emulator's clock is moved past it and Android
    is told to run the job it holds, so what is checked is that such a job
    exists (needing no network, due after the hour) and what it does."""
    assert adb("shell", "getprop", "ro.kernel.qemu").strip() == "1", "only on an emulator: this moves the clock"
    p = NewPhone(client)
    h0 = fresh(p.arm_state(retry_hours=1, stop_after_keys=True))
    p.send_order(p.order())
    start("job")
    wait("the process ended after the keys", lambda: not running(), 150)
    control("/to/down")
    adb("shell", "cmd", "connectivity", "airplane-mode", "enable")
    try:
        start()
        wait("erase finished, receipt waiting", lambda: erased(h0) and "tr" in no_backup(), 90)
        wait("the last job of the erase stored", lambda: any(not j["network"] for j in app_jobs()), 30)
        jobs = app_jobs()
        end = [j for j in jobs if not j["network"]]
        assert len(end) == 1, f"one job that needs no network: {jobs}"
        assert re.match(r"\+(59m|1h0?[01]m)", end[0]["waits"]), f"due after the hour: {jobs}"
        assert "tr" in no_backup(), "gone before its window ended"
        adb("shell", "settings", "put", "global", "auto_time", "0")
        adb("shell", "su", "0", "date", f"@{int(time.time()) + 3600 + 120}", check=True)
        space = ["-n", end[0]["namespace"]] if end[0]["namespace"] else []
        ran = adb("shell", "cmd", "jobscheduler", "run", "-f", *space, PKG, end[0]["id"])
        wait(f"the waiting receipt removed ({ran.strip()})", lambda: "tr" not in no_backup(), 60)
        wait("no job left", lambda: not app_jobs(), 30)
    finally:
        adb("shell", "su", "0", "date", f"@{int(time.time())}")
        adb("shell", "settings", "put", "global", "auto_time", "1")
        adb("shell", "cmd", "connectivity", "airplane-mode", "disable")
        control("/to/right")
    assert not p.row()["order"]["receipt"], "a receipt was sent after its window"
    return {"jobs while it waited": jobs, "left in no_backup": sorted(no_backup())}


def notices() -> list[str]:
    """The texts of this app's notifications now (dumpsys, not redacted)."""
    out = adb("shell", "dumpsys", "notification", "--noredact")
    texts = []
    mine = False
    for line in out.splitlines():
        if "NotificationRecord(" in line:
            mine = f"pkg={PKG}" in line
        elif mine and "android.text=" in line:
            texts.append(line.split("android.text=", 1)[1].strip())
    return texts


def allow_notifications() -> None:
    """As if the user had allowed them (Android 13+), so that "none shown"
    means the app posted none, not that Android hid it."""
    adb("shell", "pm", "grant", PKG, "android.permission.POST_NOTIFICATIONS")


def case_ignored(client, kind):
    p = NewPhone(client)
    h0 = fresh(p.arm_state())
    allow_notifications()
    if kind == "forged":
        p.put_order_directly(p.order(key=Ed25519PrivateKey.generate()))
    else:
        third = p.acc.add_device()
        p.put_order_directly(p.order(device=third))
    control("/reset")
    start("job")
    wait("a check-in", lambda: connections() >= 1, 120)
    time.sleep(8)
    untouched(h0)
    # It goes on: the next check-in (the open app asks) is made, and still ignored.
    n = connections()
    start("checkinNow")
    wait("another check-in", lambda: connections() > n, 60)
    time.sleep(5)
    untouched(h0)
    stop_app()
    assert not notices(), f"a notification with the setting off: {notices()}"
    return {"check-ins": connections(), "erased": False, "notifications": notices()}


def case_notify(client):
    """The opt-in notification: an order the phone ignores shows the
    cover's neutral line once; an order carried out shows its own line."""
    p = NewPhone(client)
    h0 = fresh(p.arm_state(notify=True))
    allow_notifications()
    p.put_order_directly(p.order(key=Ed25519PrivateKey.generate()))
    control("/reset")
    start("job")
    wait("a check-in", lambda: connections() >= 1, 120)
    wait("the notification", lambda: any("could not be completed" in t for t in notices()), 30)
    untouched(h0)
    ignored = notices()
    for word in ("vault", "erase", "backup", "order", "wipe"):
        assert all(word not in t.lower() for t in ignored), f"{word!r} in {ignored}"
    # Armed again with a real order waiting: carried out, with its line.
    stop_app()
    p2 = NewPhone(client)
    arm_with(p2.arm_state(notify=True))
    p2.send_order(p2.order())
    start("job")
    wait("erased by the locked job", lambda: erased(h0), 90)
    wait("the second notification", lambda: any("Cleanup started" in t for t in notices()), 30)
    return {"ignored": ignored, "after the erase": notices()}


def case_off(client):
    p = NewPhone(client)
    h0 = fresh(p.arm_state(listen=False))
    p.send_order(p.order())
    control("/reset")
    start("job")
    time.sleep(15)
    start("checkinNow")
    time.sleep(10)
    stop_app()
    untouched(h0)
    return {"connections": connections(), "delivered": p.row()["order"]["delivered"]}


def case_stopped(client):
    p = NewPhone(client)
    h0 = fresh(p.arm_state())
    start("stopQueue")
    time.sleep(3)
    stop_app()
    assert "rc" not in no_backup(), "the stop left the queue"
    p.send_order(p.order())
    control("/reset")
    start("job")
    time.sleep(15)
    start("checkinNow")
    time.sleep(10)
    stop_app()
    assert connections() == 0, "a check-in after the stop"
    assert container_hash() == h0, "erased after the stop"
    assert not p.row()["order"]["delivered"]
    # The real vault opened again: armed again (as the vault does), then erased.
    arm(p)
    start("job")
    wait("erased once armed again", lambda: erased(h0), 90)
    wait("the receipt", p.receipt_checks_out, 60)
    return {"connections while stopped": 0, "order": p.row()["order"]}


def case_open(client):
    p = NewPhone(client)
    h0 = fresh(p.arm_state())
    p.send_order(p.order())
    start("checkinNow")
    wait("the app's process ended", lambda: not running() or erased(h0), 60)
    wait("erased (the job finishes it)", lambda: erased(h0), 120)
    wait("the receipt", p.receipt_checks_out, 60)
    return {"order": p.row()["order"]}


def case_gone(client):
    p = NewPhone(client)
    h0 = fresh(p.arm_state())
    control("/reset")
    start("job")
    wait("a check-in (not revoked)", lambda: connections() >= 1, 60)
    time.sleep(4)
    stop_app()
    ok = control("/stats")["traffic"]
    p.revoke()
    arm(p)
    control("/reset")
    start("job")
    wait("a check-in (revoked, no order)", lambda: connections() >= 1, 60)
    time.sleep(4)
    stop_app()
    gone = control("/stats")["traffic"]
    untouched_but_stopped = container_hash() == h0
    return {"200 (nothing ordered)": ok, "410 (revoked, no order)": gone, "container kept": untouched_but_stopped}


CASES = {
    "measure": case_measure,
    "locked": case_locked,
    "cut": case_cut,
    "preflag": case_preflag,
    "expired": case_expired,
    "window": case_window,
    "forged": lambda c: case_ignored(c, "forged"),
    "other": lambda c: case_ignored(c, "other"),
    "notify": case_notify,
    "off": case_off,
    "stopped": case_stopped,
    "open": case_open,
    "gone": case_gone,
}


def main() -> int:
    guard = subprocess.run(
        ["bash", "-c", f'source tool/phone_guard.sh && phone_guard "{ADB}" "{DEVICE}" "{PKG}"'],
        cwd=ROOT, capture_output=True, text=True,
    )
    if guard.returncode != 0:
        print(guard.stdout + guard.stderr)
        return 1
    global touched
    touched = True
    only = os.environ.get("CASES", "").split(",") if os.environ.get("CASES") else list(CASES)
    shutil.rmtree(WORK, ignore_errors=True)
    os.makedirs(os.path.join(WORK, "server"))
    if os.environ.get("SKIP_BUILD") != "1":
        b = subprocess.run("flutter build apk --debug", shell=True, cwd=ROOT, capture_output=True, text=True)
        if b.returncode != 0:
            print(b.stdout[-3000:] + b.stderr[-3000:])
            return 1
    adb("install", "-r", os.path.join(ROOT, "build", "app", "outputs", "flutter-apk", "app-debug.apk"), check=True)
    grant_media()

    env = dict(os.environ)
    w = WORK.replace("\\", "/")
    env.update(
        SYNC_DB_URL=f"sqlite:///{w}/server/sync.db",
        SYNC_BLOB_DIR=f"{w}/server/blobs",
        SYNC_STAGING_DIR=f"{w}/server/staging",
        SYNC_INVITE_CODES="dev-invite",
    )
    log = open(os.path.join(WORK, "server.log"), "w")
    procs.append(subprocess.Popen(
        [sys.executable, "-m", "uvicorn", "app.main:create_app", "--factory", "--host", "127.0.0.1",
         "--port", str(SERVER_PORT), "--ssl-keyfile", os.path.join(TLS, "right.key"),
         "--ssl-certfile", os.path.join(TLS, "right.pem")],
        cwd=os.path.join(ROOT, "server"), env=env, stdout=log, stderr=subprocess.STDOUT,
    ))
    rlog = open(os.path.join(WORK, "relay.log"), "w")
    procs.append(subprocess.Popen(
        [sys.executable, os.path.join(ROOT, "tool", "tls_switch.py"), str(RELAY_PORT), str(CONTROL_PORT),
         f"right={SERVER_PORT}", "down=9"],
        stdout=rlog, stderr=subprocess.STDOUT,
    ))
    adb("reverse", f"tcp:{RELAY_PORT}", f"tcp:{RELAY_PORT}", check=True)
    client = httpx.Client(base_url=f"https://127.0.0.1:{SERVER_PORT}", verify=os.path.join(TLS, "ca.pem"), timeout=20)
    for _ in range(60):
        try:
            if client.get("/health").status_code == 200:
                control("/stats")
                break
        except Exception:
            time.sleep(0.5)
    failed = []
    for name in only:
        control("/to/right")
        t0 = time.time()
        try:
            out = CASES[name](client)
            print(f"[{name}] PASS ({time.time() - t0:.0f} s): {json.dumps(out)}", flush=True)
        except Exception as e:  # noqa: BLE001
            failed.append(name)
            print(f"[{name}] FAIL ({time.time() - t0:.0f} s): {type(e).__name__}: {e}", flush=True)
            print(f"    no_backup: {sorted(no_backup())}; running: {running()}", flush=True)
            adb("logcat", "-d", "-t", "300", "-v", "brief", "*:W")
            with open(os.path.join(WORK, f"logcat-{name}.txt"), "w", encoding="utf-8") as f:
                f.write(adb("logcat", "-d", "-t", "600"))
    client.close()
    if failed:
        print(f"RESULT: FAILED: {', '.join(failed)} (logs kept in {WORK})")
    else:
        print(f"RESULT: PASS ({len(only)} cases on {DEVICE})")
    return 1 if failed else 0


def cleanup(keep: bool) -> None:
    if touched:  # never the app of a phone the guard refused
        stop_app()
        adb("uninstall", PKG)
        adb("reverse", "--remove", f"tcp:{RELAY_PORT}")
    for p in procs:
        p.terminate()
        try:
            p.wait(10)
        except subprocess.TimeoutExpired:
            p.kill()
    if not keep:
        shutil.rmtree(WORK, ignore_errors=True)


if __name__ == "__main__":
    code = 1
    try:
        code = main()
    finally:
        cleanup(keep=code != 0)
    sys.exit(code)
