"""Set up, run the responder for, and check the CaptionCentre Bridge Probe.

    python -I probe_tool.py install   # write test files, install probe scripts into Resolve
    python -I probe_tool.py respond   # answer the Lua probe's round-trip test (run before clicking)
    python -I probe_tool.py verify    # check everything the probes wrote
    python -I probe_tool.py uninstall # remove the probe scripts from Resolve and the test folder
"""
import ctypes
import json
import os
import shutil
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
BASE = os.path.join(os.environ["LOCALAPPDATA"], "CaptionCentre-probe")
UNI = os.path.join(BASE, "dossier-é-ü-日本")
RT = os.path.join(BASE, "rt")
SCRIPTS = os.path.join(os.environ["APPDATA"], "Blackmagic Design", "DaVinci Resolve", "Support",
                       "Fusion", "Scripts", "Utility")
LUA_NAME = "CaptionCentre Bridge Probe.lua"
PY_NAME = "CaptionCentre Bridge Probe (Python).py"
PREFS_PROFILES = os.path.join(os.environ["APPDATA"], "Blackmagic Design", "DaVinci Resolve", "Support",
                              "Fusion", "Profiles")


def checksum(data: bytes) -> int:
    h = 0
    for b in data:
        h = (h * 31 + b) % 4294967296
    return h


def short_path(path: str) -> str:
    buf = ctypes.create_unicode_buffer(1024)
    n = ctypes.windll.kernel32.GetShortPathNameW(path, buf, 1024)
    return buf.value if n else path


FIXTURES = {
    "read-small.txt": b"alpha\nbeta\ngamma\n",
    "read-crlf.txt": b"alpha\r\nbeta\r\ngamma\r\n",
    "read-noeol.txt": b"alpha\nbeta\ngamma",
    "read-utf8.txt": "café\nüber 日本\n😀 emoji\n".encode("utf-8"),
    "read-empty-lines.txt": b"a\n\n\nb\n",
    "read-line-1k.txt": b"k" * 1024 + b"\n",
    "read-line-64k.txt": b"m" * 65536 + b"\n",
    "read-line-1m.txt": (b"0123456789abcdef" * 65536) + b"\n",
    "read-line-4m.txt": (b"Z" * (4 * 1024 * 1024)) + b"\n",
    "read-many.txt": b"".join((b"%04d " % i) + b"r" * 295 + b"\n" for i in range(2000)),
}


def install():
    os.makedirs(UNI, exist_ok=True)
    if os.path.isdir(RT):
        shutil.rmtree(RT)
    os.makedirs(RT)
    for name in os.listdir(BASE):
        if name.startswith(("out-", "results-")) or name == "created-by-lua":
            p = os.path.join(BASE, name)
            shutil.rmtree(p) if os.path.isdir(p) else os.remove(p)
    for name in os.listdir(UNI):
        os.remove(os.path.join(UNI, name))
    expected = {}
    for name, data in FIXTURES.items():
        with open(os.path.join(BASE, name), "wb") as f:
            f.write(data)
        lines = data.split(b"\n")
        if lines and lines[-1] == b"":
            lines.pop()
        expected[name] = [{"len": len(l), "sum": checksum(l)} for l in lines[:6]] + [{"lines": len(lines)}]
    with open(os.path.join(UNI, "read-small.txt"), "wb") as f:
        f.write(FIXTURES["read-small.txt"])
    with open(os.path.join(BASE, "expected.json"), "w", encoding="utf-8") as f:
        json.dump(expected, f, indent=1)

    with open(os.path.join(HERE, "bridge_probe.lua"), encoding="utf-8") as f:
        lua = f.read().replace("__SHORT_UNI_DIR__", short_path(UNI))
    with open(os.path.join(SCRIPTS, LUA_NAME), "w", encoding="utf-8", newline="\n") as f:
        f.write(lua)
    shutil.copyfile(os.path.join(HERE, "bridge_probe.py"), os.path.join(SCRIPTS, PY_NAME))
    print("fixtures in", BASE)
    print("short path of non-ASCII folder:", short_path(UNI))
    print("installed:", os.path.join(SCRIPTS, LUA_NAME))
    print("installed:", os.path.join(SCRIPTS, PY_NAME))


def respond(timeout_s=1800):
    os.makedirs(RT, exist_ok=True)
    timing = []
    with open(os.path.join(RT, "responder-ready.txt"), "w") as f:
        f.write("ready\n")
    print("responder ready", flush=True)
    deadline = time.time() + timeout_s
    n = 1
    last_written = None
    while time.time() < deadline:
        if os.path.exists(os.path.join(RT, "probe-finished.txt")):
            break
        done = os.path.join(RT, "req-%d.done" % n)
        if not os.path.exists(done):
            time.sleep(0.002)
            continue
        seen = time.perf_counter()
        with open(os.path.join(RT, "req-%d.txt" % n), "rb") as f:
            raw = f.read()
        payload = raw.rstrip(b"\r\n")
        tmp = os.path.join(RT, "resp-%d.tmp" % n)
        with open(tmp, "wb") as f:
            f.write(b"echo %d\n" % checksum(payload))
        os.replace(tmp, os.path.join(RT, "resp-%d.txt" % n))
        written = time.perf_counter()
        timing.append({
            "round": n,
            "payload_bytes": len(payload),
            "line_ending": repr(raw[len(payload):]),
            # time from our reply landing to the probe's next request being complete:
            # Lua poll + read reply + write next request + write .done
            "lua_turnaround_ms": None if last_written is None else round((seen - last_written) * 1000, 1),
        })
        last_written = written
        n += 1
    with open(os.path.join(BASE, "rt-timing.json"), "w") as f:
        json.dump(timing, f, indent=1)
    turn = [t["lua_turnaround_ms"] for t in timing if t["lua_turnaround_ms"] is not None]
    small = [t["lua_turnaround_ms"] for t in timing[1:20] if t["lua_turnaround_ms"] is not None]
    big = [t["lua_turnaround_ms"] for t in timing[21:] if t["lua_turnaround_ms"] is not None]
    print("rounds answered:", len(timing))
    if turn:
        print("turnaround ms small: median %.1f max %.1f" % (sorted(small)[len(small) // 2], max(small)) if small else "")
        print("turnaround ms ~300KB: median %.1f max %.1f" % (sorted(big)[len(big) // 2], max(big)) if big else "")


def _read(name):
    p = os.path.join(BASE, name)
    return open(p, "rb").read() if os.path.exists(p) else None


def verify():
    def show(label, ok, detail=""):
        print("%-46s %s %s" % (label, "OK  " if ok else "FAIL", detail))

    t = _read("out-trunc.txt")
    show("overwrite truncates old content", t is not None and t.rstrip(b"\r\n") == b"short", repr(t[:30]) if t else "missing")
    show("WriteLine line ending", t is not None, repr(t[5:]) if t else "")
    u = _read("out-utf8.txt")
    want = "café über 日本 😀 end".encode("utf-8")
    show("UTF-8 bytes written intact", u is not None and u.rstrip(b"\r\n") == want, repr(u[:40]) if u else "missing")
    m = _read("out-line-1m.txt")
    show("1 MiB line written", m is not None and m.rstrip(b"\r\n") == b"abcdefgh" * 131072, "%s bytes" % (len(m) if m else 0))
    big = _read("out-4m.txt")
    show("4 MiB in 16 lines written", big is not None and len(big.rstrip(b"\r\n")) >= 4 * 1024 * 1024, "%s bytes" % (len(big) if big else 0))
    w = _read("out-write.txt")
    show("f:Write writes text", bool(w and w.strip()), repr(w[:40]) if w is not None else "missing")
    a = _read("out-append.txt")
    show("mode 3 appends", a is not None and b"first" in a and b"second" in a, repr(a[:40]) if a else "missing")
    show("write in non-ASCII folder (UTF-8 path)", os.path.exists(os.path.join(UNI, "out-utf8path.txt")))
    show("write in non-ASCII folder (8.3 path)", os.path.exists(os.path.join(UNI, "out-shortpath.txt")))
    show("non-ASCII file name written correctly", os.path.exists(os.path.join(BASE, "out-été.txt")),
         str([n for n in os.listdir(BASE) if n.startswith("out-") and not n.isascii()]))
    show("bmd.createdir made a folder", os.path.isdir(os.path.join(BASE, "created-by-lua")))
    show("os.remove deleted the file", not os.path.exists(os.path.join(BASE, "out-remove-me.txt"))
         and _read("results-lua.txt") is not None)
    show("os.rename renamed the file", os.path.exists(os.path.join(BASE, "out-rename-b.txt")))
    found = []
    if os.path.isdir(PREFS_PROFILES):
        for root, _, files in os.walk(PREFS_PROFILES):
            for fn in files:
                if fn.endswith(".prefs"):
                    data = open(os.path.join(root, fn), "rb").read()
                    if b"CaptionCentreProbe" in data:
                        found.append(os.path.join(root, fn))
    show("SetData flush wrote Fusion.prefs to disk", bool(found), "; ".join(found))
    res = _read("results-lua.txt")
    show("Lua results file written", res is not None)
    if res:
        print("\n--- results-lua.txt ---")
        print(res.decode("utf-8", "replace"))
    exp = _read("expected.json")
    if exp:
        print("--- expected line lengths/checksums ---")
        for k, v in json.loads(exp).items():
            print(k, v)
    py = _read("results-python.txt")
    print("\n--- results-python.txt ---")
    print(py.decode("utf-8", "replace") if py else "(missing: the Python probe did not run or could not write)")
    rt = _read("rt-timing.json")
    if rt:
        print("--- round trip ---")
        print(rt.decode()[:3000])


def uninstall():
    for name in (LUA_NAME, PY_NAME):
        p = os.path.join(SCRIPTS, name)
        if os.path.exists(p):
            os.remove(p)
    if os.path.isdir(BASE):
        shutil.rmtree(BASE)
    print("removed probe scripts and", BASE)


if __name__ == "__main__":
    if sys.argv[1] == "respond" and len(sys.argv) > 2:
        respond(int(sys.argv[2]))
    else:
        {"install": install, "respond": respond, "verify": verify, "uninstall": uninstall}[sys.argv[1]]()
