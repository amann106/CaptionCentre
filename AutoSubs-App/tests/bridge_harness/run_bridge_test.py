"""End-to-end test of the CaptionCentre mailbox bridge outside Resolve.

Runs the real generated launcher (src-tauri/resources/CaptionCentre.bundled.lua,
build it with `npm run bundle-resolve`) under LuaJIT with mock_resolve_env.lua,
then talks to it using the same file format as src-tauri/src/resolve_bridge.rs.

    python -I tests/bridge_harness/run_bridge_test.py <path-to-luajit> [installed CaptionCentre.lua]

With an installed launcher, checks the paths the app baked into it and runs
that copy, using its own mailbox.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
APP = os.path.dirname(os.path.dirname(HERE))
BUNDLED = os.path.join(APP, "src-tauri", "resources", "CaptionCentre.bundled.lua")
CHUNK = 32 * 1024


def encode_request(rid, body):
    chunks = []
    data = body
    while data:
        cut = min(len(data), CHUNK)
        # split on character boundaries (Python str slicing already does)
        chunks.append(data[:cut])
        data = data[cut:]
    lines = ["CCREQ 1 %s %d" % (rid, len(chunks))] + chunks + ["CCEND %s" % rid]
    return ("\n".join(lines) + "\n").encode("utf-8")


def parse_message(text):
    lines = [l[:-1] if l.endswith("\r") else l for l in text.split("\n")]
    parts = lines[0].split(" ")
    if len(parts) < 3 or parts[1] != "1":
        return None
    kind, rid = parts[0], parts[2]
    n = 0 if kind == "CCACK" else int(parts[3])
    if len(lines) < n + 2 or lines[n + 1] != "CCEND " + rid:
        return None
    return kind, rid, "".join(lines[1:n + 1])


def restore(s):
    # \uE0xx markers -> bytes -> UTF-8
    out = bytearray()
    for ch in s:
        cp = ord(ch)
        out += bytes([cp - 0xE000]) if 0xE000 <= cp <= 0xE0FF else ch.encode("utf-8")
    return out.decode("utf-8")


class Bridge:
    def __init__(self, mailbox):
        self.mailbox = mailbox
        self.counter = 0

    def send(self, payload, timeout=10):
        self.counter += 1
        rid = str(int(time.time() * 1000) * 1000 + self.counter)
        tmp = os.path.join(self.mailbox, "request.tmp")
        with open(tmp, "wb") as f:
            f.write(encode_request(rid, json.dumps(payload, ensure_ascii=False, separators=(",", ":"))))
        os.replace(tmp, os.path.join(self.mailbox, "request.txt"))
        t0 = time.perf_counter()
        acked_at = None
        while time.perf_counter() - t0 < timeout:
            for name in ("ack.txt", "response.txt"):
                p = os.path.join(self.mailbox, name)
                try:
                    msg = parse_message(open(p, "rb").read().decode("ascii"))
                except (OSError, ValueError, IndexError):
                    msg = None
                if not msg or msg[1] != rid:
                    continue
                if msg[0] == "CCACK" and acked_at is None:
                    acked_at = time.perf_counter() - t0
                if msg[0] == "CCRESP":
                    os.remove(os.path.join(self.mailbox, "request.txt"))
                    body = json.loads(msg[2])
                    return body, acked_at, time.perf_counter() - t0
            time.sleep(0.005)
        raise TimeoutError("no response to %s (acked=%s)" % (payload.get("func"), acked_at))


def main():
    luajit = sys.argv[1]
    work = tempfile.mkdtemp(prefix="cc-bridge-")
    mailbox = os.path.join(work, "mailbox é")
    os.makedirs(mailbox)
    # Like resolve_scripts.rs: a path the ANSI code page can't hold is passed
    # as its 8.3 short name, which is ASCII.
    lua_mailbox = mailbox
    if sys.platform == "win32":
        import ctypes
        buf = ctypes.create_unicode_buffer(1024)
        ctypes.windll.kernel32.GetShortPathNameW(mailbox, buf, 1024)
        lua_mailbox = buf.value
        assert lua_mailbox.isascii(), lua_mailbox
    if len(sys.argv) > 2:
        launcher = open(sys.argv[2], encoding="utf-8").read()
        resources, executable, mailbox = (
            re.search(r"^local %s = \[\[(.*)\]\]$" % name, launcher, re.M).group(1)
            for name in ("resources_folder", "app_executable", "mailbox_dir"))
        print("installed launcher:", resources, executable, mailbox, sep="\n  ")
        assert os.path.isfile(os.path.join(resources, "caption-bin.drb")), resources
        assert os.path.exists(executable), executable
        assert os.path.isdir(mailbox), mailbox
        stale = os.path.join(mailbox, "launch-request.txt")
        if os.path.exists(stale):
            os.remove(stale)
    else:
        launcher = open(BUNDLED, encoding="utf-8").read()
    launcher = (launcher.replace("[[__CC_RESOURCES_FOLDER__]]", "[[%s]]" % os.path.join(APP, "src-tauri", "resources"))
                .replace("[[__CC_APP_EXECUTABLE__]]", "[[C:\\fake\\CaptionCentre.exe]]")
                .replace("__CC_MAILBOX_DIR__", "[[%s]]" % lua_mailbox))
    env = open(os.path.join(HERE, "mock_resolve_env.lua"), encoding="utf-8").read()
    script = os.path.join(work, "launcher.lua")
    with open(script, "w", encoding="utf-8") as f:
        f.write(env + "\n" + launcher)
    proc = subprocess.Popen([luajit, script], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    failures = 0
    try:
        bridge = Bridge(mailbox)
        # launch request for the Open-from-Resolve watcher
        deadline = time.time() + 10
        lr = os.path.join(mailbox, "launch-request.txt")
        while not os.path.exists(lr) and time.time() < deadline:
            time.sleep(0.05)
        text = open(lr, "rb").read().decode() if os.path.exists(lr) else ""
        ok = text.startswith("CCLAUNCH 1 ") and "CCEND" in text
        print("launch-request.txt written:", ok, repr(text[:40]))
        failures += not ok

        body, ack, total = bridge.send({"func": "Ping"})
        print("Ping ->", body, "ack %.0f ms, total %.0f ms" % (ack * 1000, total * 1000))
        failures += body.get("message") != "Pong"

        body, ack, total = bridge.send({"func": "GetVersion"})
        print("GetVersion ->", body, "%.0f ms" % (total * 1000))
        failures += "version" not in body

        # Unknown function: error body, loop keeps running
        body, _, _ = bridge.send({"func": "NoSuchThing", "text": "café 日本 😀"})
        print("Unknown func ->", body)
        failures += not body.get("error")

        # Large request (~600 KB, many chunks, multibyte at boundaries) echoed back
        # through an error message is not available, so check it is decoded:
        big = {"func": "NoSuchThing", "blob": "é日😀x" * 60000}
        body, ack, total = bridge.send(big, timeout=30)
        print("600 KB request -> handled, total %.0f ms" % (total * 1000))
        failures += not body.get("error")

        # Garbage JSON body -> "Invalid JSON data" response, not a crash
        rid = "%d" % (int(time.time() * 1000) * 1000 + 999)
        with open(os.path.join(mailbox, "request.tmp"), "wb") as f:
            f.write(("CCREQ 1 %s 1\n{not json\nCCEND %s\n" % (rid, rid)).encode())
        os.replace(os.path.join(mailbox, "request.tmp"), os.path.join(mailbox, "request.txt"))
        t0 = time.time()
        got = None
        while time.time() - t0 < 5 and not got:
            try:
                m = parse_message(open(os.path.join(mailbox, "response.txt"), "rb").read().decode())
                if m and m[1] == rid:
                    got = json.loads(m[2])
            except OSError:
                pass
            time.sleep(0.01)
        print("Invalid JSON ->", got)
        failures += not (got and got.get("message") == "Invalid JSON data")
        os.remove(os.path.join(mailbox, "request.txt"))

        timings = []
        for _ in range(20):
            _, _, total = bridge.send({"func": "Ping"})
            timings.append(total * 1000)
        timings.sort()
        print("20 pings: median %.0f ms, max %.0f ms" % (timings[10], timings[-1]))

        body, _, _ = bridge.send({"func": "Exit"})
        print("Exit ->", body)
        proc.wait(timeout=10)
        print("bridge process exited with", proc.returncode)
    except Exception as e:  # noqa: BLE001
        print("FAILED:", repr(e))
        failures += 1
    finally:
        if proc.poll() is None:
            proc.kill()
        out = proc.stdout.read().decode("utf-8", "replace")
        print("--- bridge output ---")
        print(out[-2500:])
        if failures:
            print("kept test folder for inspection:", work)
        else:
            shutil.rmtree(work, ignore_errors=True)
    print("FAILURES:", failures)
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
