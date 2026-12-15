// GET-507 — one service-role check for the cron-only edge functions
// (process-price-change-deadlines, cleanup-orphan-uploads).
//
// Accepted, any of:
//  - the injected SUPABASE_SERVICE_ROLE_KEY (exact match): what the RN server's
//    Cloud Scheduler hooks send (/api/hooks/price-change-deadlines,
//    /api/hooks/orphan-upload-sweep). Before GET-507 it was refused, because the
//    functions only matched SB_SERVICE_SECRET, a different secret key.
//  - SB_SERVICE_SECRET (exact match): the non-JWT secret key the functions used.
//  - a legacy JWT whose payload role is service_role: what n8n holds. Decoded,
//    NOT verified (unchanged from before; see the GET-507 Linear notes).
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
  const parts = token.split('.')
  if (parts.length !== 3) return false
  try {
    const payload = JSON.parse(atob(parts[1].replace(/-/g, '+').replace(/_/g, '/')))
    return payload?.role === 'service_role'
  } catch (_) {
    return false
  }
}
