import { useState } from "react";
import { useNavigate } from "react-router-dom";
import { useInstall } from "../context/InstallContext";

/**
 * View 3: Linux user account creation.
 *
 * Collects the primary username and password. Both values are written to the
 * global InstallContext and consumed later by the Rust backend when creating
 * the target user account.
 */
export default function CredentialsView() {
  const { setCredentials } = useInstall();
  const navigate = useNavigate();
  const [username, setUsername] = useState("");
  const [password, setPassword] = useState("");

  /** Persist credentials and advance to the partition step. */
  function handleNext() {
    if (username.trim() && password) {
      setCredentials({ username: username.trim(), password });
      navigate("/partition");
    }
  }

  const canProceed = username.trim().length > 0 && password.length > 0;

  return (
    <div className="flex h-full flex-col px-12 py-10">
      {/* Header */}
      <div className="mb-8">
        <h1 className="text-2xl font-light text-zinc-100">
          Create your account
        </h1>
        <p className="mt-1 text-sm text-zinc-400">
          This will be the primary user on your new Linux installation.
        </p>
      </div>

      {/* Form */}
      <div className="flex flex-col gap-5">
        <label className="flex flex-col gap-1.5">
          <span className="text-sm text-zinc-300">Username</span>
          <input
            type="text"
            value={username}
            onChange={(e) => setUsername(e.target.value)}
            placeholder="e.g. alex"
            autoComplete="off"
            className="rounded-lg border border-zinc-800 bg-zinc-900 px-4 py-2.5 text-sm text-zinc-100 placeholder-zinc-600 outline-none transition focus:border-zinc-500 focus:ring-1 focus:ring-zinc-500"
          />
        </label>

        <label className="flex flex-col gap-1.5">
          <span className="text-sm text-zinc-300">Password</span>
          <input
            type="password"
            value={password}
            onChange={(e) => setPassword(e.target.value)}
            placeholder="Choose a strong password"
            className="rounded-lg border border-zinc-800 bg-zinc-900 px-4 py-2.5 text-sm text-zinc-100 placeholder-zinc-600 outline-none transition focus:border-zinc-500 focus:ring-1 focus:ring-zinc-500"
          />
        </label>
      </div>

      {/* Footer action */}
      <div className="mt-auto flex justify-end">
        <button
          type="button"
          onClick={handleNext}
          disabled={!canProceed}
          className="rounded-lg bg-zinc-100 px-6 py-2.5 text-sm font-medium text-zinc-950 transition hover:bg-white disabled:cursor-not-allowed disabled:bg-zinc-700 disabled:text-zinc-400"
        >
          Next
        </button>
      </div>
    </div>
  );
}
