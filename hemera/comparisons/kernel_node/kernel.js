#!/usr/bin/env node
// Language/runtime benchmark kernel: same workload as kernel_blood, kernel_rust,
// kernel_python. Reads N events from a TSV file (kind<TAB>value), applies
// counter/notes state, appends JSON state to journal.log + fdatasync, writes
// meta.json atomically (temp + rename), prints one-line JSON result.
"use strict";
const fs = require("fs");
const path = require("path");

function main() {
  const args = process.argv.slice(2);
  if (args.length < 3) {
    console.error("usage: node kernel.js <counter|notes> <events.tsv> <outdir>");
    process.exit(2);
  }
  const [mode, evpath, outdir] = args;
  const t0 = process.hrtime.bigint();
  let data;
  try {
    data = fs.readFileSync(evpath);
  } catch (e) {
    console.error("cannot read events: " + e);
    process.exit(1);
  }
  let count = 0;
  let state;
  if (mode === "counter") {
    let value = 0;
    let cur = 0;
    for (let i = 0; i < data.length; i++) {
      const b = data[i];
      if (b === 9) { cur = 0; count++; }
      else if (b === 10) { value += cur; cur = 0; }
      else if (b >= 48 && b <= 57) { cur = cur * 10 + (b - 48); }
    }
    state = '{"count":' + value + '}';
  } else {
    const notes = [];
    let i = 0;
    const n = data.length;
    while (i < n) {
      while (i < n && data[i] !== 9) i++;
      if (i >= n) break;
      i++;
      count++;
      const start = i;
      while (i < n && data[i] !== 10) i++;
      let end = i;
      if (end > start && data[end - 1] === 13) end--;
      notes.push(data.toString("utf8", start, end));
      i++;
    }
    state = JSON.stringify({ notes });
  }
  const jfd = fs.openSync(path.join(outdir, "journal.log"), "a");
  fs.writeSync(jfd, state + "\n");
  if (process.env.KERNEL_NOSYNC !== "1") fs.fdatasyncSync(jfd);
  fs.closeSync(jfd);
  const tmp = path.join(outdir, "meta.json.tmp");
  fs.writeFileSync(tmp, state);
  fs.renameSync(tmp, path.join(outdir, "meta.json"));
  const us = Number((process.hrtime.bigint() - t0) / 1000n);
  process.stdout.write(JSON.stringify({
    lang: "node", mode, events: count, elapsed_us: us, output_bytes: Buffer.byteLength(state)
  }) + "\n");
}
main();
