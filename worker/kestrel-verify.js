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
