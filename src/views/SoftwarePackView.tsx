import { useState } from "react";
import { useNavigate } from "react-router-dom";
import { useInstall, type SoftwarePack } from "../context/InstallContext";

/**
 * Software pack definitions.
 * Each entry maps to a curated set of packages that the Rust backend will
 * install once the wizard is complete.
 */
const PACKS: { id: SoftwarePack; title: string; description: string }[] = [
  {
    id: "free",
    title: "Home / Free",
    description: "Essential open-source apps for everyday use.",
  },
  {
    id: "gaming",
    title: "Gaming",
    description: "Steam, Lutris, Wine dependencies, and performance tools.",
  },
  {
    id: "creativity",
    title: "Creativity",
    description: "Blender, Krita, OBS, and content-creation tools.",
  },
  {
    id: "privacy",
    title: "Privacy",
    description: "Hardened browser, VPN tools, and encryption utilities.",
  },
];

/**
 * View 2: Software pack selection.
 *
 * Presents four selectable cards. The selected pack is stored in React Context
 * and the wizard advances to the credentials screen.
 */
export default function SoftwarePackView() {
  const { setSoftwarePack } = useInstall();
  const navigate = useNavigate();
  const [selected, setSelected] = useState<SoftwarePack | null>(null);

  /** Persist selection and move forward. */
  function handleNext() {
    if (selected) {
      setSoftwarePack(selected);
      navigate("/credentials");
    }
  }

  return (
    <div className="flex h-full flex-col px-12 py-10">
      {/* Header */}
      <div className="mb-8">
        <h1 className="text-2xl font-light text-zinc-100">
          Choose your software pack
        </h1>
        <p className="mt-1 text-sm text-zinc-400">
          This determines the apps pre-installed on your new system.
        </p>
      </div>

      {/* Pack grid */}
      <div className="grid grid-cols-2 gap-4">
        {PACKS.map((pack) => (
          <button
            key={pack.id}
            type="button"
            onClick={() => setSelected(pack.id)}
            className={`rounded-xl border p-6 text-left transition focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-zinc-500 ${
              selected === pack.id
                ? "border-zinc-500 bg-zinc-800"
                : "border-zinc-800 bg-zinc-900/50 hover:border-zinc-600 hover:bg-zinc-800"
            }`}
          >
            <span className="block text-lg font-medium text-zinc-100">
              {pack.title}
            </span>
            <span className="mt-1 block text-sm leading-relaxed text-zinc-400">
              {pack.description}
            </span>
          </button>
        ))}
      </div>

      {/* Footer action */}
      <div className="mt-auto flex justify-end">
        <button
          type="button"
          onClick={handleNext}
          disabled={!selected}
          className="rounded-lg bg-zinc-100 px-6 py-2.5 text-sm font-medium text-zinc-950 transition hover:bg-white disabled:cursor-not-allowed disabled:bg-zinc-700 disabled:text-zinc-400"
        >
          Next
        </button>
      </div>
    </div>
  );
}
