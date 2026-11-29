// Robustness: the core must never trap and every position it emits must be valid.
//   node test/fuzz.mjs <corpus-dir> [iterations]
// Feeds every prefix of every corpus file, random single-byte mutations, and random
// byte soup (incl. CRLF, tabs, emoji, lone surrogates) through the wasm module.
import fs from 'node:fs';
import path from 'node:path';
import { loadEngine } from './engine-node.mjs';

const here = path.dirname(new URL(import.meta.url).pathname);
const engine = loadEngine(path.join(here, '..', 'extension', 'just.wasm'));
const [corpus, iterArg] = process.argv.slice(2);
const iterations = Number(iterArg ?? 20000);

let seed = 0x9e3779b9;
const rand = () => ((seed = (seed * 1664525 + 1013904223) >>> 0) / 2 ** 32);
const pick = (s) => s[Math.floor(rand() * s.length)];
const ch = String.fromCharCode;
const ALPHABET = ['a', 'b', 'x', 'f', '_', '-', ' ', ' ', '\t', '\n', '\n', '\r\n', '\r', ':', ':=', '=', '(', ')', '[', ']', '{', '}', '{{', '}}', '{{{{',
  '"', "'", '`', '"""', "'''", '```', '\\', '#', '#!', '@', '-', '+', '*', '$', ',', '/', '&&', '||', '==', '!=', '=~', '!', '?',
  'if', 'else', 'set', 'alias', 'export', 'import', 'mod', 'shell', 'recipe', ch(0xe9), ch(0xd83d, 0xde00), ch(0xfeff), ch(0xd800), ch(0), '\\u{1F600}', '\\u{'];

let checked = 0;
function check(text, label) {
  let r;
  try { r = engine.analyze(text); }
  catch (e) { console.error('TRAP', label, JSON.stringify(text.slice(0, 200)), e.message); engine.reset(); process.exitCode = 1; return; }
  const lines = text.split('\n');
  const fail = (what) => { console.error('BAD', label, what, JSON.stringify(text.slice(0, 300))); process.exitCode = 1; };
  if (r.header[14] !== lines.length) fail(`line count ${r.header[14]}`);
  const lineLen = (l) => (lines[l] ?? '').length;
  let line = 0, col = 0;
  for (let i = 0; i < r.semantic.length; i += 5) {
    const dl = r.semantic[i], dc = r.semantic[i + 1], len = r.semantic[i + 2];
    if (dl) { line += dl; col = dc; } else col += dc;
    if (len === 0 || line >= lines.length || col + len > lineLen(line)) return fail(`semantic token ${line}:${col}+${len}`);
    if (i > 0 && dl === 0 && dc === 0) return fail('overlapping semantic tokens');
  }
  for (const d of r.diags) {
    if (d.line >= lines.length || d.endLine >= lines.length || d.col > lineLen(d.line) || d.endCol > lineLen(d.endLine)) return fail(`diag ${JSON.stringify(d)}`);
    if (d.endLine < d.line || (d.endLine === d.line && d.endCol < d.col)) return fail('inverted diag');
    if (!d.message) return fail('empty diag message');
  }
  for (let i = 0; i < r.refs.length; i += 6) {
    if (r.refs[i] >= lines.length || r.refs[i + 2] > lineLen(r.refs[i]) || r.refs[i + 2] <= r.refs[i + 1]) return fail('ref range');
    if (i && (r.refs[i] < r.refs[i - 6] || (r.refs[i] === r.refs[i - 6] && r.refs[i + 1] < r.refs[i - 5]))) return fail('refs unsorted');
  }
  const before = (l1, c1, l2, c2) => l1 < l2 || (l1 === l2 && c1 <= c2);
  const nEnts = r.ents.length / 20;
  for (let i = 0; i < r.ents.length; i += 20) {
    const e = r.ents.subarray(i, i + 20);
    const pos = (l, c) => l < lines.length && c <= lineLen(l);
    if (!pos(e[3], e[4]) || !pos(e[3], e[5]) || e[5] < e[4]) return fail('entity name range ' + Array.from(e.subarray(0, 6)));
    if (!pos(e[6], e[7]) || !pos(e[8], e[9]) || !before(e[6], e[7], e[8], e[9])) return fail('entity range');
    // VS Code's DocumentSymbol requires the name inside the full range
    if (!before(e[6], e[7], e[3], e[4]) || !before(e[3], e[5], e[8], e[9])) return fail('entity name outside range ' + Array.from(e.subarray(0, 10)));
    if (!pos(e[10], e[11]) || !pos(e[12], e[13]) || !before(e[10], e[11], e[12], e[13])) return fail('entity detail range');
    if (e[14] !== 0xffffffff && (!pos(e[14], e[15]) || !pos(e[16], e[17]) || !before(e[14], e[15], e[16], e[17]))) return fail('entity doc range');
    if (e[2] !== 0xffffffff && e[2] >= nEnts) return fail('entity parent');
    if (e[18] !== 0xffffffff && e[18] + e[19] > nEnts) return fail('entity children');
  }
  for (let i = 0; i < r.refs.length; i += 6) {
    if (r.refs[i + 3] !== 0xffffffff && r.refs[i + 3] >= nEnts) return fail('ref target');
  }
  for (let i = 0; i < r.folds.length; i += 3) if (r.folds[i] >= r.folds[i + 1] || r.folds[i + 1] >= lines.length) return fail('fold');
  checked++;
}

const files = corpus ? fs.readdirSync(corpus).filter((f) => f.endsWith('.just')).map((f) => fs.readFileSync(path.join(corpus, f), 'utf8')) : [];
const t0 = performance.now();
for (const text of files) {
  for (let n = 0; n <= text.length; n++) check(text.slice(0, n), 'prefix');
}
for (let k = 0; k < iterations; k++) {
  if (files.length && rand() < 0.6) {
    let t = pick(files);
    const edits = 1 + Math.floor(rand() * 4);
    for (let e = 0; e < edits; e++) {
      const at = Math.floor(rand() * (t.length + 1));
      const r = rand();
      if (r < 0.4) t = t.slice(0, at) + pick(ALPHABET) + t.slice(at);
      else if (r < 0.8) t = t.slice(0, at) + t.slice(at + 1 + Math.floor(rand() * 3));
      else t = t.slice(0, at) + pick(ALPHABET).repeat(1 + Math.floor(rand() * 300)) + t.slice(at);
    }
    check(t, 'mutation');
  } else {
    let t = '';
    const n = Math.floor(rand() * 200);
    for (let i = 0; i < n; i++) t += pick(ALPHABET);
    check(t, 'soup');
  }
}
// Pathological nesting: must report, not overflow the stack.
for (const s of ['x := ' + '('.repeat(100000), 'x := ' + '['.repeat(5000) + ']'.repeat(5000), 'x := ' + 'if a == b { '.repeat(3000),
  'x := ' + '!'.repeat(100000) + 'a', 'a:\n' + '\t'.repeat(1000) + 'x', ('\n' + ' '.repeat(10)).repeat(1000) + 'x']) check(s, 'nesting');
// Big input: memory must be reused, not grow across identical calls.
const big = files.join('\n').repeat(3);
check(big, 'big');
const p1 = engine.analyze(big).pages;
for (let i = 0; i < 20; i++) engine.analyze(big);
const p2 = engine.analyze(big).pages;
if (p2 !== p1) { console.error('memory grew across identical calls', p1, '->', p2); process.exitCode = 1; }
console.log(`checked ${checked} inputs in ${((performance.now() - t0) / 1000).toFixed(1)}s; big input ${big.length} chars, ${p2} wasm pages${process.exitCode ? ' — FAILURES' : ' — ok'}`);
