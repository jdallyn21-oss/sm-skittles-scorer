#!/usr/bin/env node
/* Acceptance checks for flushSupabaseQueue (extract + stub idb / supabaseRpc). */
'use strict';

const fs = require('fs');
const path = require('path');
const assert = require('assert');
const vm = require('vm');

const appPath = path.join(__dirname, '..', 'app.js');
const src = fs.readFileSync(appPath, 'utf8');

function extractAsyncFunction(name) {
  const startRe = new RegExp('async function ' + name + '\\(');
  const m = startRe.exec(src);
  if (!m) throw new Error('missing async function ' + name);
  let i = m.index + m[0].length;
  while (i < src.length && src[i] !== '{') i++;
  if (src[i] !== '{') throw new Error('no body for ' + name);
  let depth = 0;
  const start = m.index;
  for (; i < src.length; i++) {
    const ch = src[i];
    if (ch === '{') depth++;
    else if (ch === '}') {
      depth--;
      if (depth === 0) return src.slice(start, i + 1);
    }
  }
  throw new Error('unbalanced braces for ' + name);
}

function extractFunction(name) {
  const startRe = new RegExp('function ' + name + '\\(');
  const m = startRe.exec(src);
  if (!m) throw new Error('missing function ' + name);
  let i = m.index + m[0].length;
  while (i < src.length && src[i] !== '{') i++;
  let depth = 0;
  const start = m.index;
  for (; i < src.length; i++) {
    const ch = src[i];
    if (ch === '{') depth++;
    else if (ch === '}') {
      depth--;
      if (depth === 0) return src.slice(start, i + 1);
    }
  }
  throw new Error('unbalanced braces for ' + name);
}

function makeHarness(opts) {
  const store = Object.assign({}, opts.queue || {});
  const cards = Object.assign({}, opts.cards || {});
  const rpcLog = [];
  const rpcImpl = opts.supabaseRpc || (async () => ({}));

  const sbUi = {
    flushing: false,
    pending: 0,
    lastOk: null,
    lastErr: null,
    setupNeeded: false,
    ready: true
  };
  const ui = { screen: 'fixtures' };
  const session = { pin: '1234', teamKey: '0-1' };
  const navigator = { onLine: opts.onLine !== false };

  const ctx = {
    console,
    sbUi,
    ui,
    cards,
    session,
    navigator,
    Date,
    String,
    Object,
    Array,
    Math,
    JSON,
    Error,
    Promise,
    setTimeout,
    clearTimeout,
    supabaseEnabled: () => true,
    sessionTeamKey: () => '0-1',
    shouldCloudSync: null, // filled after feedsLeagueTables extract
    feedsLeagueTables: null,
    refreshSbPendingCount: async () => {
      sbUi.pending = Object.values(store).filter(j => j && j.status === 'pending').length;
    },
    render: () => {},
    idbAll: async (storeName) => {
      if (storeName !== 'sbQueue') return {};
      const out = {};
      for (const [k, v] of Object.entries(store)) out[k] = v;
      return out;
    },
    idbGet: async (storeName, id) => {
      if (storeName !== 'sbQueue') return null;
      return store[id] || null;
    },
    idbPut: async (storeName, id, val) => {
      if (storeName === 'sbQueue') store[id] = val;
      else if (storeName === 'cards') cards[id] = val;
    },
    supabaseRpc: async (fn, body) => {
      rpcLog.push({ fn, body: JSON.parse(JSON.stringify(body || {})) });
      return rpcImpl(fn, body, { store, rpcLog });
    },
    flushSupabaseQueue: null
  };

  vm.runInNewContext(
    extractFunction('feedsLeagueTables') + '\n' +
      extractFunction('shouldCloudSync') + '\n' +
      extractAsyncFunction('flushSupabaseQueue') + '\n' +
      'this.feedsLeagueTables = feedsLeagueTables;\n' +
      'this.shouldCloudSync = shouldCloudSync;\n' +
      'this.flushSupabaseQueue = flushSupabaseQueue;\n',
    ctx
  );

  return { store, cards, sbUi, rpcLog, flush: ctx.flushSupabaseQueue };
}

function job(id, kind, createdAt, bodyExtra) {
  const cardKey = (bodyExtra && bodyExtra.p_card_key) || '1-8-0';
  return {
    id,
    kind,
    status: 'pending',
    createdAt,
    attempts: 0,
    lastError: null,
    body: Object.assign({
      p_team_key: '0-1',
      p_pin: '1234',
      p_card_key: cardKey
    }, bodyExtra || {})
  };
}

async function testMedia401ThenCardFirst() {
  const order = [];
  const h = makeHarness({
    cards: { '1-8-0': { key: '1-8-0', quick: false, tryout: false } },
    queue: {
      'media::1-8-0::photo': job('media::1-8-0::photo', 'upsert_media', '2026-11-30T10:00:00.000Z', {
        p_card_key: '1-8-0', p_kind: 'photo', p_data_base64: 'xx'
      }),
      'card::1-8-1': job('card::1-8-1', 'upsert_card', '2026-11-30T20:00:00.000Z', {
        p_card_key: '1-8-1', p_payload: { key: '1-8-1' }
      })
    },
    supabaseRpc: async (fn) => {
      order.push(fn);
      if (fn === 'skittles_upsert_media') {
        const err = new Error('JWT expired or card missing');
        err.status = 401;
        throw err;
      }
      return { ok: true };
    }
  });
  h.cards['1-8-1'] = { key: '1-8-1', quick: false, tryout: false };

  await h.flush();

  assert.deepStrictEqual(order, ['skittles_upsert_card', 'skittles_upsert_media'],
    'card must run before older media');
  assert.strictEqual(h.store['card::1-8-1'].status, 'sent');
  assert.strictEqual(h.store['media::1-8-0::photo'].status, 'failed');
  console.log('ok — media 401 after card priority; media ends failed');
}

async function testNetworkKeepsPending() {
  const h = makeHarness({
    cards: { '1-8-0': { key: '1-8-0' } },
    queue: {
      'card::1-8-0': job('card::1-8-0', 'upsert_card', '2026-11-30T20:00:00.000Z', {
        p_card_key: '1-8-0', p_payload: { key: '1-8-0' }
      }),
      'card::1-8-1': job('card::1-8-1', 'upsert_card', '2026-11-30T21:00:00.000Z', {
        p_card_key: '1-8-1', p_payload: { key: '1-8-1' }
      })
    },
    supabaseRpc: async () => {
      const err = new Error('No connection — will retry');
      err.status = 0;
      throw err;
    }
  });
  h.cards['1-8-1'] = { key: '1-8-1' };

  await h.flush();

  assert.strictEqual(h.store['card::1-8-0'].status, 'pending');
  assert.strictEqual(h.store['card::1-8-1'].status, 'pending');
  assert.strictEqual(h.rpcLog.length, 1, 'loop must stop after network failure');
  console.log('ok — network status 0 keeps pending and stops loop');
}

async function testInFlightNewerPayload() {
  const h = makeHarness({
    cards: { '1-8-0': { key: '1-8-0', cloudDirty: true } },
    queue: {
      'card::1-8-0': job('card::1-8-0', 'upsert_card', '2026-11-30T20:00:00.000Z', {
        p_card_key: '1-8-0', p_payload: { key: '1-8-0', rev: 1 }
      })
    },
    supabaseRpc: async (fn, body, { store }) => {
      // Simulate a newer edit re-queued while RPC is in flight
      store['card::1-8-0'] = job('card::1-8-0', 'upsert_card', '2026-11-30T20:00:05.000Z', {
        p_card_key: '1-8-0', p_payload: { key: '1-8-0', rev: 2 }
      });
      return { ok: true };
    }
  });

  await h.flush();

  const j = h.store['card::1-8-0'];
  assert.strictEqual(j.status, 'pending');
  assert.strictEqual(j.createdAt, '2026-11-30T20:00:05.000Z');
  assert.strictEqual(j.body.p_payload.rev, 2);
  console.log('ok — newer in-flight card job stays pending with newer payload');
}

async function testQuickNeverRpcs() {
  const h = makeHarness({
    cards: {
      'qm-1': { key: 'qm-1', quick: true },
      'tryout-1': { key: 'tryout-1', tryout: true }
    },
    queue: {
      'card::qm-1': job('card::qm-1', 'upsert_card', '2026-11-30T10:00:00.000Z', {
        p_card_key: 'qm-1', p_payload: { quick: true }
      }),
      'card::tryout-1': job('card::tryout-1', 'upsert_card', '2026-11-30T11:00:00.000Z', {
        p_card_key: 'tryout-1', p_payload: { tryout: true }
      })
    }
  });

  await h.flush();

  assert.strictEqual(h.rpcLog.length, 0, 'quick/try-out must never call supabaseRpc');
  assert.strictEqual(h.store['card::qm-1'].status, 'skipped');
  assert.strictEqual(h.store['card::tryout-1'].status, 'skipped');
  console.log('ok — quick/try-out never call supabaseRpc');
}

(async () => {
  await testMedia401ThenCardFirst();
  await testNetworkKeepsPending();
  await testInFlightNewerPayload();
  await testQuickNeverRpcs();
  console.log('\nAll flushSupabaseQueue acceptance checks passed.');
})().catch(err => {
  console.error('\nFAIL:', err && err.stack ? err.stack : err);
  process.exit(1);
});
