// GET-507 — one service-role check for the cron-only edge functions
// (process-price-change-deadlines, cleanup-orphan-uploads).
//
// Both run with verify_jwt off at the gateway, so this check is the only gate.
// Accepted, exact match only:
//  - the injected SUPABASE_SERVICE_ROLE_KEY: what the RN server's Cloud Scheduler
//    hooks send (/api/hooks/price-change-deadlines, /api/hooks/orphan-upload-sweep).
//  - SB_SERVICE_SECRET: the non-JWT secret key, for a manual run.
//
// A JWT whose payload merely says role: service_role is NOT accepted any more.
// Until 2026-12-16 such a token was decoded without verifying its signature
// (n8n held a legacy service_role JWT), so anyone could forge one and trigger
// either sweep. The n8n sweeps are off since GET-507 went live, so that path is gone.
export function isServiceRoleAuth(
  authHeader: string | null,
  get: (name: string) => string | undefined = (name) => Deno.env.get(name),
): boolean {
  if (!authHeader) return false
  const token = authHeader.replace(/^Bearer\s+/i, '').trim()
  if (!token) return false
  for (const name of ['SUPABASE_SERVICE_ROLE_KEY', 'SB_SERVICE_SECRET']) {
    const key = (get(name) ?? '').trim()
    if (key && token === key) return true
  }
  return false
}
