import assert from 'node:assert/strict'
import test from 'node:test'

import { AuthBridge } from '../../app/assets/engine/auth/bridge.mjs'

function makeBridge({ accountToken, apiKey, fetchImpl }) {
  return new AuthBridge({
    get: (name) => {
      if (name === 'deepseekAccount') {
        return {
          inferenceOrigin: 'https://api.deepseek.com',
          resolveToken: async () => accountToken,
        }
      }
      if (name === 'credentials') {
        return {
          resolve: async (key) => (key === 'DEEPSEEK_API_KEY' && apiKey ? { value: apiKey } : undefined),
        }
      }
      return undefined
    },
    fetch: fetchImpl,
  })
}

test('judgeVoiceTurn uses DeepSeek account token first', async () => {
  let seenHeaders
  let seenBody
  const bridge = makeBridge({
    accountToken: 'acct-tok-123',
    apiKey: 'sk-unused',
    fetchImpl: async (_url, init) => {
      seenHeaders = init.headers
      seenBody = JSON.parse(init.body)
      return new Response(JSON.stringify({ content: [{ type: 'text', text: 'IGNORE' }] }), { status: 200 })
    },
  })

  const res = await bridge.judgeVoiceTurn({ system: 'sys', user: 'usr', timeoutMs: 1500 })
  assert.deepEqual(res, { ok: true, text: 'IGNORE', route: 'account' })
  assert.equal(seenHeaders['x-dsh-auth-token'], 'acct-tok-123')
  assert.equal(seenBody.model, 'deepseek-flash')
  assert.deepEqual(seenBody.thinking, { type: 'disabled' })
})

test('judgeVoiceTurn falls back to DEEPSEEK_API_KEY when account token is absent', async () => {
  let seenHeaders
  const bridge = makeBridge({
    accountToken: undefined,
    apiKey: 'sk-host-456',
    fetchImpl: async (_url, init) => {
      seenHeaders = init.headers
      return new Response(JSON.stringify({ content: [{ type: 'text', text: 'TALK' }] }), { status: 200 })
    },
  })

  const res = await bridge.judgeVoiceTurn({ system: 'sys', user: 'usr' })
  assert.deepEqual(res, { ok: true, text: 'TALK', route: 'api-key' })
  assert.equal(seenHeaders['x-api-key'], 'sk-host-456')
})

test('judgeVoiceTurn returns no_credential when neither account nor key exists', async () => {
  const bridge = makeBridge({
    accountToken: undefined,
    apiKey: undefined,
    fetchImpl: async () => {
      throw new Error('should not fetch')
    },
  })

  const res = await bridge.judgeVoiceTurn({ system: 'sys', user: 'usr' })
  assert.deepEqual(res, { ok: false, reason: 'no_credential' })
})

test('judgeVoiceTurn rejects responses that echo secret', async () => {
  const bridge = makeBridge({
    accountToken: 'secret-token-xyz',
    apiKey: undefined,
    fetchImpl: async () =>
      new Response(JSON.stringify({ content: [{ type: 'text', text: 'secret-token-xyz' }] }), { status: 200 }),
  })

  const res = await bridge.judgeVoiceTurn({ system: 'sys', user: 'usr' })
  assert.deepEqual(res, { ok: false, reason: 'invalid_response' })
})

test('judgeVoiceTurn handles HTTP 500 and timeout', async () => {
  const bridge500 = makeBridge({
    accountToken: 'tok',
    fetchImpl: async () => new Response('err', { status: 500 }),
  })
  assert.deepEqual(await bridge500.judgeVoiceTurn({ system: 'sys', user: 'usr' }), { ok: false, reason: 'http_500' })

  const bridgeTimeout = makeBridge({
    accountToken: 'tok',
    fetchImpl: async () => {
      const err = new Error('aborted')
      err.name = 'TimeoutError'
      throw err
    },
  })
  assert.deepEqual(await bridgeTimeout.judgeVoiceTurn({ system: 'sys', user: 'usr' }), { ok: false, reason: 'timeout' })
})

test('judgeVoiceTurn respects custom maxTokens and preserves JSON response up to 320 chars', async () => {
  let capturedBody
  const longJson = JSON.stringify({
    action: 'TALK',
    text: '无障碍已经给你打开了，你去QQ音乐的温柔翻唱歌单里面自己选一首你觉得OK的歌播放吧谢谢',
  })
  const bridge = new AuthBridge({
    get: (name) => name === 'credentials' ? { resolve: async () => ({ value: 'sk-host-key' }) } : undefined,
    fetch: async (_url, init) => {
      capturedBody = JSON.parse(init.body)
      return new Response(JSON.stringify({ content: [{ type: 'text', text: longJson }] }), { status: 200 })
    },
  })

  const res = await bridge.judgeVoiceTurn({ system: 'sys', user: 'usr', maxTokens: 320 })
  assert.equal(capturedBody.max_tokens, 320)
  assert.deepEqual(res, { ok: true, text: longJson, route: 'api-key' })
})
