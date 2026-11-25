import React, { createContext, useContext } from 'react';
import { invoke } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import { useSettingsStore } from '@/stores/settings-store';

export type Integration = "davinci" | "standalone";

interface IntegrationContextType {
  selectedIntegration: Integration;
  setSelectedIntegration: (integration: Integration) => void;
}

const IntegrationContext = createContext<IntegrationContextType | null>(null);

/**
 * Emitted by the Rust side (resolve_launcher.rs) when the user runs
 * Workspace > Scripts > CaptionCentre in Resolve, which opens the app or
 * brings it forward. Matches `RESOLVE_LAUNCH_EVENT`.
 */
const RESOLVE_LAUNCH_EVENT = "resolve-launch";

export function IntegrationProvider({ children }: { children: React.ReactNode }) {
  const selectedIntegration = useSettingsStore((s) => s.preferredEditorIntegration);
  const isHydrated = useSettingsStore((s) => s.isHydrated);
  const updateSetting = useSettingsStore((s) => s.updateSetting);
  const setSelectedIntegration = React.useCallback((integration: Integration) => {
    updateSetting("preferredEditorIntegration", integration);
    // Standalone has no timeline to pull audio from; pin file mode on entry.
    // Deliberately not restored when switching away.
    if (integration === "standalone") {
      updateSetting("audioInputMode", "file");
    }
  }, [updateSetting]);

  // Opened or brought forward from Resolve: the user wants to work on the
  // Resolve timeline, whatever mode was remembered from last time. A direct
  // launch (no fresh launch request) leaves the remembered mode alone.
  //
  // Waits for the settings to load, or the stored values would overwrite the
  // switch. The listener is registered before asking Rust, and Rust keeps the
  // request pending until it is taken, so a request seen before the frontend
  // was ready is still applied.
  React.useEffect(() => {
    if (!isHydrated) return;
    let disposed = false;
    let unlisten: (() => void) | undefined;

    const applyIfLaunchedFromResolve = async () => {
      try {
        const launched = await invoke<boolean>("take_resolve_launch");
        // Applied even if this effect was just disposed: the request is
        // already taken, and the settings store outlives the component.
        if (!launched) return;
        updateSetting("preferredEditorIntegration", "davinci");
        updateSetting("audioInputMode", "timeline");
      } catch (err) {
        console.error("[IntegrationContext] could not check the Resolve launch request:", err);
      }
    };

    (async () => {
      try {
        const off = await listen(RESOLVE_LAUNCH_EVENT, () => {
          void applyIfLaunchedFromResolve();
        });
        if (disposed) {
          off();
          return;
        }
        unlisten = off;
      } catch (err) {
        console.error("[IntegrationContext] could not listen for Resolve launches:", err);
      }
      await applyIfLaunchedFromResolve();
    })();

    return () => {
      disposed = true;
      unlisten?.();
    };
  }, [isHydrated, updateSetting]);

  return (
    <IntegrationContext.Provider value={{ selectedIntegration, setSelectedIntegration }}>
      {children}
    </IntegrationContext.Provider>
  );
}

export const useIntegration = () => {
  const context = useContext(IntegrationContext);
  if (!context) {
    throw new Error('useIntegration must be used within an IntegrationProvider');
  }
  return context;
};
