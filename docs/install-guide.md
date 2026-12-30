# CaptionCentre: install and use guide

CaptionCentre makes subtitles from the speech in your DaVinci Resolve timeline and places the subtitles on the timeline as captions. Everything runs on your own computer. No account is needed, and no audio is sent anywhere.

This guide covers:

1. [What you need](#what-you-need)
2. [Download and install](#download-and-install)
3. [First launch](#first-launch)
4. [Making captions in Resolve](#making-captions-in-resolve)
5. [Rendering the video](#rendering-the-video)
6. [Uninstalling](#uninstalling)
7. [If something goes wrong](#if-something-goes-wrong)

---

## What you need

- **A Windows PC** (64-bit Windows 10 or Windows 11), **or a Mac** (macOS 13.4 or later). The Mac version is a beta: it has not been tested with DaVinci Resolve on a Mac yet.
- **DaVinci Resolve 21.2.** The free version is fine.
- **On Windows, up-to-date graphics drivers** from NVIDIA, AMD or Intel. CaptionCentre needs a file called `vulkan-1.dll`, which is installed together with your graphics drivers. If CaptionCentre will not start, updating the graphics drivers usually fixes the problem.
- **About 2 GB of free disk space and an internet connection** for the first run. CaptionCentre downloads its speech model once (see [First launch](#first-launch)). After that download, CaptionCentre works offline.

If you already have AutoSubs installed: CaptionCentre installs separately and does not change or remove AutoSubs. Both apps can be installed at the same time.

---

## Download and install

On a Mac, go to [Installing on a Mac](#installing-on-a-mac-beta).

### Installing on Windows

1. In your web browser, go to the CaptionCentre Releases page: <https://github.com/amann106/CaptionCentre/releases>
2. Under the newest release, click **`CaptionCentre_1.0.1_x64-setup.exe`** to download the installer.
3. Open your **Downloads** folder and double-click **`CaptionCentre_1.0.1_x64-setup.exe`**.
4. Windows may show a blue window titled **"Windows protected your PC"**. This window appears because the installer is not signed with a paid certificate. To continue:
   1. In the "Windows protected your PC" window, click **More info**.
   2. In the same window, click **Run anyway**.
5. The CaptionCentre installer opens. Follow the installer's steps and click **Install**, then **Finish**.

The installer also adds a **CaptionCentre** entry to Resolve's **Workspace > Scripts** menu. You do not need to copy any files yourself.

### If Windows blocks the installer completely

If Windows refuses to run the installer and does not offer **Run anyway**, a Windows feature called **Smart App Control** is probably blocking the installer. To check:

1. Open the **Start** menu, type **Windows Security**, and open the **Windows Security** app.
2. In the Windows Security app, click **App & browser control**.
3. On the App & browser control page, click **Smart App Control settings**.
4. Look at which option is selected: **On**, **Evaluation** or **Off**.

If Smart App Control is **On**, Windows will not run any app that is not signed, including CaptionCentre. Your options are:

- **Leave Smart App Control on** and do not install CaptionCentre.
- **Turn Smart App Control off** on the same page, then run the installer again.

Think about the second option before choosing it. Smart App Control is a security feature. On some versions of Windows, once Smart App Control is turned off, it can only be turned back on by resetting or reinstalling Windows. Recent Windows 11 updates allow Smart App Control to be turned back on from the same page, but check the Smart App Control page on your own PC before relying on that.

### Installing on a Mac (beta)

**Download the right file.** Click the Apple menu (top left of the screen) > **About This Mac**. Then, on the [Releases page](https://github.com/amann106/CaptionCentre/releases), download:

- **`CaptionCentre_1.0.1_Mac-Apple-Silicon.pkg`** if About This Mac shows **Chip: Apple M1** (or M2, M3 and so on).
- **`CaptionCentre_1.0.1_Mac-Intel.pkg`** if About This Mac shows an **Intel** processor.

**Allow the installer.** The first time, macOS blocks the installer:

1. Double-click the `.pkg` file. macOS says it can't check the file. Click **Done** (not **Move to Trash**).
2. Open the Apple menu > **System Settings** > **Privacy & Security**.
3. Scroll down to **Security**. Next to the message about CaptionCentre, click **Open Anyway**. The button is only there for about an hour after step 1.
4. Confirm with **Open Anyway** and enter your Mac password. The installer opens.
5. Follow the installer's steps. The installer puts CaptionCentre in the **Applications** folder and adds **CaptionCentre** to Resolve's **Workspace > Scripts** menu.
6. If DaVinci Resolve was open, close it and open it again.

Apple shows this warning because CaptionCentre is not registered with Apple's paid developer programme. Only do this for a file you downloaded from the CaptionCentre Releases page. Apple's own page about this: [Open a Mac app from an unknown developer](https://support.apple.com/guide/mac-help/mh40616/mac).

---

## First launch

1. Open **DaVinci Resolve 21.2**.
2. Open a project, and open a timeline in that project.
3. In Resolve's top menu bar, click **Workspace > Scripts > CaptionCentre**. The CaptionCentre window opens.
4. The first time CaptionCentre opens, a **Welcome to CaptionCentre** window appears. In the Welcome window, click **Select language**, choose the language you speak, then click **Get Started**.
5. A small card appears in the bottom right corner of the CaptionCentre window: **Downloading Whisper Large Turbo**, with the note **One-time download (1.6GB). You can keep working.**
   - The speech model downloads only once. On a slow connection the download can take a while.
   - If the download fails, the card offers **Retry** and **Later**. Clicking **Later** means the speech model downloads the first time you make subtitles instead.
   - When the download finishes, the card says **Whisper Large Turbo is ready** and then disappears.

You can also open CaptionCentre from the Windows Start menu, or the Applications folder on a Mac, to make subtitles from an audio or video file without Resolve. This guide covers the Resolve way.

---

## Making captions in Resolve

### Step 1: Connect CaptionCentre to your timeline

1. In Resolve, open the project and the timeline you want captions for.
2. In Resolve's top menu bar, click **Workspace > Scripts > CaptionCentre**.
3. The CaptionCentre window opens (or comes to the front) and switches to DaVinci Resolve mode. The mode menu at the top left of the CaptionCentre window shows the name of the timeline that is open in Resolve.

Do **Workspace > Scripts > CaptionCentre** once each time you start Resolve, and again whenever you switch to a different project.

If the mode menu at the top left of the CaptionCentre window shows **Standalone**, click the mode menu and choose **DaVinci Resolve**.

### Step 2: Choose the settings

All of these settings are on the left side of the CaptionCentre window.

1. **Source:** click **Timeline**. Below the Timeline button, open the track list and tick the audio track that holds the speech (for example, Audio 1). The track list shows how many tracks are selected, for example "1 tracks selected".
2. **Language:** click the Language button and choose the language spoken in the video. The Language button also has a **Translate** option if you want the subtitles in another language.
3. **Model:** leave **Whisper Large Turbo** selected unless you have a reason to change the model. Other models can be faster or more accurate but may need another download.
4. **Options** (optional): to label who is speaking, click the speaker button in the Options row. The speaker button shows **Off** at first. In the box that opens, turn on **Speaker Labels**, and set **Number of Speakers** if you know how many people speak.

### Step 3: Generate the subtitles

1. At the bottom of the left side of the CaptionCentre window, click **Generate**.
2. CaptionCentre shows its progress step by step (for example "Exporting audio from timeline", "Speech to text", "Formatting subtitles"). A long video can take several minutes.
3. When the work finishes, the subtitles appear in the **Subtitles** list on the right side of the CaptionCentre window.

### Step 4: Check the subtitles

1. Read through the Subtitles list on the right side of the CaptionCentre window.
2. To fix a wrong word, click the subtitle in the Subtitles list, then type the correction in the subtitle's text.
3. To change many words at once, use the search box above the Subtitles list.

### Step 5: Send the captions to the timeline

1. At the bottom of the right side of the CaptionCentre window, find the line just above the **Send to Timeline** button. That line shows where the captions will go and which caption style they will use, for example **Video 1 · Chalkboard Bold**.
2. To change the track or the style, click that line. The **Output track** and **Caption style** choices open. Pick what you want.
3. Click **Send to Timeline**.
4. Switch to the Resolve window. The captions are now on the chosen video track of your timeline.

If CaptionCentre says some captions were blocked, choose **Add to New Track** as the Output track and click **Send to Timeline** again.

---

## Rendering the video

Rendering is done in Resolve, not in CaptionCentre.

1. In Resolve, click the **Deliver** page button (the rocket icon at the bottom of the Resolve window).
2. On the Deliver page, choose a render preset or format on the left (for example **YouTube** or **H.264 Master**).
3. Choose a file name and a folder to save the video to.
4. Click **Add to Render Queue**.
5. In the Render Queue on the right side of the Deliver page, click **Render All**.

The captions are part of the video track, so the captions appear in the rendered video.

---

## Uninstalling

### On Windows

1. Open Windows **Settings** (Start menu > **Settings**).
2. In Settings, click **Apps**, then **Installed apps**.
3. Find **CaptionCentre** in the list, click the **...** button next to CaptionCentre, and click **Uninstall**.
4. The CaptionCentre uninstaller opens. The uninstaller has a checkbox called **Delete the application data**.
   - Tick **Delete the application data** to also remove your settings, saved subtitles, logs and downloaded speech models (the speech models can be several gigabytes).
   - Leave the checkbox empty to keep those files, for example if you plan to reinstall CaptionCentre.
5. Click **Uninstall**.

The uninstaller also removes the **CaptionCentre** entry from Resolve's **Workspace > Scripts** menu and stops CaptionCentre starting with Windows. Uninstalling CaptionCentre does not affect AutoSubs or DaVinci Resolve.

### On a Mac

1. Quit CaptionCentre, then drag **CaptionCentre** from the **Applications** folder to the Trash.
2. In Finder, click **Go** > **Go to Folder**, paste each of these lines in turn, and move the item it shows to the Trash:
   - `~/Library/LaunchAgents/com.captioncentre.app.resolve-launcher.plist` (starts CaptionCentre's Resolve helper when you log in)
   - `~/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility/CaptionCentre.lua` (the Resolve menu entry)
   - `~/Library/Application Support/com.captioncentre.app` (your settings, saved subtitles and logs; skip this one to keep them)

---

## If something goes wrong

### CaptionCentre shows an error window

1. In the error window, click **Copy Logs & Report**. CaptionCentre copies its log to your clipboard and opens the CaptionCentre "new issue" page on GitHub in your web browser.
2. On the GitHub page, describe what you were doing when the error happened.
3. Paste the copied log (press **Ctrl+V**, or **Command+V** on a Mac) into the issue.
4. Submit the issue.

You need a free GitHub account to submit an issue. The issues page is <https://github.com/amann106/CaptionCentre/issues>.

### Finding the log files yourself

On Windows, CaptionCentre keeps its log files in this folder (on a Mac: `~/Library/Application Support/com.captioncentre.app/logs`):

```
%LOCALAPPDATA%\com.captioncentre.app\logs\
```

To open the log folder on Windows:

1. Press **Windows key + R**. The Run box opens.
2. Paste `%LOCALAPPDATA%\com.captioncentre.app\logs` into the Run box and press **Enter**.

You can also open the log folder from inside CaptionCentre: click the **logs/** button in an error window, or click **Open Logs Folder** in CaptionCentre's Settings. Attach the newest log file to your issue at <https://github.com/amann106/CaptionCentre/issues>.

### Common problems

- **CaptionCentre does not start at all (Windows):** update your graphics drivers (see [What you need](#what-you-need)).
- **CaptionCentre is not in Resolve's Workspace > Scripts menu:** close Resolve, open CaptionCentre once from the Start menu (or the Applications folder on a Mac), then open Resolve again.
- **CaptionCentre does not show your timeline:** make sure a project and a timeline are open in Resolve, then click **Workspace > Scripts > CaptionCentre** again.
- **Words are missing from the subtitles:** in the Options row, click the **Advanced Options** button (the button with sliders, at the right end of the Options row) and turn off **Speech Detection**, then click **Generate** again.
