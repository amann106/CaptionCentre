"""Install or remove the CaptionCentre test helpers in Resolve's Scripts menu.

    python -I tools/resolve-test/install.py          # install
    python -I tools/resolve-test/install.py remove   # uninstall

Adds Workspace > Scripts > CaptionCentre Test - Test Project, which opens a
project with the test-media clips on their own timelines, and
CaptionCentre Test - Clear Captions, which removes CaptionCentre's captions
(and the empty tracks they leave) from that project's open timeline. (The caption
template build script opens its own "CaptionCentre Template Build" project.)
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
MEDIA = os.path.join(REPO, "test-media")
UTILITY = os.path.join(os.environ["APPDATA"], "Blackmagic Design", "DaVinci Resolve",
                       "Support", "Fusion", "Scripts", "Utility")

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
            for path in (dest, os.path.join(UTILITY, "CaptionCentre Test - Clear Captions.lua")):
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


if __name__ == "__main__":
    main()
