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
