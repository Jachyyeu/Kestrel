import { useState } from "react";
import { useNavigate } from "react-router-dom";
import { invoke } from "@tauri-apps/api/core";
import { useInstall } from "../context/InstallContext";

/**
 * View 4: Disk allocation.
 *
 * A single HTML range slider lets the user pick what percentage of the disk
 * should be allocated to Linux. The value is stored in InstallContext.
 *
 * The "Start Pre-Flight Checks" button invokes the Rust `run_preflight_checks`
 * command, passing the full InstallState payload. Rust writes the config to a
 * temporary JSON file on success or returns an error string on failure.
 */
export default function PartitionView() {
  const { state, setPartitionSize } = useInstall();
  const navigate = useNavigate();
  const [isChecking, setIsChecking] = useState(false);
  const [error, setError] = useState<string | null>(null);

  /**
   * Hand the complete wizard payload to the Rust backend.
   *
   * The backend will verify free space, gather system specs, check BitLocker
   * and Secure Boot, then write `install-config.json` to the temp directory.
   */
  async function handleStartChecks() {
    setIsChecking(true);
    setError(null);

    try {
      await invoke("run_preflight_checks", { payload: state });
      // Pre-flight passed and the install payload is saved. Move on to the
      // payload download, then the disk-shrink / checkout orchestration.
      navigate("/download");
    } catch (err) {
      // Tauri returns command errors as strings (or objects in some runtimes).
      setError(String(err));
    } finally {
      setIsChecking(false);
    }
  }

  return (
    <div className="flex h-full flex-col px-12 py-10">
      {/* Header */}
      <div className="mb-8">
        <h1 className="text-2xl font-light text-zinc-100">
          Allocate disk space
        </h1>
        <p className="mt-1 text-sm text-zinc-400">
          Drag the slider to choose how much space Linux receives.
        </p>
      </div>

      {/* Slider stage */}
      <div className="flex flex-1 flex-col items-center justify-center">
        <div className="w-full max-w-md">
          <div className="mb-6 flex justify-between text-sm text-zinc-400">
            <span>Linux: {state.partitionSize}%</span>
            <span>Windows: {100 - state.partitionSize}%</span>
          </div>

          <input
            type="range"
            min={0}
            max={100}
            value={state.partitionSize}
            onChange={(e) => setPartitionSize(Number(e.target.value))}
            className="kestrel-slider w-full"
          />
        </div>
      </div>

      {/* Error banner */}
      {error && (
        <div className="mb-4 rounded-lg border border-red-900/50 bg-red-950/30 px-4 py-3 text-sm text-red-200">
          {error}
        </div>
      )}

      {/* Primary action */}
      <div className="mt-auto">
        <button
          type="button"
          onClick={handleStartChecks}
          disabled={isChecking}
          className="flex w-full items-center justify-center rounded-lg bg-zinc-100 py-3 text-sm font-medium text-zinc-950 transition hover:bg-white disabled:cursor-wait disabled:bg-zinc-700 disabled:text-zinc-400"
        >
          {isChecking ? "Running checks…" : "Start Pre-Flight Checks"}
        </button>
      </div>
    </div>
  );
}
