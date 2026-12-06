// Edge Function installed in each institution project (Poli, UdeA).
// A database trigger calls it after academic rows change; it runs the same
// detection as the connector CLI. It only submits proposals: RAES Admin approves.
import { createClient } from "@supabase/supabase-js";
import { RaesApiError, runDetection } from "@raes/connector-core";

declare const Deno: {
  env: { get(name: string): string | undefined };
  serve(handler: (request: Request) => Promise<Response>): void;
};
declare const EdgeRuntime: { waitUntil(task: Promise<unknown>): void };

function required(name: string): string {
  const value = Deno.env.get(name);
  if (!value) throw new Error(`Falta configuración: ${name}`);
  return value;
}

// RAES allows one detection per institution. A change that lands while another
// detection is reading must wait and run again, or it would never be proposed.
async function detectWithRetry(url: string, serviceRoleKey: string): Promise<void> {
  for (let attempt = 1; attempt <= 8; attempt++) {
    try {
      await runDetection(
        { supabaseUrl: url, serviceRoleKey },
        {
          baseUrl: required("RAES_API_BASE_URL"),
          clientId: required("RAES_CLIENT_ID"),
          clientSecret: required("RAES_CLIENT_SECRET"),
          namespace: required("RAES_NAMESPACE"),
        },
        [],
      );
      return;
    } catch (error) {
      const running = error instanceof RaesApiError && error.code === "REVIEW_DETECTION_RUNNING";
      if (!running || attempt === 8) {
        // Never log source rows, credentials or raw transport errors.
        console.error(JSON.stringify({
          event: "RAES_SYNC_FAILED", attempt,
          code: error instanceof RaesApiError && /^[A-Z_]{1,60}$/.test(error.code) ? error.code : "DETECTION_FAILED",
        }));
        return;
      }
      await new Promise((resolve) => setTimeout(resolve, 8_000));
    }
  }
}

Deno.serve(async (request) => {
  if (request.method !== "POST") return new Response(null, { status: 405 });
  const key = request.headers.get("x-raes-sync-key") ?? "";
  if (!/^[a-f0-9]{64}$/.test(key)) return new Response(null, { status: 401 });
  const url = required("SUPABASE_URL"), serviceRoleKey = required("SUPABASE_SERVICE_ROLE_KEY");
  // The key lives only in this project's Vault; the database compares it.
  const db = createClient(url, serviceRoleKey, { auth: { persistSession: false } });
  const check = await db.rpc("raes_sync_key_matches", { p_key: key });
  if (check.error) return new Response(null, { status: 503 });
  if (check.data !== true) return new Response(null, { status: 401 });
  EdgeRuntime.waitUntil(detectWithRetry(url, serviceRoleKey));
  return Response.json({ accepted: true }, { status: 202 });
});
