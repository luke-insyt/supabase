// GET-506 — the hook-signing header: present only when the secret is set.
import { assertEquals } from 'https://deno.land/std@0.224.0/assert/mod.ts'
import { serverSecretHeaderFrom } from './server-secret.ts'

Deno.test('serverSecretHeaderFrom: a set secret becomes the x-gi-server-secret header', () => {
  assertEquals(serverSecretHeaderFrom(' s3cret '), { 'x-gi-server-secret': 's3cret' })
})

Deno.test('serverSecretHeaderFrom: unset or blank → no header (the n8n call still works)', () => {
  assertEquals(serverSecretHeaderFrom(undefined), {})
  assertEquals(serverSecretHeaderFrom(null), {})
  assertEquals(serverSecretHeaderFrom('  '), {})
})
