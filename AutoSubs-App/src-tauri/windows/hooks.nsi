; CaptionCentre installer hooks. Everything here is named CaptionCentre: the
; installer never touches official AutoSubs files, registry values or folders.

!macro NSIS_HOOK_PREINSTALL
  ; Stop the Open from Resolve watcher (resolve_launcher.rs) before the
  ; "CaptionCentre is running" check, which would otherwise ask the user to
  ; close an app they never see.
  IfFileExists "$INSTDIR\${MAINBINARYNAME}.exe" 0 +2
    ExecWait '"$INSTDIR\${MAINBINARYNAME}.exe" --stop-resolve-watcher' $0
!macroend

!macro NSIS_HOOK_PREUNINSTALL
  IfFileExists "$INSTDIR\${MAINBINARYNAME}.exe" 0 +2
    ExecWait '"$INSTDIR\${MAINBINARYNAME}.exe" --stop-resolve-watcher' $0
  ; Updates run the old uninstaller with /UPDATE; keep the login entry and the
  ; Resolve script then — the new version's postinstall rewrites both.
  ${If} $UpdateMode <> 1
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "CaptionCentre"
    Delete "$APPDATA\Blackmagic Design\DaVinci Resolve\Support\Fusion\Scripts\Utility\CaptionCentre.lua"
  ${EndIf}
!macroend

!macro NSIS_HOOK_POSTINSTALL
  ; Write the Resolve launcher (Scripts > CaptionCentre) now so it exists
  ; before the app first runs; the headless flag reuses the app's own install
  ; path, including ANSI/8.3 path handling. The app also does this on startup
  ; (resolve_scripts.rs), so a failure here is recoverable — don't check $0.
  ; It also adds and starts the Open from Resolve watcher, so the script opens
  ; the app right away.
  ExecWait '"$INSTDIR\${MAINBINARYNAME}.exe" --install-resolve-scripts' $0
!macroend
