import { BrowserRouter, Routes, Route, Navigate } from "react-router-dom";
import { InstallProvider } from "./context/InstallContext";
import InstallTypeView from "./views/InstallTypeView";
import SoftwarePackView from "./views/SoftwarePackView";
import CredentialsView from "./views/CredentialsView";
import PartitionView from "./views/PartitionView";
import DownloadView from "./views/DownloadView";
import CheckoutView from "./views/CheckoutView";

/**
 * Root application shell for Kestrel.
 *
 * Provides the global InstallContext and drives the multi-step installer flow
 * through React Router. The window itself is fixed at 800x600 by Tauri config.
 */
function App() {
  return (
    <InstallProvider>
      <BrowserRouter>
        <main className="h-full w-full bg-zinc-950 text-zinc-100 antialiased">
          <Routes>
            {/* Step 1: choose install mode. */}
            <Route path="/" element={<InstallTypeView />} />

            {/* Step 2: choose software pack. */}
            <Route path="/software" element={<SoftwarePackView />} />

            {/* Step 3: create Linux user account. */}
            <Route path="/credentials" element={<CredentialsView />} />

            {/* Step 4: allocate disk space and trigger pre-flight. */}
            <Route path="/partition" element={<PartitionView />} />

            {/* Step 5: download the ~4 GB Linux Live ISO payload. */}
            <Route path="/download" element={<DownloadView />} />

            {/* Step 6: disk shrink, payment, and final ready state. */}
            <Route path="/checkout" element={<CheckoutView />} />

            {/* Defensive fallback so an unknown route lands back at the start. */}
            <Route path="*" element={<Navigate to="/" replace />} />
          </Routes>
        </main>
      </BrowserRouter>
    </InstallProvider>
  );
}

export default App;
