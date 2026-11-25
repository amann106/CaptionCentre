"""Install or remove the CaptionCentre test helpers in Resolve's Scripts menu.

    python -I tools/resolve-test/install.py          # install
    python -I tools/resolve-test/install.py remove   # uninstall

Adds Workspace > Scripts > CaptionCentre Test - Test Project, which opens a
project with the test-media clips on their own timelines, and
CaptionCentre Test - Clear Captions, which removes CaptionCentre's captions
(and the empty tracks they leave) from that project's open timeline. (The caption
template build script opens its own "CaptionCentre Template Build" project.)
Also adds CaptionCentre Test - Probe B and C (probe_bc.lua), a one-off diagnostic
for the caption macro's delay spline (B) and emptied tracks not being deleted (C);
it writes %LOCALAPPDATA%\\com.captioncentre.app\\bc-probe.log.
"""
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
MEDIA = os.path.join(REPO, "test-media")
UTILITY = os.path.join(os.environ["APPDATA"], "Blackmagic Design", "DaVinci Resolve",
                       "Support", "Fusion", "Scripts", "Utility")
CAPTION_STYLE = os.path.join(REPO, "AutoSubs-App", "src-tauri", "resources", "modules", "caption_style.lua")
APP_DATA = os.path.join(os.environ["LOCALAPPDATA"], "com.captioncentre.app")
PROBE_LOG = os.path.join(APP_DATA, "bc-probe.log")
PROBE_NAME = "CaptionCentre Test - Probe B and C.lua"

SCRIPTS = {
    "CaptionCentre Test - Test Project.lua": ("CaptionCentre Test", [
        ("English test", "english-2-speakers-75s.mp4"),
        ("Spanish test", "spanish-2-speakers-75s.mp4"),
    ]),
}


def lua_string(s):
    assert "]]" not in s and s.isascii(), s
    return "[[" + s + "]]"


def main():
    remove = len(sys.argv) > 1 and sys.argv[1] == "remove"
    template = open(os.path.join(HERE, "open_test_project.lua"), encoding="utf-8").read()
    # Retired helper: the template build script now opens its own project.
    old = os.path.join(UTILITY, "CaptionCentre Test - Template Build Project.lua")
    if os.path.exists(old):
        os.remove(old)
    for file_name, (project, timelines) in SCRIPTS.items():
        dest = os.path.join(UTILITY, file_name)
        if remove:
            for path in (dest, os.path.join(UTILITY, "CaptionCentre Test - Clear Captions.lua"),
                         os.path.join(UTILITY, PROBE_NAME)):
                if os.path.exists(path):
                    os.remove(path)
                    print("removed", path)
            continue
        entries = ", ".join("{ name = %s, path = %s }" % (lua_string(name), lua_string(os.path.join(MEDIA, clip)))
                            for name, clip in timelines)
        script = (template.replace("[[__CC_PROJECT_NAME__]]", lua_string(project))
                  .replace("__CC_TIMELINES__", "{ " + entries + " }"))
        with open(dest, "w", encoding="utf-8", newline="\n") as f:
            f.write(script)
        print("installed", dest)

        # Companion: clears CaptionCentre's captions from the same project's open timeline.
        clear_dest = os.path.join(UTILITY, "CaptionCentre Test - Clear Captions.lua")
        clear = open(os.path.join(HERE, "clear_captions.lua"), encoding="utf-8").read()
        with open(clear_dest, "w", encoding="utf-8", newline="\n") as f:
            f.write(clear.replace("[[__CC_PROJECT_NAME__]]", lua_string(project)))
        print("installed", clear_dest)

        # One-off diagnostic for questions B and C (see probe_bc.lua).
        if not PROBE_LOG.isascii():
            sys.exit("the log path is not ASCII, which Resolve's script engine may mangle: " + PROBE_LOG)
        style = open(CAPTION_STYLE, encoding="utf-8").read()
        tool_name = re.search(r'^local CC_TOOL = "([^"]+)"', style, re.M).group(1)
        probe = open(os.path.join(HERE, "probe_bc.lua"), encoding="utf-8").read()
        for key, value in (("__CC_PROJECT_NAME__", project), ("__CC_TOOL_NAME__", tool_name),
                           ("__CC_LOG_PATH__", PROBE_LOG)):
            placeholder = "[[" + key + "]]"
            if probe.count(placeholder) != 1:
                sys.exit("probe_bc.lua should hold " + placeholder + " exactly once")
            probe = probe.replace(placeholder, lua_string(value))
        os.makedirs(APP_DATA, exist_ok=True)
        if os.path.exists(PROBE_LOG):
            os.remove(PROBE_LOG)  # so an old log is never mistaken for a new run
        probe_dest = os.path.join(UTILITY, PROBE_NAME)
        with open(probe_dest, "w", encoding="utf-8", newline="\n") as f:
            f.write(probe)
        print("installed", probe_dest, "(log:", PROBE_LOG + ")")


if __name__ == "__main__":
    main()
