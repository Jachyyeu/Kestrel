# Kestrel — 48-Hour "Sellable" Fix Pack

Four blockers found by reviewing the code on GitHub main (2026-07-18). Fixes below are complete replacement files — apply, push, CI builds, then run the passes.

---

## Blocker 1 (CRITICAL — kills revenue): the Stripe secret key never reaches real customers

`payments.rs:44` reads `STRIPE_SECRET_KEY` via `std::env::var` — that is the **end user's** runtime environment. Customers won't have it set, so every real buyer silently gets the dummy dev URL and no sale ever happens. And even if baked in at compile time, shipping the secret inside a downloadable exe means anyone can extract it — the exact thing the verify Worker exists to prevent.

**Fix:** move session creation into the Cloudflare Worker (which already holds the secret). The app becomes a thin HTTP client with no key at all. Bonus: pack→price mapping moves to the Worker, so the test→live swap becomes a one-secret change with **no app rebuild**.

### Replace `src-tauri/src/payments.rs` with:

```rust
/// The Cloudflare Worker that creates and verifies Stripe Checkout sessions.
/// The Stripe secret key lives only on the Worker — never in the app.
const WORKER_ENDPOINT: &str = "https://kestrel-verify.jachymjalovecky.workers.dev";

/// Stripe Checkout session data handed back to the frontend.
#[derive(serde::Serialize)]
pub struct CheckoutSessionInfo {
    pub url: String,
    pub session_id: String,
}

#[derive(serde::Deserialize)]
struct WorkerSessionResponse {
    url: String,
    session_id: String,
}

/**
 * Asks the verification Worker to create a Stripe Checkout Session for the
 * requested premium pack. The Worker holds the secret key, the pack-to-price
 * mapping, and the success/cancel URLs, so switching Stripe test→live is a
 * Worker-side change only.
 */
#[tauri::command]
pub async fn generate_stripe_session(pack: String) -> Result<CheckoutSessionInfo, String> {
    match pack.as_str() {
        "gaming" | "creativity" | "privacy" => {}
        _ => return Err(format!("Unknown pack '{pack}'")),
    }

    let client = reqwest::Client::new();
    let body = serde_json::json!({ "pack": pack }).to_string();

    let resp = client
        .post(format!("{WORKER_ENDPOINT}/create-session"))
        .header("Content-Type", "application/json")
        .body(body)
        .send()
        .await
        .map_err(|e| format!("Could not reach payment server: {e}"))?;

    if !resp.status().is_success() {
        return Err(format!(
            "Payment server rejected the request (HTTP {})",
            resp.status()
        ));
    }

    // Read as text + serde_json so no extra reqwest "json" feature is needed.
    let text = resp
        .text()
        .await
        .map_err(|e| format!("Failed to read payment server response: {e}"))?;
    let info: WorkerSessionResponse = serde_json::from_str(&text)
        .map_err(|e| format!("Bad response from payment server ({text}): {e}"))?;

    Ok(CheckoutSessionInfo {
        url: info.url,
        session_id: info.session_id,
    })
}
```

No `Cargo.toml` change needed (`reqwest` + `serde_json` already present). `async-stripe` becomes unused — leave it for now, drop it after launch.

### Replace the Cloudflare Worker with:

```js
// Kestrel payment worker: creates Stripe Checkout sessions and verifies them.
// STRIPE_SECRET_KEY is stored as a Worker secret. Swap test→live = change that
// one secret. No app rebuild, no key in the shipped binary.

const PACKS = {
  gaming:    { name: "Kestrel Gaming Pack",    price_cents: "499" },
  creativity:{ name: "Kestrel Creativity Pack",price_cents: "499" },
  privacy:   { name: "Kestrel Privacy Pack",   price_cents: "499" },
};

const SUCCESS_URL = "https://kestrel-os.netlify.app/success.html";
const CANCEL_URL  = "https://kestrel-os.netlify.app/cancel.html";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type",
};

function json(obj, status = 200) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: { ...CORS, "Content-Type": "application/json" },
  });
}

export default {
  async fetch(request, env) {
    if (request.method === "OPTIONS") return new Response(null, { headers: CORS });
    const url = new URL(request.url);

    // POST /create-session  { "pack": "gaming" } -> { url, session_id }
    if (url.pathname === "/create-session" && request.method === "POST") {
      let pack;
      try { pack = (await request.json()).pack; } catch { return json({ error: "bad json" }, 400); }
      const p = PACKS[pack];
      if (!p) return json({ error: "unknown pack" }, 400);

      const body = new URLSearchParams({
        mode: "payment",
        success_url: SUCCESS_URL + "?session_id={CHECKOUT_SESSION_ID}",
        cancel_url: CANCEL_URL,
        "line_items[0][quantity]": "1",
        "line_items[0][price_data][currency]": "usd",
        "line_items[0][price_data][unit_amount]": p.price_cents,
        "line_items[0][price_data][product_data][name]": p.name,
      });

      const r = await fetch("https://api.stripe.com/v1/checkout/sessions", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${env.STRIPE_SECRET_KEY}`,
          "Content-Type": "application/x-www-form-urlencoded",
        },
        body,
      });
      const s = await r.json();
      if (!r.ok) return json({ error: s.error?.message ?? "stripe error" }, 502);
      return json({ url: s.url, session_id: s.id });
    }

    // GET /?session_id=cs_... -> { paid, status }   (unchanged behavior)
    const sessionId = url.searchParams.get("session_id");
    if (!sessionId) return json({ error: "missing session_id" }, 400);
    const r = await fetch(`https://api.stripe.com/v1/checkout/sessions/${sessionId}`, {
      headers: { Authorization: `Bearer ${env.STRIPE_SECRET_KEY}` },
    });
    const s = await r.json();
    if (!r.ok) return json({ error: s.error?.message ?? "stripe error" }, 502);
    return json({ paid: s.payment_status === "paid", status: s.payment_status });
  },
};
```

Deploy: Cloudflare dashboard → Workers → kestrel-verify → Edit code → paste → Deploy. Secret already exists. Verify with a test-mode 4242 run before Pass 3.

Frontend (`CheckoutView.tsx`) is untouched — the Tauri command signature (`pack: String`) and the verify polling are unchanged.

---

## Blocker 2 (CRITICAL — kills Pass 1/2): pre-flight refuses every Windows Home machine, including your test machine

`preflight.rs:87` calls `Get-BitLockerVolume -ErrorAction Stop`. The BitLocker PowerShell module is **Pro/Enterprise-only** — on Home it throws, `protectionStatus` becomes `-1`, and line 192 hard-refuses: *"BitLocker state could not be determined."* Your brief says the test machine is Home SKU, so Pass 1 stops dead. Worse: every "grandma" customer on Home + Device Encryption would be refused even after launch.

**Fix:** layered fallback — BitLocker cmdlet → WMI `Win32_EncryptableVolume` (locale-independent) → `manage-bde` parse (ships on Home). Fail-safe refusal is preserved when all three fail.

### Replace `src-tauri/src/preflight.rs` with:

```rust
use serde::{Deserialize, Serialize};
use std::process::Command;

/// Minimum free space required on the C: drive (in gigabytes).
const MIN_FREE_GB: f64 = 40.0;

/// Mirrors the `InstallState` shape sent by the React frontend.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InstallState {
    pub install_type: Option<String>,
    pub software_pack: Option<String>,
    pub credentials: Credentials,
    pub partition_size: u8,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Credentials {
    pub username: String,
    pub password: String,
}

/// Subset of the PowerShell output. Fields use PascalCase because that is how
/// PowerShell serializes its hashtable keys by default.
#[derive(Debug, Clone, Deserialize)]
struct PsSummary {
    #[serde(rename = "freeSpaceGB")]
    free_space_gb: f64,
    #[serde(rename = "totalRamGB")]
    total_ram_gb: f64,
    #[serde(rename = "cpuName")]
    cpu_name: String,
    #[serde(rename = "protectionStatus")]
    protection_status: i32,
    #[serde(rename = "secureBoot")]
    secure_boot: Option<bool>,
    #[serde(rename = "diskCount")]
    disk_count: u32,
    #[serde(rename = "partitionStyle")]
    partition_style: String,
    errors: Vec<String>,
}

/// Runs a single combined PowerShell script that gathers disk space, system
/// specs, BitLocker/Device-Encryption status, and Secure Boot status.
///
/// BitLocker detection is layered because the BitLocker PowerShell module is
/// Pro/Enterprise-only while most customers run Windows Home with Device
/// Encryption:
///   1. Get-BitLockerVolume (Pro/Enterprise)
///   2. WMI Win32_EncryptableVolume::GetProtectionStatus (locale-independent)
///   3. manage-bde -status C: output parsing (English output)
/// If all three fail, protectionStatus stays -1 and the install refuses —
/// a refusal is a support ticket, not a lost disk.
fn run_powershell_summary() -> Result<PsSummary, String> {
    let script = r#"
$result = @{
    freeSpaceGB = 0
    totalRamGB = 0
    cpuName = ""
    protectionStatus = -1
    secureBoot = $null
    diskCount = 0
    partitionStyle = ""
    errors = @()
}

try {
    $disk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'"
    $result.freeSpaceGB = [math]::Round($disk.FreeSpace / 1GB, 2)
} catch {
    $result.errors += ("disk:" + $_.Exception.Message)
}

try {
    $cs = Get-CimInstance Win32_ComputerSystem
    $proc = Get-CimInstance Win32_Processor | Select-Object -First 1
    $result.totalRamGB = [math]::Round($cs.TotalPhysicalMemory / 1GB, 2)
    $result.cpuName = $proc.Name
} catch {
    $result.errors += ("specs:" + $_.Exception.Message)
}

# --- BitLocker / Device Encryption (layered, Home-SKU safe) ---
try {
    $bl = Get-BitLockerVolume -MountPoint C: -ErrorAction Stop
    $result.protectionStatus = [int]$bl.ProtectionStatus
} catch {
    # BitLocker module missing -> likely Windows Home. Try WMI next.
    try {
        $vol = Get-CimInstance -Namespace 'root\cimv2\security\microsoftvolumeencryption' `
            -ClassName Win32_EncryptableVolume -Filter "DriveLetter='C:'" -ErrorAction Stop
        $st = Invoke-CimMethod -InputObject $vol -MethodName GetProtectionStatus -ErrorAction Stop
        $result.protectionStatus = [int]$st.ProtectionStatus
    } catch {
        # Last resort: manage-bde ships on Home. Output is localized, so this
        # only recognizes English strings; anything else refuses safely.
        try {
            $mbde = (manage-bde -status C: 2>$null) -join "`n"
            if ($mbde -match 'Protection Status:\s*Protection On') {
                $result.protectionStatus = 1
            } elseif ($mbde -match 'Protection Status:\s*Protection Off') {
                if ($mbde -match 'Conversion Status:\s*Fully Decrypted') {
                    $result.protectionStatus = 0
                } else {
                    # Encrypted but protection suspended (or conversion running).
                    $result.protectionStatus = 2
                }
            } else {
                $result.errors += "bitlocker: unrecognized manage-bde output (localized OS?)"
            }
        } catch {
            $result.errors += ("bitlocker:" + $_.Exception.Message)
        }
    }
}

try {
    $sb = Confirm-SecureBootUEFI -ErrorAction Stop
    $result.secureBoot = $sb
} catch {
    try {
        $val = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -Name UEFISecureBootEnabled -ErrorAction Stop
        $result.secureBoot = ($val.UEFISecureBootEnabled -eq 1)
    } catch {
        $result.secureBoot = $null
        $result.errors += ("secureboot:" + $_.Exception.Message)
    }
}

try {
    # USB drives are excluded: a plugged-in flash stick must not read as
    # a multi-disk system.
    $physical = Get-PhysicalDisk | Where-Object { $_.BusType -ne 'USB' }
    $result.diskCount = @($physical).Count
    if ($result.diskCount -gt 1) {
        $result.errors += ("multi-disk: " + $result.diskCount + " physical disks detected")
    }

    $cPartition = Get-Partition -DriveLetter C
    $cDisk = Get-Disk -Number $cPartition.DiskNumber
    $result.partitionStyle = $cDisk.PartitionStyle
    if ($result.partitionStyle -ne 'GPT') {
        $result.errors += ("partition-layout: C: drive is on a " + $result.partitionStyle + " disk; GPT is required")
    }
} catch {
    $result.errors += ("partition-layout:" + $_.Exception.Message)
}

$result | ConvertTo-Json -Compress
"#;

    let output = Command::new("powershell.exe")
        .args([
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-Command",
            script,
        ])
        .output()
        .map_err(|e| format!("Failed to launch PowerShell: {e}"))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("PowerShell pre-flight script failed: {stderr}"));
    }

    let stdout = String::from_utf8_lossy(&output.stdout);
    serde_json::from_str::<PsSummary>(&stdout)
        .map_err(|e| format!("Failed to parse PowerShell output ({stdout}): {e}"))
}

fn bitlocker_description(status: i32) -> &'static str {
    match status {
        0 => "Off",
        1 => "On (encrypted and protected)",
        2 => "Unknown / suspended",
        -1 => "Could not be determined",
        _ => "Unexpected status",
    }
}

fn secure_boot_description(status: Option<bool>) -> String {
    match status {
        Some(true) => "Enabled".to_string(),
        Some(false) => "Disabled".to_string(),
        None => "Not available or indeterminate".to_string(),
    }
}

/// Tauri command exposed to the frontend.
#[tauri::command]
pub fn run_preflight_checks(payload: InstallState) -> Result<(), String> {
    let summary = run_powershell_summary()?;

    if summary.free_space_gb < MIN_FREE_GB {
        return Err(format!(
            "Insufficient free space on C: drive. Found {:.2} GB, need at least {} GB.",
            summary.free_space_gb, MIN_FREE_GB
        ));
    }

    if summary.total_ram_gb == 0.0 || summary.cpu_name.trim().is_empty() {
        return Err(
            "System information could not be read (WMI/CIM). This configuration is not supported yet."
                .to_string(),
        );
    }

    if summary.protection_status == -1 {
        return Err(
            "BitLocker state could not be determined. This configuration is not supported yet."
                .to_string(),
        );
    }

    if summary.secure_boot.is_none() {
        return Err(
            "Secure Boot status could not be determined. This configuration is not supported yet."
                .to_string(),
        );
    }

    if !summary.errors.is_empty() {
        return Err(format!(
            "Unsupported configuration detected: {}. This configuration is not supported yet.",
            summary.errors.join("; ")
        ));
    }

    println!(
        "Pre-flight summary — Free space: {:.2} GB | RAM: {:.2} GB | CPU: {} | BitLocker: {} ({}) | Secure Boot: {} | Disks: {} | Partition style: {}",
        summary.free_space_gb,
        summary.total_ram_gb,
        summary.cpu_name,
        summary.protection_status,
        bitlocker_description(summary.protection_status),
        secure_boot_description(summary.secure_boot),
        summary.disk_count,
        summary.partition_style
    );

    // NOTE: password is stored in plaintext in %TEMP%. Acceptable for the
    // 48-hour test window; before public launch, restrict the file ACL or
    // delete it once staging has consumed it.
    let json = serde_json::to_string_pretty(&payload)
        .map_err(|e| format!("Failed to serialize install state: {e}"))?;

    let config_path = std::env::temp_dir().join("install-config.json");
    std::fs::write(&config_path, json)
        .map_err(|e| format!("Failed to write {}: {e}", config_path.display()))?;

    println!("Install config written to {}", config_path.display());

    Ok(())
}
```

---

## Blocker 3 (CRITICAL — kills the shrink on Home): `disk.rs` assumes the Pro-only BitLocker module

`disk.rs:44` uses `Get-BitLockerVolume -ErrorAction SilentlyContinue` — on Home it returns nothing, so the code resizes a Device-Encrypted volume **without suspending protection**. If the suspend cmdlet were reached, it would throw `0x8031005A` (SKU-gated).

**Fix:** dual path — Pro uses `Suspend/Resume-BitLocker`; Home uses `manage-bde -protectors -disable/-enable C:`. If the Home suspend fails, it throws **before** the resize (fail-safe preserved: a refusal, not a corrupted disk).

### Replace `src-tauri/src/disk.rs` with:

```rust
use std::process::Command;

/**
 * Minimum amount of space to leave on the C: drive after shrinking (in bytes).
 */
const MIN_RESIDUAL_GB: u64 = 5;

/**
 * Shrink the Windows C: drive by `allocate_gb` gigabytes.
 *
 * BitLocker handling is SKU-aware:
 * - Pro/Enterprise: Get-BitLockerVolume + Suspend/Resume-BitLocker.
 * - Home (Device Encryption): the BitLocker PS module is absent, so
 *   protection state is read via WMI and suspended with
 *   `manage-bde -protectors -disable C:` (resumed with `-enable`).
 * If suspension fails on any path, the script throws BEFORE resizing.
 */
#[tauri::command]
pub fn shrink_c_drive(allocate_gb: u64) -> Result<(), String> {
    if allocate_gb == 0 {
        return Err("Allocate size must be greater than 0 GB".to_string());
    }

    // Curly braces are doubled for Rust's format! macro.
    let script = format!(
        r#"
$ErrorActionPreference = 'Stop'
$allocateBytes = [int64]{allocate_gb} * 1GB
$minResidualBytes = [int64]{min_residual} * 1GB
$suspended = $false
$usedManageBde = $false

try {{
    # --- Suspend disk encryption (SKU-aware) ---
    $bl = Get-BitLockerVolume -MountPoint C: -ErrorAction SilentlyContinue
    if ($bl -and $bl.ProtectionStatus -eq 1) {{
        Suspend-BitLocker -MountPoint C: -RebootCount 0
        $suspended = $true
    }} elseif (-not $bl) {{
        # Windows Home: no BitLocker module. Check Device Encryption via WMI.
        $vol = Get-CimInstance -Namespace 'root\cimv2\security\microsoftvolumeencryption' `
            -ClassName Win32_EncryptableVolume -Filter "DriveLetter='C:'" -ErrorAction SilentlyContinue
        if ($vol) {{
            $st = Invoke-CimMethod -InputObject $vol -MethodName GetProtectionStatus -ErrorAction SilentlyContinue
            if ($st -and $st.ProtectionStatus -eq 1) {{
                manage-bde -protectors -disable C: | Out-Null
                if ($LASTEXITCODE -ne 0) {{
                    throw "manage-bde suspend failed (exit $LASTEXITCODE). Refusing to resize an encrypted volume."
                }}
                $suspended = $true
                $usedManageBde = $true
            }}
        }}
    }}

    $partition = Get-Partition -DriveLetter C
    $currentSize = $partition.Size

    if ($allocateBytes + $minResidualBytes -ge $currentSize) {{
        $currentGB = [math]::Round($currentSize / 1GB, 2)
        throw "Cannot allocate {allocate_gb} GB: only $currentGB GB available and {min_residual} GB must remain."
    }}

    $newSize = $currentSize - $allocateBytes
    Resize-Partition -DriveLetter C -Size $newSize

    if ($suspended) {{
        if ($usedManageBde) {{
            manage-bde -protectors -enable C: | Out-Null
        }} else {{
            Resume-BitLocker -MountPoint C:
        }}
    }}
}} catch {{
    if ($suspended) {{
        if ($usedManageBde) {{
            manage-bde -protectors -enable C: | Out-Null
        }} else {{
            Resume-BitLocker -MountPoint C: -ErrorAction SilentlyContinue
        }}
    }}
    throw
}}
"#,
        min_residual = MIN_RESIDUAL_GB
    );

    println!("Shrinking C: drive by {} GB", allocate_gb);

    let output = Command::new("powershell.exe")
        .args([
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-Command",
            &script,
        ])
        .output()
        .map_err(|e| format!("Failed to launch PowerShell: {e}"))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("Failed to shrink C: drive: {stderr}"));
    }

    println!("C: drive resized successfully");
    Ok(())
}
```

**If `manage-bde -protectors -disable` turns out to be SKU-blocked too** (Pass 2 will tell — it fails loudly *before* any resize, so nothing is at risk), the fallbacks, in order of preference:
1. `manage-bde -off C:` — full decryption of C: (slow, one-time; then resize and let Device Encryption re-arm or leave it to the user). Safe but adds 30+ min.
2. Proceed-unlocked: resize the encrypted volume while it is unlocked and live — Windows permits this; the risk window is a power loss mid-resize. Document it in the UI as "keep the laptop plugged in."
3. Guided refusal for Home + Device Encryption (worst case; burns the biggest customer cohort — avoid).

---

## Blocker 4 (TRIVIAL but will troll you on test day): USB stick = "multi-disk" refusal

`preflight.rs:109` counted **all** physical disks, including USB. Your own test plan has a recovery flash disk physically on the desk — plug it in and pre-flight refuses with "multi-disk." Fixed in the Blocker 2 replacement (`Where-Object { $_.BusType -ne 'USB' }`).

---

## Corrections to the brief's assumptions (verified in code)

- **Reboot is NOT commented out.** `staging.rs:69` gates the BCD handoff + reboot on `cfg!(debug_assertions)`. CI builds release, so **the CI exe already reboots** — nothing to uncomment, and the brief's "uncomment before full send" step does not exist. But:
  - `tauri dev` / debug builds silently skip the reboot. **Pass 4 must run the CI release exe**, or you'll stage everything and then nothing happens.
  - A release-build checkout that completes (`paid: true`) reboots the machine immediately. **Run the Pass 3 Stripe rehearsal on a debug build** (payment works, reboot intercepted), then run Pass 4 on the release build — Pass 3's live-flow check and Pass 4's full send then happen in one continuous run.
- **Site redirect pages exist** — `success.html`, `cancel.html`, and `/` all return 200. No change needed.
- `release.yml` already exists (tag push or manual → draft GitHub release). Remember it creates a **draft** — publish it manually.
- Cosmetic, pre-public-release: `Cargo.toml` still says `description = "A Tauri App"`, `authors = ["you"]` — shows in exe Properties. One-line fix.
- Known and flagged in code: `install-config.json` holds the password in plaintext in `%TEMP%`. Fine for the 48-hour test window; fix before broad public launch (ACL or delete after staging consumes it).

---

## The 48-hour plan

### Day 1 — fixes on, then metal
1. **Push your local tree.** GitHub main is 4 days stale (your brief describes files that aren't pushed — WizardChrome, dev-tauri-mock, logo). These patches are written against GitHub main; if your local `src-tauri` differs, send me the current files and I'll re-diff.
2. Apply the three replacements above (`payments.rs`, `preflight.rs`, `disk.rs`) + deploy the Worker update.
3. Push → `build.yml` runs → download `kestrel-windows-bundle` artifact.
4. **Pass 1** on the test machine: wizard renders, pre-flight readings sane. Watch specifically: BitLocker now detected on Home via WMI/manage-bde (should read "On" if Device Encryption is armed, "Off" on a local account), no false multi-disk.
5. **Pass 2**: real shrink. Watch the manage-bde suspend path. If it throws the SKU error, pick fallback 1 or 2 above — that decision is your only real schedule risk.

### Day 2 — the gate, then the money switch
6. **Pass 3** (debug build): full Stripe test-mode checkout → worker verify → `paid: true`, reboot intercepted.
7. **Pass 4** (release build + OBS recording): live checkout → staging → reboot → pipeline (~22 min) → GRUB with Fedora + Windows → Kinoite first boot → packs install. Budget one failure cycle.
8. **Pass 5**: uninstaller — full reversal, Windows Boot Manager default, space reclaimed.
9. **Gate green → go sellable, in order:**
   - `git tag v0.1.0 && git push --tags` → `release.yml` builds → **publish the draft release**.
   - Point the site's download buttons at the release asset.
   - Stripe: flip the Worker's `STRIPE_SECRET_KEY` secret to the live `sk_live_...` key (products are created inline via `price_data`, so that's the *entire* test→live swap), set the statement descriptor in the Stripe dashboard, run one live-mode rehearsal.
   - Refund policy decision (your brief suggests no-questions refunds — chargeback economics at $5 support it).

**Kill criteria (unchanged from your brief):** any partition anomaly in Pass 2 or any stage failure in Pass 4 → stop, fix, re-run. Do not take money with the gate red.
