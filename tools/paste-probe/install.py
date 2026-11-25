"""Install or remove the paste probe in Resolve's Scripts menu.

    python -I tools/paste-probe/install.py          # install
    python -I tools/paste-probe/install.py remove   # uninstall

Adds Workspace > Scripts > CaptionCentre Test - Paste Probe. The probe tries each
way of pasting the caption macro into a Fusion title (see paste_probe.lua) and
writes its results to %LOCALAPPDATA%\\com.captioncentre.app\\paste-probe.log.
"""
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
MACRO_PATH = os.path.join(REPO, "Resolve-Integration", "autosubs-macro.setting")
CAPTION_STYLE = os.path.join(REPO, "AutoSubs-App", "src-tauri", "resources", "modules", "caption_style.lua")
UTILITY = os.path.join(os.environ["APPDATA"], "Blackmagic Design", "DaVinci Resolve",
                       "Support", "Fusion", "Scripts", "Utility")
APP_DATA = os.path.join(os.environ["LOCALAPPDATA"], "com.captioncentre.app")
LOG_PATH = os.path.join(APP_DATA, "paste-probe.log")
SCRIPT_NAME = "CaptionCentre Test - Paste Probe.lua"


def lua_long_string(text):
    """A Lua long string holding text verbatim (same rule as build-caption-template.mjs)."""
    level = 0
    while ("]" + "=" * level + "]") in text:
        level += 1
    eq = "=" * level
    prefix = "\n" if text.startswith(("\n", "\r")) else ""
    return "[" + eq + "[" + prefix + text + "]" + eq + "]"


def main():
    dest = os.path.join(UTILITY, SCRIPT_NAME)
    if len(sys.argv) > 1 and sys.argv[1] == "remove":
        if os.path.exists(dest):
            os.remove(dest)
            print("removed", dest)
        return

    if not LOG_PATH.isascii():
        sys.exit("the log path is not ASCII, which Resolve's script engine may mangle: " + LOG_PATH)
    style = open(CAPTION_STYLE, encoding="utf-8").read()
    tool_name = re.search(r'^local CC_TOOL = "([^"]+)"', style, re.M).group(1)
    # Read as the build script does (Node reads the file as UTF-8 text).
    with open(MACRO_PATH, encoding="utf-8", newline="") as f:
        macro = f.read()

    script = open(os.path.join(HERE, "paste_probe.lua"), encoding="utf-8").read()
    values = {"__CC_MACRO__": macro, "__CC_LOG_PATH__": LOG_PATH, "__CC_TOOL_NAME__": tool_name}
    for key, value in values.items():
        placeholder = "[[" + key + "]]"
        if script.count(placeholder) != 1:
            sys.exit("paste_probe.lua should hold " + placeholder + " exactly once")
        script = script.replace(placeholder, lua_long_string(value))

    os.makedirs(APP_DATA, exist_ok=True)
    if os.path.exists(LOG_PATH):
        os.remove(LOG_PATH)  # so an old log is never mistaken for a new run
    with open(dest, "w", encoding="utf-8", newline="\n") as f:
        f.write(script)
    print("installed", dest)
    print("log will be written to", LOG_PATH)


if __name__ == "__main__":
    main()
