# CaptionCentre Bridge Probe (Python)
#
# Run from Workspace > Scripts in DaVinci Resolve 21.1+. Checks whether the
# Python scripting state still has normal file, process and socket access.
# It writes only to %LOCALAPPDATA%\CaptionCentre-probe\results-python.txt and
# does not touch the open project.
import sys

out = []


def log(s):
    s = str(s)
    print("[PyProbe] " + s)
    out.append(s)


log("================ CAPTIONCENTRE PYTHON PROBE START ================")
log("python " + sys.version.replace("\n", " "))
log("executable " + str(getattr(sys, "executable", None)))
for name in ("resolve", "fusion", "fu", "bmd", "app"):
    log("global %-8s %s" % (name, type(globals().get(name)).__name__))

for mod in ("os", "json", "socket", "subprocess", "pathlib", "time", "ctypes", "threading", "urllib.request"):
    try:
        __import__(mod)
        log("import %-15s OK" % mod)
    except Exception as e:  # noqa: BLE001 - we want every failure reported
        log("import %-15s FAIL %r" % (mod, e))

try:
    import os

    base = os.path.join(os.environ.get("LOCALAPPDATA", ""), "CaptionCentre-probe")
    log("listdir base: %d entries" % len(os.listdir(base)))
    with open(os.path.join(base, "read-small.txt"), "r", encoding="utf-8") as f:
        log("open() read OK: %r" % f.read()[:40])
    path = os.path.join(base, "results-python.txt")
    with open(path, "w", encoding="utf-8") as f:
        f.write("open() write works\n")
    log("open() write OK")
except Exception as e:  # noqa: BLE001
    log("file access FAIL %r" % (e,))

try:
    import time

    t0 = time.perf_counter()
    time.sleep(0.05)
    log("time.sleep OK (%.0f ms)" % ((time.perf_counter() - t0) * 1000))
except Exception as e:  # noqa: BLE001
    log("time FAIL %r" % (e,))

try:
    r = globals().get("resolve")
    if r is None:
        import DaVinciResolveScript as dvr  # type: ignore

        r = dvr.scriptapp("Resolve")
    log("resolve object: %s, version %s" % (type(r).__name__, r.GetVersionString() if r else None))
except Exception as e:  # noqa: BLE001
    log("resolve object FAIL %r" % (e,))

log("================ CAPTIONCENTRE PYTHON PROBE END ==================")
try:
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(out) + "\n")
except Exception:  # noqa: BLE001
    pass
