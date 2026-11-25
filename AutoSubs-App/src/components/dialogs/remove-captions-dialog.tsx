import { useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import {
  AlertDialog,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Button } from "@/components/ui/button";
import { Checkbox } from "@/components/ui/checkbox";
import { Label } from "@/components/ui/label";
import type { CaptionMode, TimelineCaptions } from "@/api/resolve-api";

interface RemoveCaptionsDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  captions: TimelineCaptions | null;
  /** Called with the user's choice; closing or cancelling never calls it. */
  onChoose: (mode: Exclude<CaptionMode, null>) => void;
}

/**
 * Asked on every Send to Timeline when the current timeline already holds
 * captions (FindTimelineCaptions in autosubs_core.lua). Send with "Remove
 * existing captions" ticked chooses "remove": those caption clips, and any
 * track that leaves empty, are deleted before the new ones are added. Send
 * with the box unticked (the default each time the dialog opens) chooses
 * "keep": the old captions stay and the new ones go on the lowest free video
 * track. Only caption clips are ever removed, never video.
 */
export function RemoveCaptionsDialog({
  open,
  onOpenChange,
  captions,
  onChoose,
}: RemoveCaptionsDialogProps) {
  const { t } = useTranslation();
  const [removeExisting, setRemoveExisting] = useState(false);

  // Unticked every time the pop-up opens.
  useEffect(() => {
    if (open) setRemoveExisting(false);
  }, [open]);

  if (!captions) return null;

  const parts = captions.tracks.map((track) =>
    t("captions.removePrevious.trackCount", {
      track: track.name,
      count: track.count,
    }),
  );
  const trackList = parts.join(", ");

  const choose = (mode: Exclude<CaptionMode, null>) => {
    onChoose(mode);
    onOpenChange(false);
  };

  return (
    <AlertDialog open={open} onOpenChange={onOpenChange}>
      <AlertDialogContent className="max-w-md">
        <AlertDialogHeader>
          <AlertDialogTitle>{t("captions.removePrevious.title")}</AlertDialogTitle>
          <AlertDialogDescription asChild>
            <div className="space-y-2">
              <p>{t("captions.removePrevious.body", { tracks: trackList })}</p>
            </div>
          </AlertDialogDescription>
        </AlertDialogHeader>
        <div className="flex items-center gap-2">
          <Checkbox
            id="remove-existing-captions"
            checked={removeExisting}
            onCheckedChange={(checked) => setRemoveExisting(checked === true)}
          />
          <Label htmlFor="remove-existing-captions" className="cursor-pointer">
            {t("captions.removePrevious.checkbox")}
          </Label>
        </div>
        <AlertDialogFooter className="gap-2 sm:flex-wrap">
          <AlertDialogCancel>{t("common.cancel")}</AlertDialogCancel>
          <Button onClick={() => choose(removeExisting ? "remove" : "keep")}>
            {t("captions.removePrevious.send")}
          </Button>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>
  );
}
