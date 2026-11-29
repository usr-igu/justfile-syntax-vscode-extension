// Differential test against the real `just` binary.
//   node test/differential.mjs <corpus-dir> [--verbose]
// For every corpus file:
//   * just accepts it            -> we must report zero errors          (false positives)
//   * just rejects it at line L  -> report whether we flag an error on L (lex/parse
//     errors should match; resolver errors such as undefined variables are out of scope)
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { loadEngine } from './engine-node.mjs';

const here = path.dirname(new URL(import.meta.url).pathname);
const engine = loadEngine(path.join(here, '..', 'extension', 'just.wasm'));
const [corpus, ...flags] = process.argv.slice(2);
const verbose = flags.includes('--verbose');
const work = fs.mkdtempSync(path.join(os.tmpdir(), 'just-diff-'));

const files = fs.readdirSync(corpus).filter((f) => f.endsWith('.just')).sort();
const falsePositives = [], matched = [], missed = [], wrongLine = [];
// Undefined-name warnings (synthesized by the extension from unresolved variable/recipe
// refs in files without imports) are checked against just too.
const undefFalse = [], undefFound = [], undefMissed = [];
const unresolved = (a) => {
  const out = [];
  for (let i = 0; i < a.refs.length; i += 6) {
    const ns = a.refs[i + 4] & 0xff, flags = (a.refs[i + 4] >>> 8) & 0xff;
    if ((ns === 0 || ns === 1) && flags & 2) out.push({ line: a.refs[i], col: a.refs[i + 1] });
  }
  return a.header[13] & 1 ? [] : out;
};
let accepted = 0;
for (const f of files) {
  const text = fs.readFileSync(path.join(corpus, f), 'utf8');
  const jf = path.join(work, 'justfile');
  fs.writeFileSync(jf, text);
  const r = spawnSync('just', ['--unstable', '--justfile', jf, '--working-directory', work, '--summary'], { encoding: 'utf8', timeout: 10000, env: { ...process.env, NO_COLOR: '1' } });
  const analysis = engine.analyze(text);
  const ours = analysis.diags.filter((d) => d.severity === 1);
  const undef = unresolved(analysis);
  if (r.status === 0) {
    accepted++;
    if (ours.length) falsePositives.push({ f, ours });
    if (undef.length) undefFalse.push({ f, undef, text: undef.map((u) => text.split('\n')[u.line]) });
    continue;
  }
  const err = (r.stderr || '').split('\n')[0];
  if (/not defined|unknown dependency|undefined/i.test(err)) {
    const l = (r.stderr || '').match(/——▶ [^\n]*?:(\d+):/);
    if (l && undef.some((u) => u.line === Number(l[1]) - 1)) undefFound.push(f);
    else undefMissed.push({ f, err });
  }
  const loc = (r.stderr || '').match(/——▶ [^\n]*?:(\d+):(\d+)/);
  if (!loc) continue; // not a source error (missing import, I/O, ...)
  const line = Number(loc[1]) - 1;
  if (ours.some((d) => d.line === line)) matched.push(f);
  else if (ours.length) wrongLine.push({ f, err, line: line + 1, ours });
  else missed.push({ f, err, line: line + 1 });
}

const show = (d) => d.map((x) => `${x.line + 1}:${x.col + 1} ${x.message}`).join(' | ');
console.log(`files: ${files.length}, accepted by just: ${accepted}`);
console.log(`false positives (just ok, we error): ${falsePositives.length}`);
for (const x of falsePositives) console.log(`  FP ${x.f}: ${show(x.ours)}`);
console.log(`just error, same line flagged: ${matched.length}`);
console.log(`just error, we flag a different line: ${wrongLine.length}`);
if (verbose) for (const x of wrongLine) console.log(`  WL ${x.f}: just ${x.line}: ${x.err} || ours: ${show(x.ours)}`);
console.log(`just error, we report nothing: ${missed.length}`);
if (verbose) for (const x of missed) console.log(`  MISS ${x.f}: just ${x.line}: ${x.err}`);
console.log(`undefined names: ${undefFalse.length} false warnings, ${undefFound.length} found where just reports them, ${undefMissed.length} not found`);
for (const x of undefFalse) console.log(`  UNDEF-FP ${x.f}: ${x.undef.map((u, i) => (u.line + 1) + ':' + (u.col + 1) + ' ' + JSON.stringify(x.text[i].trim())).join(' | ')}`);
if (verbose) for (const x of undefMissed) console.log(`  UNDEF-MISS ${x.f}: ${x.err}`);
fs.rmSync(work, { recursive: true, force: true });
process.exitCode = falsePositives.length || undefFalse.length ? 1 : 0;
