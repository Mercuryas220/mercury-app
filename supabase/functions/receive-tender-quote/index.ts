// =====================================================================
// Mercury Operations Platform — receive-tender-quote
// The Tender Engine (separate app) sends approved prices here; they land
// in Quotes as pending quotes for review and issue.
//
//   POST {action:"clients"}        → dashboard clients + sites for the picker
//   POST {action:"quote", ...}     → create, or update/revise, the linked quote
//
// Authenticated by a shared secret (TENDER_HANDOFF_SECRET), not a user JWT:
//   supabase functions deploy receive-tender-quote --no-verify-jwt
//   supabase secrets set TENDER_HANDOFF_SECRET=...
// All writes happen inside public.receive_tender_quote() – one transaction.
// =====================================================================

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

function secretKey(): string {
  try {
    const keys = Deno.env.get("SUPABASE_SECRET_KEYS");
    if (keys) { const parsed = JSON.parse(keys); if (parsed?.default) return parsed.default; }
  } catch { /* fall through */ }
  return Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
}

const db = createClient(Deno.env.get("SUPABASE_URL")!, secretKey(), { auth: { persistSession: false } });
const SECRET = Deno.env.get("TENDER_HANDOFF_SECRET") ?? "";

function sameSecret(a: string, b: string): boolean {
  if (!a || !b || a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  if (!sameSecret(req.headers.get("x-tender-secret") ?? "", SECRET)) return json({ error: "Not authorised" }, 401);

  let body: Record<string, unknown>;
  try { body = await req.json(); } catch { return json({ error: "Invalid JSON" }, 400); }

  if (body.action === "clients") {
    const [c, r] = await Promise.all([db.rpc("tender_client_list"), db.rpc("tender_labour_cost")]);
    if (c.error) return json({ error: c.error.message }, 500);
    return json({ clients: c.data ?? [], labour_cost_per_day: r.data ?? null });
  }

  if (body.action === "quote") {
    const p = body.payload as Record<string, unknown> | undefined;
    if (!p || !Array.isArray(p.lines)) return json({ error: "Missing payload" }, 400);
    const { data, error } = await db.rpc("receive_tender_quote", { p });
    if (error) return json({ error: error.message }, 422);
    return json(data);
  }

  return json({ error: "Unknown action" }, 400);
});
