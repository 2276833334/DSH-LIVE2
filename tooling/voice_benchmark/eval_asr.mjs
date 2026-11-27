#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';

function normalizeText(text) {
  return String(text ?? '')
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]/gu, '');
}

function editDistance(a, b) {
  const m = a.length;
  const n = b.length;
  const prev = Array.from({ length: n + 1 }, (_, j) => j);
  const curr = new Array(n + 1).fill(0);
  for (let i = 1; i <= m; i++) {
    curr[0] = i;
    for (let j = 1; j <= n; j++) {
      const cost = a[i - 1] === b[j - 1] ? 0 : 1;
      curr[j] = Math.min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost);
    }
    for (let j = 0; j <= n; j++) prev[j] = curr[j];
  }
  return prev[n];
}

function summarize(rows) {
  let totalChars = 0;
  let totalEdits = 0;
  let intentChecked = 0;
  let intentHit = 0;
  let echoTotal = 0;
  let echoFalseInterrupt = 0;

  for (const r of rows) {
    const gold = normalizeText(r.goldText);
    const hyp = normalizeText(r.rawText);
    if (gold.length > 0) {
      totalChars += gold.length;
      totalEdits += editDistance(gold, hyp);
    }
    if (r.expectedAction) {
      intentChecked++;
      if (r.action === r.expectedAction) intentHit++;
      if (r.expectedAction === 'echo') {
        echoTotal++;
        if (r.action !== 'echo') echoFalseInterrupt++;
      }
    }
  }
  return {
    count: rows.length,
    cer: totalChars > 0 ? (totalEdits / totalChars) : null,
    intentAcc: intentChecked > 0 ? (intentHit / intentChecked) : null,
    echoFalseRate: echoTotal > 0 ? (echoFalseInterrupt / echoTotal) : null,
  };
}

function fmtPct(v) {
  return v == null ? 'N/A' : `${(v * 100).toFixed(2)}%`;
}

function main() {
  const file = process.argv[2];
  if (!file) {
    console.error('Usage: node eval_asr.mjs <samples.jsonl>');
    process.exit(1);
  }
  const abs = path.resolve(file);
  const lines = fs.readFileSync(abs, 'utf8').split(/\r?\n/).filter((l) => l.trim().length > 0);
  const rows = lines.map((line) => JSON.parse(line));

  const overall = summarize(rows);
  console.log('# DSH Go Voice ASR Benchmark Report\n');
  console.log(`- Samples: **${overall.count}**`);
  console.log(`- Overall CER: **${fmtPct(overall.cer)}**`);
  console.log(`- Intent Accuracy: **${fmtPct(overall.intentAcc)}**`);
  console.log(`- Echo False-Interrupt Rate: **${fmtPct(overall.echoFalseRate)}**\n`);

  const groups = new Map();
  for (const r of rows) {
    const key = `${r.routeOut ?? 'unknown'} | ${r.env ?? 'default'} | AEC:${r.echoCancelled ?? 'unknown'}`;
    if (!groups.has(key)) groups.set(key, []);
    groups.get(key).push(r);
  }
  console.log('| Slice (Route \\| Env \\| AEC) | Samples | CER | Intent Acc | Echo False-Int |');
  console.log('| :--- | :---: | :---: | :---: | :---: |');
  for (const [key, list] of groups.entries()) {
    const s = summarize(list);
    console.log(`| ${key} | ${s.count} | ${fmtPct(s.cer)} | ${fmtPct(s.intentAcc)} | ${fmtPct(s.echoFalseRate)} |`);
  }
}

main();
