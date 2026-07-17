import { useNavigate } from "react-router-dom";
import { useInstall, type InstallType } from "../context/InstallContext";

/**
 * View 1: Installation mode selection.
 *
 * This is the user's first interaction with Kestrel. It presents two large,
 * clearly labeled choices, persists the selection to the global InstallContext,
 * and routes to the next step placeholder.
 *
 * Rust integration note: nothing here calls Tauri yet. Once the backend
 * commands are ready, the next view will invoke them using the selected
 * `installType` from context.
 */
export default function InstallTypeView() {
  const { setInstallType } = useInstall();
  const navigate = useNavigate();

  /**
   * Stores the chosen install mode and advances the wizard to the software
   * pack selection screen.
   */
  function handleChoice(type: InstallType) {
    setInstallType(type);
    navigate("/software");
  }

  return (
    <div className="flex h-full flex-col items-center justify-center px-12">
      {/* Minimal branding */}
      <h1 className="mb-2 text-3xl font-light tracking-tight text-zinc-100">
        Kestrel
      </h1>
      <p className="mb-10 text-sm text-zinc-400">
        Windows-to-Linux installer
      </p>

      {/* Choice cards */}
      <div className="flex w-full max-w-2xl gap-6">
        <ChoiceCard
          title="Install Alongside Windows"
          description="Keep Windows and choose between the two at startup."
          onClick={() => handleChoice("alongside")}
        />
        <ChoiceCard
          title="Replace Completely"
          description="Remove Windows and use Linux as the only operating system."
          onClick={() => handleChoice("replace")}
        />
      </div>
    </div>
  );
}

/**
 * Reusable, minimalist button-card used by the install-type screen.
 */
interface ChoiceCardProps {
  title: string;
  description: string;
  onClick: () => void;
}

function ChoiceCard({ title, description, onClick }: ChoiceCardProps) {
  return (
    <button
      type="button"
      onClick={onClick}
      className="flex flex-1 flex-col items-start rounded-xl border border-zinc-800 bg-zinc-900/50 p-8 text-left transition hover:border-zinc-600 hover:bg-zinc-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-zinc-500"
    >
      <span className="mb-3 text-lg font-medium text-zinc-100">{title}</span>
      <span className="text-sm leading-relaxed text-zinc-400">{description}</span>
    </button>
  );
}
