// The JS layer over a fake native module: arguments, errors, payloads, and the tap hand-over.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import core from '../lib/core.js'

const { createNabd, NabdError } = core

function fakeNative(over = {}) {
  const calls = []
  const handlers = { onOpened: [], onReceived: [], onLoginNeeded: [] }
  const emitter = (name) => (h) => {
    handlers[name].push(h)
    return { remove: () => (handlers[name] = handlers[name].filter((x) => x !== h)) }
  }
  const n = {
    calls,
    handlers,
    emit: (name, p) => handlers[name].forEach((h) => h(p)),
    promptForPermission: async () => 'granted',
    permission: async () => 'not_asked',
    login: async (...a) => void calls.push(['login', ...a]),
    logout: async () => void calls.push(['logout']),
    linkedExternalId: async () => '333',
    setTags: async (t) => void calls.push(['setTags', t]),
    setLanguage: async (l) => void calls.push(['setLanguage', l]),
    setPushEnabled: async (on) => void calls.push(['setPushEnabled', on]),
    tagsSynced: async () => true,
    reachable: async (e) => (calls.push(['reachable', e]), e === '333'),
    deviceId: async () => 'dev-1',
    clearBadge: () => void calls.push(['clearBadge']),
    stopLiveActivities: async () => false,
    clearLiveActivities: async () => false,
    resumeLiveActivities: async () => {},
    listenOpened: () => void calls.push(['listenOpened']),
    stopListeningOpened: () => void calls.push(['stopListeningOpened']),
    onOpened: emitter('onOpened'),
    onReceived: emitter('onReceived'),
    onLoginNeeded: emitter('onLoginNeeded'),
    ...over,
  }
  return n
}

test('calls go to the native module unchanged', async () => {
  const n = fakeNative()
  const nabd = createNabd(n)
  await nabd.login('333', 'tok')
  await nabd.logout()
  await nabd.setLanguage('en')
  await nabd.setPushEnabled(false)
  assert.equal(await nabd.reachable('333'), true)
  assert.equal(await nabd.reachable(undefined), false)
  nabd.clearBadge()
  assert.deepEqual(n.calls, [
    ['login', '333', 'tok'],
    ['logout'],
    ['setLanguage', 'en'],
    ['setPushEnabled', false],
    ['reachable', '333'],
    ['reachable', null],
    ['clearBadge'],
  ])
  assert.equal(await nabd.linkedExternalId(), '333')
  assert.equal(await nabd.deviceId(), 'dev-1')
  assert.equal(await nabd.tagsSynced(), true)
  assert.equal(await nabd.stopLiveActivities(), false)
})

test('permission answers are one of four words; anything else reads as denied', async () => {
  assert.equal(await createNabd(fakeNative()).permission(), 'not_asked')
  assert.equal(await createNabd(fakeNative()).promptForPermission(), 'granted')
  assert.equal(await createNabd(fakeNative({ permission: async () => 'provisional' })).permission(), 'provisional')
  assert.equal(await createNabd(fakeNative({ permission: async () => 'weird' })).permission(), 'denied')
})

test('tags: numbers and true/false become text, null removes, other values are refused before native', async () => {
  const n = fakeNative()
  const nabd = createNabd(n)
  await nabd.setTags({ plan: 'pro', level: 3, vip: true, city: null, gone: undefined })
  assert.deepEqual(n.calls[0], ['setTags', { plan: 'pro', level: '3', vip: 'true', city: null, gone: null }])
  await assert.rejects(nabd.setTags({ bad: { x: 1 } }), (e) => e instanceof NabdError && e.code === 'invalid_argument')
  await assert.rejects(nabd.setTags(null), (e) => e.code === 'invalid_argument')
  await assert.rejects(nabd.setTags(['a']), (e) => e.code === 'invalid_argument')
  assert.equal(n.calls.length, 1)
})

test('login needs both values', async () => {
  const n = fakeNative()
  const nabd = createNabd(n)
  await assert.rejects(nabd.login('', 'tok'), (e) => e.code === 'invalid_argument')
  await assert.rejects(nabd.login('333', ''), (e) => e.code === 'invalid_argument')
  assert.equal(n.calls.length, 0)
})

test('native rejections become NabdError with Nabd code and HTTP status', async () => {
  const refuse = async () => {
    throw Object.assign(new Error('The identity token expired.'), { code: 'identity_expired', userInfo: { status: 403 } })
  }
  const nabd = createNabd(fakeNative({ login: refuse, logout: async () => { throw new Error('boom') } }))
  await assert.rejects(nabd.login('333', 'old'), (e) => {
    assert.ok(e instanceof NabdError)
    assert.equal(e.code, 'identity_expired')
    assert.equal(e.status, 403)
    assert.equal(e.message, 'The identity token expired.')
    return true
  })
  await assert.rejects(nabd.logout(), (e) => e instanceof NabdError && e.code === 'unknown' && e.status === 0)
})

test('taps: the native side is told once that JS listens, payloads are normalised, remove() stops a handler', async () => {
  const n = fakeNative()
  const nabd = createNabd(n)
  const got = []
  const a = nabd.onOpened((o) => got.push(['a', o]))
  nabd.onOpened((o) => got.push(['b', o]))
  assert.deepEqual(n.calls, [['listenOpened']])
  n.emit('onOpened', { messageId: 'm1', url: 'https://x.test/p', data: { k: 1 }, actionId: 'buy' })
  a.remove()
  n.emit('onOpened', { messageId: 'm2', data: ['not', 'a', 'map'], url: 5 })
  assert.deepEqual(got, [
    ['a', { messageId: 'm1', url: 'https://x.test/p', data: { k: 1 }, actionId: 'buy' }],
    ['b', { messageId: 'm1', url: 'https://x.test/p', data: { k: 1 }, actionId: 'buy' }],
    ['b', { messageId: 'm2', url: null, data: null, actionId: null }],
  ])
})

test('received and login-needed events', () => {
  const n = fakeNative()
  const nabd = createNabd(n)
  const got = []
  nabd.onReceived((r) => got.push(r.messageId))
  nabd.onLoginNeeded(() => got.push('login'))
  n.emit('onReceived', { messageId: 'm9' })
  n.emit('onLoginNeeded', {})
  assert.deepEqual(got, ['m9', 'login'])
  assert.deepEqual(n.calls, [], 'receiving does not ask for taps')
})

test('taps are kept natively again when the last handler is removed, and handed over to the next one', () => {
  const n = fakeNative()
  const nabd = createNabd(n)
  const a = nabd.onOpened(() => {})
  const b = nabd.onOpened(() => {})
  a.remove()
  a.remove() // twice: counted once
  assert.deepEqual(n.calls, [['listenOpened']])
  b.remove()
  assert.deepEqual(n.calls, [['listenOpened'], ['stopListeningOpened']])
  const got = []
  nabd.onOpened((o) => got.push(o.messageId))
  assert.deepEqual(n.calls, [['listenOpened'], ['stopListeningOpened'], ['listenOpened']])
  n.emit('onOpened', { messageId: 'kept' })
  assert.deepEqual(got, ['kept'])
})
