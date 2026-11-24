import * as React from "react";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { useTranslation } from "react-i18next";
import { useShallow } from "zustand/react/shallow";
import { AlertCircle, CheckCircle2, Download, RotateCw } from "lucide-react";

import { useSettingsStore } from "@/stores/settings-store";
import { useModels } from "@/contexts/ModelsContext";
import { models, DEFAULT_MODEL_INDEX } from "@/lib/models";
import { Button } from "@/components/ui/button";
import { Progress } from "@/components/ui/progress";
import type { EnsureModelsRequest, EnsureModelsResponse } from "@/types";

type Status = "idle" | "downloading" | "failed" | "done";

interface LabeledProgressEvent {
  progress: number;
  type?: string;
  label?: string;
}

/** How long the "ready" card stays up before it hides itself. */
const DONE_VISIBLE_MS = 5000;

/**
 * Downloads the selected transcription model once onboarding is finished, so
 * the first transcription doesn't stall on a 1.6 GB download.
 *
 * Driven by the persisted `firstRunDownloadPending` flag rather than by the
 * overlay itself: an app closed mid-download resumes on the next launch. Uses
 * the same `ensure_models` command a transcription uses, which also fetches
 * the voice-activity model; a transcription started meanwhile waits for this
 * download instead of starting a second one. Non-blocking: a small card in the
 * corner shows progress, and a failure offers Retry (or Later, which leaves the
 * download to the first transcription as before).
 */
export function FirstRunModelDownload() {
  const { t } = useTranslation();
  const { isHydrated, onboardingCompleted, pending, modelIndex, enableVad, diarizeBackend } =
    useSettingsStore(
      useShallow((s) => ({
        isHydrated: s.isHydrated,
        onboardingCompleted: s.onboardingCompleted,
        pending: s.firstRunDownloadPending,
        modelIndex: s.model,
        enableVad: s.enableVad,
        diarizeBackend: s.diarizeBackend,
      })),
    );
  const updateSetting = useSettingsStore((s) => s.updateSetting);
  const { checkDownloadedModels } = useModels();

  const [status, setStatus] = React.useState<Status>("idle");
  const [percent, setPercent] = React.useState(0);
  const [stepLabel, setStepLabel] = React.useState("progressSteps.prepare.asr");
  const [error, setError] = React.useState<string | null>(null);
  const runningRef = React.useRef(false);

  const model = models[modelIndex] ?? models[DEFAULT_MODEL_INDEX];

  const start = React.useCallback(async () => {
    if (runningRef.current) return;
    runningRef.current = true;
    setStatus("downloading");
    setPercent(0);
    setError(null);

    let unlisten: (() => void) | undefined;
    try {
      unlisten = await listen<LabeledProgressEvent>("labeled-progress", (event) => {
        const { progress, type, label } = event.payload;
        if (type !== "Prepare" || !label?.startsWith("progressSteps.prepare.")) return;
        setStepLabel(label);
        setPercent(Math.max(0, Math.min(100, progress)));
      });
      const request: EnsureModelsRequest = {
        model: model.value,
        enableVad,
        enableDiarize: false,
        enableForcedAlignment: false,
        maxSpeakers: null,
        diarizeBackend,
      };
      await invoke<EnsureModelsResponse>("ensure_models", { request });
      updateSetting("firstRunDownloadPending", false);
      setStatus("done");
      await checkDownloadedModels();
    } catch (err) {
      console.error("First-run model download failed:", err);
      setError(err instanceof Error ? err.message : String(err));
      setStatus("failed");
    } finally {
      unlisten?.();
      runningRef.current = false;
    }
  }, [model.value, enableVad, diarizeBackend, updateSetting, checkDownloadedModels]);

  React.useEffect(() => {
    if (isHydrated && onboardingCompleted && pending && status === "idle") {
      void start();
    }
  }, [isHydrated, onboardingCompleted, pending, status, start]);

  React.useEffect(() => {
    if (status !== "done") return;
    const timer = window.setTimeout(() => setStatus("idle"), DONE_VISIBLE_MS);
    return () => window.clearTimeout(timer);
  }, [status]);

  const postpone = () => {
    updateSetting("firstRunDownloadPending", false);
    setStatus("idle");
  };

  if (status === "idle") return null;

  const modelName = t(model.label);

  return (
    <div
      role="status"
      aria-live="polite"
      className="fixed bottom-4 right-4 z-40 w-80 max-w-[calc(100vw-2rem)] rounded-xl border bg-background p-4 shadow-lg"
    >
      {status === "downloading" && (
        <div className="space-y-3">
          <div className="flex items-start gap-3">
            <Download className="mt-0.5 size-4 shrink-0 text-primary" />
            <div className="min-w-0 space-y-1">
              <p className="text-sm font-medium">
                {t("firstRunDownload.downloading", { model: modelName })}
              </p>
              <p className="text-xs text-muted-foreground">
                {t("firstRunDownload.oneTime", { size: model.size })}
              </p>
            </div>
          </div>
          <Progress value={percent} aria-label={t(stepLabel)} />
          <p className="text-xs text-muted-foreground tabular-nums">
            {t(stepLabel)} {percent}%
          </p>
        </div>
      )}

      {status === "failed" && (
        <div className="space-y-3">
          <div className="flex items-start gap-3">
            <AlertCircle className="mt-0.5 size-4 shrink-0 text-destructive" />
            <div className="min-w-0 space-y-1">
              <p className="text-sm font-medium">{t("firstRunDownload.failed")}</p>
              {error && (
                <p className="line-clamp-3 break-words text-xs text-muted-foreground" title={error}>
                  {error}
                </p>
              )}
            </div>
          </div>
          <div className="flex justify-end gap-2">
            <Button variant="ghost" size="sm" onClick={postpone}>
              {t("firstRunDownload.later")}
            </Button>
            <Button size="sm" onClick={() => void start()}>
              <RotateCw className="mr-1.5 size-3.5" />
              {t("firstRunDownload.retry")}
            </Button>
          </div>
        </div>
      )}

      {status === "done" && (
        <div className="flex items-center gap-3">
          <CheckCircle2 className="size-4 shrink-0 text-green-600 dark:text-green-400" />
          <p className="text-sm font-medium">
            {t("firstRunDownload.ready", { model: modelName })}
          </p>
        </div>
      )}
    </div>
  );
}
