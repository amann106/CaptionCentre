import * as React from "react";
import { useTranslation } from "react-i18next";

import { useSettingsStore } from "@/stores/settings-store";
import { useResolve } from "@/contexts/ResolveContext";
import { initI18n, normalizeUiLanguage } from "@/i18n";
import { Button } from "@/components/ui/button";
import {
  models,
  getFirstRecommendedModelForLanguage,
  modelSupportsLanguage,
  DEFAULT_MODEL_INDEX,
} from "@/lib/models";
import { languages, uiLanguages } from "@/lib/languages";
import {
  Command,
  CommandEmpty,
  CommandGroup,
  CommandInput,
  CommandItem,
  CommandList,
} from "@/components/ui/command";
import {
  Popover,
  PopoverContent,
  PopoverTrigger,
} from "@/components/ui/popover";
import { Globe, Check, MoveRight } from "lucide-react";
import { cn } from "@/lib/utils";

export function GettingStartedOverlay() {
  const uiLanguage = useSettingsStore((s) => s.uiLanguage);
  const onboardingCompleted = useSettingsStore((s) => s.onboardingCompleted);
  const updateSetting = useSettingsStore((s) => s.updateSetting);
  const isHydrated = useSettingsStore((s) => s.isHydrated);
  const { t } = useTranslation();
  const { timelineInfo: resolveTimeline } = useResolve();

  const isResolveConnected = resolveTimeline.timelineId !== "";
  const shouldShow = isHydrated && !onboardingCompleted;

  const [selection, setSelection] = React.useState<string>(() => {
    return normalizeUiLanguage(uiLanguage);
  });
  const [open, setOpen] = React.useState(false);

  React.useEffect(() => {
    if (shouldShow) {
      setSelection(normalizeUiLanguage(uiLanguage));
    }
  }, [shouldShow, uiLanguage]);

  const handleLanguageSelect = (value: string) => {
    setSelection(value);
    setOpen(false);

    // Update UI language immediately if the selected language has a UI translation
    const normalizedUi = normalizeUiLanguage(value);
    const hasUiTranslation = uiLanguages.some(
      (lang) => lang.value === value.toLowerCase()
    );

    if (hasUiTranslation) {
      updateSetting("uiLanguage", normalizedUi);
      initI18n(normalizedUi);
    }
  };

  const handleContinue = () => {
    const normalizedUi = normalizeUiLanguage(selection);
    const hasUiTranslation = uiLanguages.some(
      (lang) => lang.value === selection.toLowerCase()
    );

    if (hasUiTranslation) {
      updateSetting("uiLanguage", normalizedUi);
      initI18n(normalizedUi);
    }

    updateSetting("language", selection);

    // Start on the default model (multilingual Whisper Large Turbo). Only if
    // it can't transcribe the chosen language, fall back to the first
    // recommended model that can.
    if (modelSupportsLanguage(models[DEFAULT_MODEL_INDEX], selection)) {
      updateSetting("model", DEFAULT_MODEL_INDEX);
    } else {
      const recommendedModel = getFirstRecommendedModelForLanguage(selection);
      const modelIndex = recommendedModel
        ? models.findIndex((m) => m.value === recommendedModel.value)
        : -1;
      if (modelIndex !== -1) {
        updateSetting("model", modelIndex);
      }
    }

    // FirstRunModelDownload picks this up and downloads the selected model.
    updateSetting("firstRunDownloadPending", true);
    updateSetting("onboardingCompleted", true);
  };

  if (!shouldShow) return null;

  return (
    <div className="fixed inset-0 top-9 z-50 flex items-center justify-center bg-black/60 backdrop-blur-sm">
      <div
        className={cn(
          "mx-4 grid w-full max-w-md gap-5 border bg-background p-8 shadow-xl",
          "sm:rounded-xl"
        )}
      >
        <div className="flex flex-col items-center gap-4 text-center">
          <div className="flex size-16 items-center justify-center rounded-full bg-purple-100 dark:bg-purple-900/30">
            <Globe className="size-8 text-purple-600 dark:text-purple-400" />
          </div>
          <div className="space-y-2">
            <h2 className="text-xl font-semibold tracking-tight">
              {t("gettingStarted.title")}
            </h2>
            <p className="text-sm text-muted-foreground">
              {t("gettingStarted.description")}
            </p>
          </div>
        </div>

        {!isResolveConnected && (
          <div className="flex items-start rounded-lg border text-amber-800 dark:text-amber-200 border-amber-200 bg-amber-50 p-3 text-sm dark:border-amber-800 dark:bg-amber-950/30">
            <p className="space-y-0.5">
              <div>{t("gettingStarted.resolveNote.openResolve")}</div>
              <div className="flex items-center justify-center gap-2">
                <b>{t("gettingStarted.resolveNote.workspace")}</b>
                <MoveRight className="size-3" />
                <b>{t("gettingStarted.resolveNote.scripts")}</b>
                <MoveRight className="size-3" />
                <b>{t("gettingStarted.resolveNote.captioncentre")}</b>
              </div>
            </p>
          </div>
        )}

        <div className="space-y-4">
          <Popover open={open} onOpenChange={setOpen}>
            <PopoverTrigger asChild>
              <Button
                variant="outline"
                size="lg"
                aria-haspopup="listbox"
                aria-expanded={open}
                className="w-full justify-between px-4"
              >
                {selection
                  ? languages.find((opt) => opt.value === selection)?.label
                  : t("gettingStarted.selectLanguage")}
                <Globe className="ml-2 size-4 shrink-0 opacity-50" />
              </Button>
            </PopoverTrigger>
            <PopoverContent className="w-[--radix-popover-trigger-width] p-0" align="start">
              <Command>
                <CommandInput placeholder={t("gettingStarted.searchLanguage")} />
                <CommandList>
                  <CommandEmpty>{t("gettingStarted.noLanguageFound")}</CommandEmpty>
                  <CommandGroup>
                    {languages.map((opt) => (
                      <CommandItem
                        key={opt.value}
                        value={`${opt.label} ${opt.value}`}
                        onSelect={() => handleLanguageSelect(opt.value)}
                      >
                        <Check
                          className={cn(
                            "mr-2 size-4",
                            selection === opt.value ? "opacity-100" : "opacity-0"
                          )}
                        />
                        {opt.label}
                      </CommandItem>
                    ))}
                  </CommandGroup>
                </CommandList>
              </Command>
            </PopoverContent>
          </Popover>

          <Button onClick={handleContinue} className="w-full">
            {t("gettingStarted.continue")}
          </Button>
        </div>
      </div>
    </div>
  );
}
