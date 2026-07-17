import { useEffect, useState } from "react";
import { useNavigate } from "react-router-dom";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";

/** Byte counts reported by the Rust `download_payload` command. */
interface DownloadProgress {
  downloaded: number;
  /** Total size from Content-Length, or 0 when the server does not send one. */
  total: number;
}

/** Format a byte count as GB with one decimal, e.g. "2.4 GB". */
function formatGb(bytes: number): string {
  return `${(bytes / 1_000_000_000).toFixed(1)} GB`;
}

/**
 * View 5: Payload download.
 *
 * Invokes the Rust `download_payload` command, which streams the ~4 GB Linux
 * Live ISO from the production URL into the system temp directory. Progress
 * arrives through `payload-download-progress` events; when the server sends
 * no Content-Length (`total` is 0) the bar falls back to an indeterminate
 * animation with a running byte count.
 *
 * On success the wizard advances to the checkout/shrink step; failures show
 * an error banner with a retry button.
 */
export default function DownloadView() {
  const navigate = useNavigate();
  const [progress, setProgress] = useState<DownloadProgress>({
    downloaded: 0,
    total: 0,
  });
  const [error, setError] = useState<string | null>(null);
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    let cancelled = false;
    let unlisten: (() => void) | undefined;

    async function run() {
      unlisten = await listen<DownloadProgress>(
        "payload-download-progress",
        (event) => {
          if (!cancelled) setProgress(event.payload);
        },
      );

      try {
        // Blocks until the ISO is fully written to the temp directory.
        await invoke<string>("download_payload");
        if (!cancelled) navigate("/checkout");
      } catch (err) {
        if (!cancelled) setError(String(err));
      }
    }

    run();
    return () => {
      cancelled = true;
      unlisten?.();
    };
  }, [navigate, attempt]);

  /** Restart the download from scratch after a failure. */
  function handleRetry() {
    setProgress({ downloaded: 0, total: 0 });
    setError(null);
    setAttempt((prev) => prev + 1);
  }

  const percent =
    progress.total > 0
      ? Math.min(100, Math.round((progress.downloaded / progress.total) * 100))
      : null;

  if (error) {
    return (
      <div className="flex h-full flex-col items-center justify-center px-12 text-center">
        <h2 className="mb-4 text-2xl font-light text-zinc-100">
          Download failed
        </h2>
        <p className="mb-6 max-w-md text-sm text-red-300">{error}</p>
        <button
          type="button"
          onClick={handleRetry}
          className="rounded-lg bg-zinc-100 px-6 py-2.5 text-sm font-medium text-zinc-950 transition hover:bg-white"
        >
          Retry
        </button>
      </div>
    );
  }

  return (
    <div className="flex h-full flex-col px-12 py-10">
      {/* Header */}
      <div className="mb-8">
        <h1 className="text-2xl font-light text-zinc-100">Downloading Linux</h1>
        <p className="mt-1 text-sm text-zinc-400">
          Fetching the installation image. You can leave this window open.
        </p>
      </div>

      {/* Progress stage */}
      <div className="flex flex-1 flex-col items-center justify-center">
        <div className="w-full max-w-md">
          <div className="h-2 w-full overflow-hidden rounded-full bg-zinc-800">
            {percent !== null ? (
              <div
                className="h-full rounded-full bg-zinc-100 transition-[width] duration-200"
                style={{ width: `${percent}%` }}
              />
            ) : (
              <div className="h-full w-1/3 animate-pulse rounded-full bg-zinc-100" />
            )}
          </div>

          <div className="mt-4 flex justify-between text-sm text-zinc-400">
            <span>
              {percent !== null
                ? `${percent}%`
                : `${formatGb(progress.downloaded)} downloaded`}
            </span>
            {progress.total > 0 && (
              <span>
                {formatGb(progress.downloaded)} of {formatGb(progress.total)}
              </span>
            )}
          </div>
        </div>
      </div>
    </div>
  );
}
