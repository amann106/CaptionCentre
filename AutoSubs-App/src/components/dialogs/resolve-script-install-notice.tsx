import * as React from "react";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { useTranslation } from "react-i18next";
import { AlertCircle, RotateCw, X } from "lucide-react";

import { Button } from "@/components/ui/button";

/** Matches `ScriptInstallStatus` in src-tauri/src/resolve_scripts.rs. */
interface ScriptInstallStatus {
  state: "notRun" | "waitingForResolve" | "installed" | "failed";
  error: string | null;
  scriptsFolder: string | null;
}

/** Matches `SCRIPT_INSTALL_STATUS_EVENT` in resolve_scripts.rs. */
const SCRIPT_INSTALL_STATUS_EVENT = "resolve-script-install-status";

/**
 * Tells the user when CaptionCentre could not write its script
 * (Workspace > Scripts > CaptionCentre) into DaVinci Resolve's Scripts folder
 * at startup. Without it the app cannot talk to Resolve, and before this
 * notice the failure only reached the log.
 *
 * Shown only for a real failure: not when Resolve is not installed (or has
 * never been opened), not when the install worked. Dismissible; "Try again"
 * reruns the install.
 */
export function ResolveScriptInstallNotice() {
  const { t } = useTranslation();
  const [status, setStatus] = React.useState<ScriptInstallStatus | null>(null);
  const [dismissed, setDismissed] = React.useState(false);
  const [retrying, setRetrying] = React.useState(false);

  // Listen first, then ask for the last result, so an install that finishes
  // in between is not missed.
  React.useEffect(() => {
    let disposed = false;
    let unlisten: (() => void) | undefined;

    (async () => {
      try {
        const off = await listen<ScriptInstallStatus>(SCRIPT_INSTALL_STATUS_EVENT, (event) => {
          setStatus(event.payload);
          if (event.payload.state === "failed") setDismissed(false);
        });
        if (disposed) {
          off();
          return;
        }
        unlisten = off;
      } catch (err) {
        console.error("[ResolveScriptInstallNotice] could not listen for install results:", err);
      }
      try {
        const current = await invoke<ScriptInstallStatus>("resolve_script_install_status");
        if (!disposed) setStatus((prev) => prev ?? current);
      } catch (err) {
        console.error("[ResolveScriptInstallNotice] could not read the install result:", err);
      }
    })();

    return () => {
      disposed = true;
      unlisten?.();
    };
  }, []);

  const retry = async () => {
    setRetrying(true);
    try {
      setStatus(await invoke<ScriptInstallStatus>("retry_resolve_script_install"));
    } catch (err) {
      console.error("[ResolveScriptInstallNotice] retry failed:", err);
    } finally {
      setRetrying(false);
    }
  };

  if (!status || status.state !== "failed" || dismissed) return null;

  return (
    <div
      role="alert"
      className="fixed bottom-4 left-4 z-40 w-96 max-w-[calc(100vw-2rem)] rounded-xl border border-destructive/50 bg-background p-4 shadow-lg"
    >
      <div className="flex items-start gap-3">
        <AlertCircle className="mt-0.5 size-4 shrink-0 text-destructive" />
        <div className="min-w-0 flex-1 space-y-2 text-xs">
          <p className="text-sm font-medium">{t("resolveScriptInstall.title")}</p>
          <p className="text-muted-foreground">{t("resolveScriptInstall.body")}</p>
          {status.error && (
            <p className="break-words">
              <span className="font-medium">{t("resolveScriptInstall.reason")}</span>{" "}
              <span className="text-muted-foreground">{status.error}</span>
            </p>
          )}
          <div>
            <p className="font-medium">{t("resolveScriptInstall.whatToTry")}</p>
            <ul className="mt-1 list-disc space-y-1 pl-4 text-muted-foreground">
              <li>{t("resolveScriptInstall.tryAntivirus")}</li>
              <li>
                {t("resolveScriptInstall.tryPermissions")}
                {status.scriptsFolder && (
                  <code className="mt-1 block select-all break-all rounded bg-muted px-1.5 py-1 font-mono text-[11px] text-foreground">
                    {status.scriptsFolder}
                  </code>
                )}
              </li>
              <li>{t("resolveScriptInstall.tryRestart")}</li>
            </ul>
          </div>
        </div>
        <Button
          variant="ghost"
          size="icon"
          className="-mr-2 -mt-2 size-7 shrink-0"
          onClick={() => setDismissed(true)}
          aria-label={t("resolveScriptInstall.dismiss")}
        >
          <X className="size-4" />
        </Button>
      </div>
      <div className="mt-3 flex justify-end gap-2">
        <Button variant="ghost" size="sm" onClick={() => setDismissed(true)}>
          {t("resolveScriptInstall.dismiss")}
        </Button>
        <Button size="sm" onClick={() => void retry()} disabled={retrying}>
          <RotateCw className={`mr-1.5 size-3.5 ${retrying ? "animate-spin" : ""}`} />
          {retrying ? t("resolveScriptInstall.retrying") : t("resolveScriptInstall.retry")}
        </Button>
      </div>
    </div>
  );
}
