'use strict';
// End to end test for the Hemera JavaScript SDK (Node.js v18+).
const { spawn, spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');
const assert = require('assert');
const { HemeraClient, HemeraError } = require('./hemera_sdk.js');

const HERE = __dirname;
const REPO = path.dirname(path.dirname(HERE));
const EXE = path.join(REPO, 'hemera', 'hemera');

async function main() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'hemera_js_sdk_'));
  let proc = null, pass = 0, fail = 0;
  const check = (name, cond, detail) => {
    if (cond) { pass++; console.log('PASS:', name); }
    else { fail++; console.log('FAIL:', name, detail || ''); }
  };
  try {
    spawnSync(EXE, ['--root', root, 'init'], { stdio: 'ignore' });
    proc = spawn(EXE, ['--root', root, 'daemon'], { stdio: 'ignore' });
    const h = new HemeraClient(root);
    for (let i = 0; i < 100; i++) {
      try { if ((await h.ping()) === 'pong') break; } catch {}
      await new Promise((r) => setTimeout(r, 50));
    }
    check('SDK ping', (await h.ping()) === 'pong');
    const c = await h.create('counter1', { adapter: 'builtin:counter' });
    check('SDK create', c.name === 'counter1');
    const sb = await h.sendBatch('counter1', [['inc', { by: 5 }], ['emit', { event: 'paid', amount: 10 }]]);
    check('SDK sendBatch', sb.queued === 2);
    const run = await h.run('counter1');
    check('SDK run', run.processed === 2 && JSON.parse(run.reply).emitted === true);
    const ob = await h.outbox('counter1');
    check('SDK outbox deterministic key', ob.length === 1 && ob[0].idempotency_key === 'counter1:2:0' && ob[0].status === 'pending');
    await h.ackOutbox('counter1', ob[0].id);
    check('SDK outbox ack', (await h.outbox('counter1'))[0].status === 'done');
    await h.create('notes1', { adapter: 'builtin:notes' });
    const big = 'A'.repeat(300000);
    await h.sendBatch('notes1', [['add', { text: big }]]);
    const r2 = await h.run('notes1');
    const rep = JSON.parse(r2.reply);
    check('SDK chunked request + reply 300KB', rep.count === 1 && rep.added.length === 300000);
    const cb = await h.createBatch('w', 5, 'builtin:counter');
    check('SDK createBatch', cb.created === 5);
    const sm = await h.sendMany([0, 1, 2, 3, 4].map((i) => [`w${i}`, 'inc', { by: i + 1 }]));
    check('SDK sendMany', sm.queued === 5);
    const rr = await h.runAll();
    const counts = rr.filter((x) => x.processed > 0).map((x) => JSON.parse(x.reply).count).sort((a, b) => a - b);
    check('SDK runAll', JSON.stringify(counts) === JSON.stringify([1, 2, 3, 4, 5]), counts);
    await h.create('echo1', { adapter: 'builtin:echo' });
    await h.schedule('echo1', 0, 'tick', '{"t":1}');
    await h.tick();
    const r3 = await h.run('echo1');
    check('SDK timer fires', r3.processed === 1 && JSON.parse(r3.reply).t === 1);
    const v = await h.verify();
    check('SDK verify clean', v.ok === true && v.errors === 0);
    const comp = await h.compact();
    check('SDK compact', comp.checked >= 1);
    const g = await h.gc();
    check('SDK gc', 'removed' in g);
    try { await h.inspect('does_not_exist'); check('SDK error mapping', false); }
    catch (e) { check('SDK error mapping', e instanceof HemeraError && e.code === 'E_NOT_FOUND', e.code); }
    console.log(`JS SDK SUMMARY: passed=${pass} failed=${fail}`);
    process.exitCode = fail === 0 ? 0 : 1;
  } finally {
    if (proc) proc.kill('SIGKILL');
    await new Promise((r) => setTimeout(r, 200));
    fs.rmSync(root, { recursive: true, force: true });
  }
}
main().catch((e) => { console.error(e); process.exit(1); });
