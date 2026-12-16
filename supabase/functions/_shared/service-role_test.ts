// GET-507 — the cron functions' service-role check: exact keys only.
import { assertEquals } from 'https://deno.land/std@0.224.0/assert/mod.ts'
import { isServiceRoleAuth } from './service-role.ts'

const env: Record<string, string> = { SUPABASE_SERVICE_ROLE_KEY: 'sb_secret_injected', SB_SERVICE_SECRET: 'sb_secret_other' }
const get = (n: string) => env[n]
const jwt = (payload: unknown) => `x.${btoa(JSON.stringify(payload))}.y`

Deno.test('isServiceRoleAuth: the injected key (what the RN hooks send) is accepted', () => {
  assertEquals(isServiceRoleAuth('Bearer sb_secret_injected', get), true)
})

Deno.test('isServiceRoleAuth: SB_SERVICE_SECRET is accepted (manual run)', () => {
  assertEquals(isServiceRoleAuth('Bearer sb_secret_other', get), true)
})

Deno.test('isServiceRoleAuth: a forged service_role JWT is refused (signature never verified)', () => {
  assertEquals(isServiceRoleAuth(`Bearer ${jwt({ role: 'service_role' })}`, get), false)
  assertEquals(isServiceRoleAuth(`Bearer ${jwt({ role: 'service_role', iss: 'supabase' })}`, get), false)
})

Deno.test('isServiceRoleAuth: anything else is refused', () => {
  assertEquals(isServiceRoleAuth(null, get), false)
  assertEquals(isServiceRoleAuth('Bearer ', get), false)
  assertEquals(isServiceRoleAuth('Bearer sb_secret_wrong', get), false)
  assertEquals(isServiceRoleAuth(`Bearer ${jwt({ role: 'authenticated' })}`, get), false)
  assertEquals(isServiceRoleAuth('Bearer not.a.jwt', get), false)
})

Deno.test('isServiceRoleAuth: unset env keys never match an empty token', () => {
  assertEquals(isServiceRoleAuth('Bearer x', () => undefined), false)
})
