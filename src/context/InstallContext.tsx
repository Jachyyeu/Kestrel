import {
  createContext,
  useCallback,
  useContext,
  useMemo,
  useState,
  type ReactNode,
} from "react";

/**
 * The installer's software bundle options.
 * These map to curated package lists that will be selected on the backend
 * once the Rust bindings are wired in.
 */
export type SoftwarePack = "free" | "gaming" | "creativity" | "privacy";

/**
 * How the user wants to place Linux relative to their existing Windows install.
 */
export type InstallType = "alongside" | "replace";

/**
 * Core payload describing every choice the user makes during the wizard.
 * All fields start as `null` / empty and are populated as the user advances.
 */
export interface InstallState {
  /** Installation mode chosen on the first screen. */
  installType: InstallType | null;
  /** Curated software bundle chosen later in the wizard. */
  softwarePack: SoftwarePack | null;
  /** Target user account for the new Linux installation. */
  credentials: {
    username: string;
    password: string;
  };
  /** Normalized 0-100 slider value that will drive partition sizing logic. */
  partitionSize: number;
}

interface InstallContextValue {
  /** Live snapshot of the user's choices. */
  state: InstallState;
  /** Replace the entire state (useful for resets or hydration). */
  setState: React.Dispatch<React.SetStateAction<InstallState>>;
  /** Convenience setter for the install mode from View 1. */
  setInstallType: (type: InstallType) => void;
  /** Convenience setter for the software pack. */
  setSoftwarePack: (pack: SoftwarePack) => void;
  /** Update credential fields individually without wiping the rest. */
  setCredentials: (credentials: Partial<InstallState["credentials"]>) => void;
  /** Update the partition slider value. */
  setPartitionSize: (size: number) => void;
  /** Reset the wizard to its initial blank state. */
  reset: () => void;
}

const defaultState: InstallState = {
  installType: null,
  softwarePack: null,
  credentials: {
    username: "",
    password: "",
  },
  partitionSize: 50,
};

/**
 * React Context that carries the install wizard's global state.
 *
 * This keeps every view decoupled: screens read `state` and call the small
 * setter helpers below instead of threading props through the routing shell.
 * The Rust Tauri commands will receive the final `InstallState` payload.
 */
const InstallContext = createContext<InstallContextValue | undefined>(undefined);

interface InstallProviderProps {
  children: ReactNode;
}

export function InstallProvider({ children }: InstallProviderProps) {
  const [state, setState] = useState<InstallState>(defaultState);

  const setInstallType = useCallback((installType: InstallType) => {
    setState((prev) => ({ ...prev, installType }));
  }, []);

  const setSoftwarePack = useCallback((softwarePack: SoftwarePack) => {
    setState((prev) => ({ ...prev, softwarePack }));
  }, []);

  const setCredentials = useCallback(
    (credentials: Partial<InstallState["credentials"]>) => {
      setState((prev) => ({
        ...prev,
        credentials: { ...prev.credentials, ...credentials },
      }));
    },
    [],
  );

  const setPartitionSize = useCallback((partitionSize: number) => {
    setState((prev) => ({ ...prev, partitionSize }));
  }, []);

  const reset = useCallback(() => {
    setState(defaultState);
  }, []);

  const value = useMemo(
    () => ({
      state,
      setState,
      setInstallType,
      setSoftwarePack,
      setCredentials,
      setPartitionSize,
      reset,
    }),
    [state, setInstallType, setSoftwarePack, setCredentials, setPartitionSize, reset],
  );

  return (
    <InstallContext.Provider value={value}>{children}</InstallContext.Provider>
  );
}

/**
 * Hook to consume the install state from any component inside the wizard.
 * Throws if used outside of `<InstallProvider>` so mistakes surface early.
 */
export function useInstall() {
  const context = useContext(InstallContext);
  if (context === undefined) {
    throw new Error("useInstall must be used within an <InstallProvider>");
  }
  return context;
}
