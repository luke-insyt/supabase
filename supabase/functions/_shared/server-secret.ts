// GET-506 — sign the edge fn → RN server hook calls (/api/hooks/price-change,
// /api/hooks/insyt-updated) with the shared secret GI_SERVER_SECRET, already set
// in the function secrets and on the RN server in both envs. The RN hooks fail
// closed without it. n8n ignores the header, so this is safe to deploy before
// the N8N_*_WEBHOOK_URL secrets are repointed to the RN server.
import { SERVER_SECRET_HEADER } from './request-meta.ts'

export function serverSecretHeaderFrom(secret: string | null | undefined): Record<string, string> {
  const s = (secret ?? '').trim()
  return s ? { [SERVER_SECRET_HEADER]: s } : {}
}

export function serverSecretHeader(): Record<string, string> {
  return serverSecretHeaderFrom(Deno.env.get('GI_SERVER_SECRET'))
}
