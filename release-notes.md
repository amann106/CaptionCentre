# CaptionCentre 1.0.0

Free, local AI subtitles for **DaVinci Resolve 21.2 on Windows**. No cloud, no subscription, no account, and no audio leaving your PC.

CaptionCentre is based on [AutoSubs](https://github.com/tmoroney/auto-subs) by Tom Moroney, released under the MIT License.

## Download

Download **`CaptionCentre_1.0.0_x64-setup.exe`** below, under **Assets**, and run it.

New to CaptionCentre? Read the **[install and use guide](https://github.com/amann106/CaptionCentre/blob/main/docs/install-guide.md)** for step-by-step instructions.

## What's different from AutoSubs

- **Works with DaVinci Resolve 21.2**, including the free version. Resolve 21.2 restricts what scripts can do; CaptionCentre is rebuilt to work within those restrictions.
- **Windows only.** There is no macOS or Linux build.
- **DaVinci Resolve only.** There is no Premiere Pro or After Effects support. CaptionCentre also runs on its own as a standalone app for audio and video files.
- **No automatic updates.** CaptionCentre does not check for or install updates. To get a new version, download the new installer from this [Releases page](https://github.com/amann106/CaptionCentre/releases) and run it.
- **Runs alongside AutoSubs.** CaptionCentre has its own name, install folder, settings and Resolve menu entry (**Workspace > Scripts > CaptionCentre**). Installing or uninstalling CaptionCentre does not affect an existing AutoSubs install.

## Known limitations

- **Unsigned installer.** Windows SmartScreen may show "Windows protected your PC". Click **More info**, then **Run anyway**. If Windows Smart App Control is on, Windows blocks the installer completely; the [install guide](https://github.com/amann106/CaptionCentre/blob/main/docs/install-guide.md#if-windows-blocks-the-installer-completely) explains the options.
- **Graphics drivers required.** CaptionCentre needs up-to-date graphics drivers (it uses `vulkan-1.dll`, which graphics drivers install).
- **First run downloads the speech model.** Whisper Large Turbo (about 1.6 GB) downloads once on first use.
- **Run the Resolve menu entry each session.** Click **Workspace > Scripts > CaptionCentre** once each time you start Resolve, and after switching projects.
- **Other known issues** (and workarounds) are listed in **[Known issues](https://github.com/amann106/CaptionCentre/blob/main/docs/known-issues.md)**.

## Reporting problems

Open an issue at <https://github.com/amann106/CaptionCentre/issues>. In CaptionCentre's error window, click **Copy Logs & Report** and paste the copied log into the issue.
