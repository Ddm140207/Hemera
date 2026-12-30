'use strict';
// Official Hemera JavaScript/TypeScript compatible SDK (Node.js standard library).
const fs = require('fs');
const net = require('net');
const os = require('os');
const path = require('path');

const CHUNK_THRESHOLD = 262144;
const CHUNK_RAW = 49152;

class HemeraError extends Error {
  constructor(code, message) {
    super(`[${code}] ${message}`);
    this.code = code;
    this.serverMessage = message;
  }
}

class HemeraClient {
  constructor(root = process.env.HEMERA_HOME || path.join(os.homedir(), '.hemera'),
              { authToken = process.env.HEMERA_AUTH_TOKEN || '', timeout = 60000 } = {}) {
    this.root = root;
    this.authToken = authToken;
    this.timeout = timeout;
    this.nextId = 0;
  }
  _auth() {
    if (this.authToken) return this.authToken;
    try { return fs.readFileSync(path.join(this.root, 'auth.token'), 'utf8').trim(); }
    catch { return ''; }
  }
  _connect() {
    return new Promise((resolve, reject) => {
      let sock;
      let token = '';
      if (process.platform === 'win32') {
        const [port, tok] = fs.readFileSync(path.join(this.root, 'hemerad.addr'), 'utf8').trim().split(':');
        token = tok;
        sock = net.createConnection({ host: '127.0.0.1', port: Number(port) });
      } else {
        sock = net.createConnection(path.join(this.root, 'hemerad.sock'));
      }
      const timer = setTimeout(() => { sock.destroy(); reject(new Error('connect timeout')); }, this.timeout);
      sock.once('connect', () => { clearTimeout(timer); resolve({ sock, token }); });
      sock.once('error', (e) => { clearTimeout(timer); reject(e); });
    });
  }
  _encode(wire) {
    const raw = Buffer.from(wire, 'utf8');
    if (raw.length <= CHUNK_THRESHOLD) return raw;
    const chunks = [];
    for (let i = 0; i < raw.length; i += CHUNK_RAW) chunks.push(raw.subarray(i, i + CHUNK_RAW));
    const header = Buffer.from(`__HEMERA_CHUNKED__ ${chunks.length} ${raw.length}\n`, 'ascii');
    return Buffer.concat([header, ...chunks.map((c) => Buffer.concat([Buffer.from(c.toString('base64') + '\n', 'ascii')]))]);
  }
  _decode(buf) {
    const text = buf.toString('utf8');
    if (text.startsWith('__HEMERA_CHUNKED__ ')) {
      const nl = text.indexOf('\n');
      const out = [];
      for (const line of text.slice(nl + 1).split(/\r?\n/)) {
        if (line.trim()) out.push(Buffer.from(line.trim(), 'base64'));
      }
      return JSON.parse(Buffer.concat(out).toString('utf8'));
    }
    return JSON.parse(text.trim().split('\n')[0]);
  }
  async call(method, { name = '', payload = '', flag = '', kind = '', manifest = '' } = {}) {
    const { sock, token } = await this._connect();
    this.nextId += 1;
    const req = { id: this.nextId, method, name, manifest, kind, payload, flag,
                  token, auth: this._auth(), replica: '' };
    const wire = JSON.stringify(req) + '\n';
    return new Promise((resolve, reject) => {
      const chunks = [];
      let done = false;
      const finish = (err, value) => { if (done) return; done = true; clearTimeout(timer); sock.destroy(); err ? reject(err) : resolve(value); };
      const timer = setTimeout(() => finish(new Error('request timeout')), this.timeout);
      sock.on('data', (c) => chunks.push(c));
      sock.on('end', () => {
        try {
          const text = Buffer.concat(chunks).toString('utf8');
          if (!text) return finish(new Error('daemon closed without responding'));
          const resp = this._decode(Buffer.from(text, 'utf8'));
          if (!resp.ok) return finish(new HemeraError(resp.error || 'E_UNKNOWN', resp.message || 'request failed'));
          finish(null, resp.result || '');
        } catch (e) { finish(e); }
      });
      sock.on('error', (e) => finish(e));
      sock.write(this._encode(wire));
    });
  }
  async callJson(method, opts = {}) { const r = await this.call(method, { ...opts, flag: 'json' }); return r ? JSON.parse(r) : null; }
  async ping() { return this.call('ping'); }
  async create(name, { adapter = 'builtin:notes', command = '', fidelity = null, ...extra } = {}) {
    const manifest = { name, adapter, ...extra };
    if (command) manifest.command = command;
    if (fidelity) { manifest.fidelity_require = fidelity; manifest.fallback = fidelity; }
    return this.callJson('actor.create', { name, manifest: JSON.stringify(manifest) });
  }
  async inspect(name) { return this.callJson('actor.inspect', { name }); }
  async listActors() { return this.callJson('actor.list'); }
  async send(name, kind, payload = '') { return this.callJson('actor.send', { name, kind, payload }); }
  async sendBatch(name, events, chunkBytes = 1500000) {
    const lines = events.map(([kind, payload]) => `${kind}\t${typeof payload === 'string' ? payload : JSON.stringify(payload)}`);
    let total = 0, requests = 0, buf = [], size = 0;
    const flush = async () => { if (!buf.length) return; await this.call('actor.send_batch', { name, payload: buf.join('\n') + '\n' }); requests++; buf = []; size = 0; };
    for (const line of lines) { total++; if (size + line.length + 2 > chunkBytes && buf.length) await flush(); buf.push(line); size += line.length + 2; }
    await flush();
    return { queued: total, requests };
  }
  async run(name) { return this.callJson('actor.run', { name }); }
  async runAll() { return this.callJson('actors.run_batch', { name: '*' }); }
  async createBatch(prefix, count, adapter = 'builtin:notes') { return this.callJson('actors.create_batch', { name: prefix, kind: adapter, payload: String(count) }); }
  async sendMany(events, chunkBytes = 1500000) {
    const lines = events.map(([actor, kind, payload]) => `${actor}\t${kind}\t${typeof payload === 'string' ? payload : JSON.stringify(payload)}`);
    let total = 0, requests = 0, buf = [], size = 0;
    const flush = async () => { if (!buf.length) return; await this.call('actors.send_batch', { payload: buf.join('\n') + '\n' }); requests++; buf = []; size = 0; };
    for (const line of lines) { total++; if (size + line.length + 2 > chunkBytes && buf.length) await flush(); buf.push(line); size += line.length + 2; }
    await flush();
    return { queued: total, requests };
  }
  async schedule(name, delayMs, kind = 'timer', payload = '{}') { return this.callJson('actor.timer.set', { name, manifest: String(delayMs), kind, payload }); }
  async timers(name) { return this.callJson('actor.timer.list', { name }); }
  async tick() { return this.callJson('actors.tick'); }
  async outbox(name) { return this.callJson('actor.outbox', { name }); }
  async ackOutbox(name, id) { return this.callJson('actor.outbox.ack', { name, payload: String(id) }); }
  async dlq(name) { return this.callJson('actor.dlq', { name }); }
  async deadletter(name) { return this.callJson('actor.deadletter', { name }); }
  async verify() { return this.callJson('admin.verify'); }
  async compact() { return this.callJson('admin.compact'); }
  async gc() { return this.callJson('admin.gc'); }
  async metrics() { return this.callJson('metrics'); }
  async doctor() { return this.callJson('doctor'); }
}

module.exports = { HemeraClient, HemeraError };
