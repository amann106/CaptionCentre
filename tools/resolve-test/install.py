"""Install or remove the CaptionCentre test helpers in Resolve's Scripts menu.

    python -I tools/resolve-test/install.py          # install
    python -I tools/resolve-test/install.py remove   # uninstall

Adds two entries under Workspace > Scripts:
  CaptionCentre Test - Template Build Project   empty project for the
                                                caption-template rebuild
  CaptionCentre Test - Test Project             project with the test-media
                                                clips on their own timelines
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
MEDIA = os.path.join(REPO, "test-media")
UTILITY = os.path.join(os.environ["APPDATA"], "Blackmagic Design", "DaVinci Resolve",
                       "Support", "Fusion", "Scripts", "Utility")

SCRIPTS = {
    "CaptionCentre Test - Template Build Project.lua": ("CaptionCentre Template Build", []),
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
    for file_name, (project, timelines) in SCRIPTS.items():
        dest = os.path.join(UTILITY, file_name)
        if remove:
            if os.path.exists(dest):
                os.remove(dest)
                print("removed", dest)
            continue
        entries = ", ".join("{ name = %s, path = %s }" % (lua_string(name), lua_string(os.path.join(MEDIA, clip)))
                            for name, clip in timelines)
        script = (template.replace("[[__CC_PROJECT_NAME__]]", lua_string(project))
                  .replace("__CC_TIMELINES__", "{ " + entries + " }"))
        with open(dest, "w", encoding="utf-8", newline="\n") as f:
            f.write(script)
        print("installed", dest)


if __name__ == "__main__":
    main()
