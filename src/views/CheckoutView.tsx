import { useEffect, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { open } from "@tauri-apps/plugin-shell";
import { useInstall } from "../context/InstallContext";

type CheckoutStatus = "shrinking" | "checking" | "ready" | "error" | "finalizing";

interface CheckoutSession {
  url: string;
  session_id: string;
}

const VERIFY_ENDPOINT = "https://kestrel-verify.jachymjalovecky.workers.dev";

/**
 * View 5: Disk shrink, optional premium checkout, and installation readiness.
 *
 * On mount the C: drive is shrunk by the amount selected on the partition
 * slider. For the free software pack this immediately shows the ready state.
 * For premium packs a Stripe Checkout session is created, the returned URL is
 * opened in the default browser, and a "Verify purchase" button polls a tiny
 * serverless endpoint (Cloudflare Worker / Netlify function) that checks the
 * Stripe session status. No webhooks and no database are required.
 *
 * The final "Continue to Installation" / "Verify purchase" action invokes
 * `finalize_and_stage`, which scrapes Wi-Fi credentials, detects the
 * GPU, updates the install config, configures the BCD boot entry, and reboots.
 */
export default function CheckoutView() {
  const { state } = useInstall();
  const [status, setStatus] = useState<CheckoutStatus>("shrinking");
  const [error, setError] = useState<string | null>(null);
  const [sessionId, setSessionId] = useState<string | null>(null);

  useEffect(() => {
    let cancelled = false;

    async function run() {
      try {
        // Shrink C: by the slider value. For this prototype the slider value
        // is treated as gigabytes; in a production build it should be derived
        // from a percentage of the total disk size.
        await invoke("shrink_c_drive", { allocateGb: state.partitionSize });
        if (cancelled) return;

        if (state.softwarePack === "free") {
          setStatus("ready");
          return;
        }

        if (state.softwarePack) {
          setStatus("checking");
          const session = await invoke<CheckoutSession>("generate_stripe_session", {
            pack: state.softwarePack,
          });
          if (cancelled) return;

          setSessionId(session.session_id);
          await open(session.url);
          // The view stays in "checking" until the user verifies payment.
        } else {
          throw new Error("No software pack was selected.");
        }
      } catch (err) {
        if (!cancelled) {
          setError(String(err));
          setStatus("error");
        }
      }
    }

    run();
    return () => {
      cancelled = true;
    };
  }, [state.partitionSize, state.softwarePack]);

  /**
   * Final step: collect Wi-Fi/GPU data, update the config, configure BCD, and
   * reboot. In debug builds the reboot is intercepted.
   */
  async function handleFinalize() {
    setStatus("finalizing");
    setError(null);

    try {
      await invoke("finalize_and_stage");
      // If running a debug build the command returns after printing the
      // interception message, so we land back here safely.
    } catch (err) {
      setError(String(err));
      setStatus("error");
    }
  }

  /**
   * Poll the serverless verification endpoint to confirm the Stripe Checkout
   * session was paid. On success, proceed to final staging/reboot.
   */
  async function handleVerifyPurchase() {
    if (!sessionId) return;

    try {
      const response = await fetch(
        `${VERIFY_ENDPOINT}/?session_id=${encodeURIComponent(sessionId)}`
      );
      if (!response.ok) {
        throw new Error(`Verification endpoint returned ${response.status}`);
      }

      const data = (await response.json()) as { paid?: boolean; status?: string };
      if (data.paid) {
        await handleFinalize();
      } else {
        setError(
          `Payment status: ${data.status ?? "unpaid"}. Complete checkout in the browser, then try again.`,
        );
      }
    } catch (err) {
      setError(String(err));
    }
  }

  if (status === "error") {
    return (
      <div className="flex h-full flex-col items-center justify-center px-12 text-center">
        <h2 className="mb-4 text-2xl font-light text-zinc-100">Setup failed</h2>
        <p className="mb-6 max-w-md text-sm text-red-300">{error}</p>
        <button
          type="button"
          onClick={() => window.location.reload()}
          className="rounded-lg bg-zinc-100 px-6 py-2.5 text-sm font-medium text-zinc-950 transition hover:bg-white"
        >
          Retry
        </button>
      </div>
    );
  }

  if (status === "shrinking") {
    return (
      <LoadingState message="Shrinking C: drive to make room for Linux…" />
    );
  }

  if (status === "checking") {
    return (
      <LoadingState
        message="Waiting for Payment Verification…"
        action={
          <div className="mt-6 flex flex-col items-center gap-3">
            <button
              type="button"
              onClick={handleVerifyPurchase}
              disabled={!sessionId}
              className="rounded-lg border border-zinc-700 bg-zinc-900 px-5 py-2 text-sm text-zinc-300 transition hover:border-zinc-500 hover:text-zinc-100 disabled:cursor-not-allowed disabled:opacity-50"
            >
              Verify purchase
            </button>
            {error && (
              <p className="max-w-xs text-xs text-red-300">{error}</p>
            )}
          </div>
        }
      />
    );
  }

  if (status === "finalizing") {
    return (
      <div className="relative flex h-full flex-col items-center justify-center px-12 text-center">
        {/* Dramatic overlay */}
        <div className="absolute inset-0 z-10 flex flex-col items-center justify-center bg-zinc-950/90 backdrop-blur-sm">
          <div className="mb-6 h-10 w-10 animate-spin rounded-full border-2 border-zinc-700 border-t-zinc-100" />
          <h2 className="mb-2 text-2xl font-light text-zinc-100">
            Configuring Bootloader and Rebooting…
          </h2>
          <p className="max-w-xs text-sm text-zinc-400">
            Finalizing Wi-Fi, GPU, and boot settings. Your PC will restart into
            the Linux installer.
          </p>
        </div>
      </div>
    );
  }

  return (
    <div className="flex h-full flex-col items-center justify-center px-12 text-center">
      <h2 className="mb-4 text-2xl font-light text-zinc-100">Ready to install</h2>
      <p className="mb-8 max-w-md text-sm text-zinc-400">
        Disk space is allocated and payment is verified. The next step will
        write the Linux bootloader and partitions.
      </p>
      <button
        type="button"
        onClick={handleFinalize}
        className="rounded-lg bg-zinc-100 px-6 py-2.5 text-sm font-medium text-zinc-950 transition hover:bg-white"
      >
        Continue to Installation
      </button>
    </div>
  );
}

interface LoadingStateProps {
  message: string;
  action?: React.ReactNode;
}

function LoadingState({ message, action }: LoadingStateProps) {
  return (
    <div className="flex h-full flex-col items-center justify-center px-12 text-center">
      <div className="mb-6 h-8 w-8 animate-spin rounded-full border-2 border-zinc-700 border-t-zinc-100" />
      <p className="text-sm text-zinc-300">{message}</p>
      {action}
    </div>
  );
}
