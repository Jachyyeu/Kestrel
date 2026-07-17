/// Maps the software pack identifier to a Stripe price ID.
/// These are placeholder values. Replace them with real Stripe price IDs
/// before enabling live payments.
fn price_id_for_pack(pack: &str) -> Option<&'static str> {
    match pack {
        "gaming" => Some("price_dummy_gaming_pack"),
        "creativity" => Some("price_dummy_creativity_pack"),
        "privacy" => Some("price_dummy_privacy_pack"),
        _ => None,
    }
}

const SUCCESS_URL: &str = "https://your-domain.com/success.html";
const CANCEL_URL: &str = "https://your-domain.com/cancel.html";

/// Stripe Checkout session data handed back to the frontend.
/// The browser is sent to `url`; the frontend polls the worker
/// with `session_id` to confirm payment.
#[derive(serde::Serialize)]
pub struct CheckoutSessionInfo {
    pub url: String,
    pub session_id: String,
}

/**
 * Creates a Stripe Checkout Session for the requested premium pack.
 *
 * The function reads the Stripe secret key from the `STRIPE_SECRET_KEY`
 * environment variable. If the variable is not set, a dummy development URL is
 * returned so the frontend flow can still be tested without a live Stripe
 * account.
 *
 * Returns the hosted checkout URL and session ID on success, or an error
 * string on failure.
 */
#[tauri::command]
pub async fn generate_stripe_session(pack: String) -> Result<CheckoutSessionInfo, String> {
    let price_id = price_id_for_pack(&pack)
        .ok_or_else(|| format!("Pack '{pack}' does not have an associated Stripe price"))?;

    // Development fallback: if no Stripe key is configured, return a fake URL
    // so the browser-opening flow can still be exercised.
    let secret_key = match std::env::var("STRIPE_SECRET_KEY") {
        Ok(key) => key,
        Err(_) => {
            println!(
                "STRIPE_SECRET_KEY is not set; returning dummy checkout URL for pack {}",
                pack
            );
            return Ok(CheckoutSessionInfo {
                url: format!(
                    "https://dashboard.stripe.com/test/payments/simulate?pack={pack}"
                ),
                session_id: format!("dev_session_{pack}"),
            });
        }
    };

    let client = stripe::Client::new(secret_key);

    let line_items = vec![stripe::CreateCheckoutSessionLineItems {
        price: Some(price_id.to_string()),
        quantity: Some(1),
        ..Default::default()
    }];

    let mut params = stripe::CreateCheckoutSession::new();
    params.mode = Some(stripe::CheckoutSessionMode::Payment);
    params.line_items = Some(line_items);
    params.success_url = Some(SUCCESS_URL);
    params.cancel_url = Some(CANCEL_URL);

    let session = stripe::CheckoutSession::create(&client, params)
        .await
        .map_err(|e| format!("Stripe checkout session creation failed: {e}"))?;

    let url = session
        .url
        .ok_or_else(|| "Stripe did not return a checkout URL".to_string())?;
    let session_id = session.id.to_string();

    Ok(CheckoutSessionInfo { url, session_id })
}
