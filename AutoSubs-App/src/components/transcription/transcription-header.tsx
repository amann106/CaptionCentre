import * as React from "react";
import { PanelRight } from "lucide-react";
import { useTranslation } from "react-i18next";
import { platform } from "@tauri-apps/plugin-os";
import { Button } from "@/components/ui/button";
import {
  Tooltip,
  TooltipContent,
  TooltipTrigger,
} from "@/components/ui/tooltip";
import { IntegrationStatus } from "@/components/layout/integration-status";
import { SettingsDropdown } from "./settings-dropdown";

interface TranscriptionHeaderProps {
  onViewSubtitles?: () => void;
  isSubtitleViewerOpen?: boolean;
}

export function TranscriptionHeader({
  onViewSubtitles,
  isSubtitleViewerOpen = false,
}: TranscriptionHeaderProps) {
  const { t } = useTranslation();
  const [isMacOs, setIsMacOs] = React.useState(true);

  React.useEffect(() => {
    try {
      setIsMacOs(platform() === "macos");
    } catch {
      setIsMacOs(true);
    }
  }, []);

  return (
    <>
      <div
        className={`flex h-12 shrink-0 items-center justify-between gap-3 border-b mb-2 pr-2 ${isMacOs ? "pl-20" : "pl-4"}`}
        data-tauri-drag-region={isMacOs ? true : undefined}
      >
        <div
          className={`min-w-0 ${isMacOs ? "ml-1" : ""}`}
          data-tauri-drag-region={isMacOs ? "false" : undefined}
        >
          <IntegrationStatus />
        </div>
        <div
          className="flex shrink-0 items-center"
          data-tauri-drag-region={isMacOs ? "false" : undefined}
        >
          <SettingsDropdown />
          {onViewSubtitles && !isSubtitleViewerOpen && (
            <Tooltip>
              <TooltipTrigger asChild>
                <Button
                  type="button"
                  variant="ghost"
                  size="icon"
                  aria-label={t("completion.viewSubtitles", "View Subtitles")}
                  onClick={onViewSubtitles}
                >
                  <PanelRight />
                </Button>
              </TooltipTrigger>
              <TooltipContent side="bottom">
                {t("completion.viewSubtitles", "View Subtitles")}
              </TooltipContent>
            </Tooltip>
          )}
        </div>
      </div>
    </>
  );
}
