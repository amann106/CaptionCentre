"""Talk to a bridge running inside real DaVinci Resolve (no app needed).

1. `npm run setup-resolve` (installs Workspace > Scripts > CaptionCentre (Dev))
2. python -I tests/bridge_harness/live_bridge_check.py [wait_seconds]
3. In Resolve: Workspace > Scripts > CaptionCentre (Dev)

Waits for the bridge, runs read-only requests, prints timings, then asks the
bridge to exit so Resolve's script executor is free again.
"""
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from run_bridge_test import Bridge  # noqa: E402

MAILBOX = os.path.join(os.environ["LOCALAPPDATA"], "com.captioncentre.app", "resolve-bridge")
OUT = os.path.join(MAILBOX, "..", "live-bridge-check.json")


def main():
    wait = int(sys.argv[1]) if len(sys.argv) > 1 else 3600
    os.makedirs(MAILBOX, exist_ok=True)
    bridge = Bridge(MAILBOX)
    results = {"started": time.strftime("%Y-%m-%d %H:%M:%S")}
    print("waiting for the bridge (run Workspace > Scripts > CaptionCentre (Dev) in Resolve)...", flush=True)
    deadline = time.time() + wait
    while time.time() < deadline:
        try:
            body, ack, total = bridge.send({"func": "Ping"}, timeout=3)
            results["first_ping"] = {"body": body, "ms": round(total * 1000)}
            break
        except TimeoutError:
            req = os.path.join(MAILBOX, "request.txt")
            if os.path.exists(req):
                os.remove(req)
    else:
        print("bridge never answered")
        results["error"] = "bridge never answered"
        json.dump(results, open(OUT, "w"), indent=1)
        sys.exit(1)
    print("bridge is up", flush=True)

    def run(name, payload, timeout=60):
        try:
            body, ack, total = bridge.send(payload, timeout=timeout)
            results[name] = {"ok": True, "ack_ms": round((ack or 0) * 1000), "ms": round(total * 1000),
                             "body": body if len(json.dumps(body)) < 4000 else "<%d chars>" % len(json.dumps(body))}
        except Exception as e:  # noqa: BLE001
            results[name] = {"ok": False, "error": repr(e)}
        print(name, "->", json.dumps(results[name], ensure_ascii=False)[:300], flush=True)

    run("GetVersion", {"func": "GetVersion"})
    run("GetTimelineInfo", {"func": "GetTimelineInfo"})
    run("GetTemplates", {"func": "GetTemplates"})
    run("BigRequest_600KB", {"func": "NoSuchThing", "blob": "é日😀x" * 60000})
    pings = []
    for _ in range(20):
        _, _, total = bridge.send({"func": "Ping"}, timeout=10)
        pings.append(round(total * 1000))
    pings.sort()
    results["pings_ms"] = {"median": pings[10], "max": pings[-1]}
    print("20 pings ms: median", pings[10], "max", pings[-1])
    run("Exit", {"func": "Exit"}, timeout=10)
    json.dump(results, open(OUT, "w", encoding="utf-8"), indent=1, ensure_ascii=False)
    print("saved", os.path.abspath(OUT))


if __name__ == "__main__":
    main()
