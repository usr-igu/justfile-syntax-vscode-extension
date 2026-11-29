// Extracts every justfile embedded in just's integration tests (tests/*.rs) into a
// directory, applying the same unindent the test harness applies.
//   node test/corpus.mjs <just-src> <out-dir>
import fs from 'node:fs';
import path from 'node:path';

export function unindent(text) {
  const lines = text.match(/[^\n]*\n|[^\n]+$/g) ?? [];
  const blank = (l) => /^[ \t\r\n]*$/.test(l);
  const indentation = (l) => l.match(/^[ \t]*/)[0];
  let common = null;
  for (const l of lines) {
    if (blank(l)) continue;
    const ind = indentation(l);
    if (common === null) common = ind;
    else { let i = 0; while (i < common.length && i < ind.length && common[i] === ind[i]) i++; common = common.slice(0, i); }
  }
  common ??= '';
  return lines.map((l, i) => {
    const b = blank(l), first = i === 0, last = i === lines.length - 1;
    if (b && !first && !last) return l.endsWith('\r\n') ? '\r\n' : '\n';
    if (b) return '';
    return l.slice(common.length);
  }).join('');
}

// Parse a Rust string literal starting at s[i]; returns [value, endIndex] or null.
function rustString(s, i) {
  if (s[i] === 'r') {
    let j = i + 1, hashes = 0;
    while (s[j] === '#') { hashes++; j++; }
    if (s[j] !== '"') return null;
    const close = '"' + '#'.repeat(hashes);
    const end = s.indexOf(close, j + 1);
    if (end < 0) return null;
    return [s.slice(j + 1, end), end + close.length];
  }
  if (s[i] !== '"') return null;
  let out = '', j = i + 1;
  while (j < s.length) {
    const c = s[j];
    if (c === '"') return [out, j + 1];
    if (c === '\\') {
      const n = s[j + 1];
      if (n === 'n') { out += '\n'; j += 2; }
      else if (n === 't') { out += '\t'; j += 2; }
      else if (n === 'r') { out += '\r'; j += 2; }
      else if (n === '0') { out += '\0'; j += 2; }
      else if (n === '\\' || n === '"' || n === "'") { out += n; j += 2; }
      else if (n === 'u') { const m = s.slice(j).match(/^\\u\{([0-9a-fA-F]+)\}/); out += String.fromCodePoint(parseInt(m[1], 16)); j += m[0].length; }
      else if (n === '\n') { j += 2; while (/[ \t\n]/.test(s[j])) j++; }
      else if (n === 'x') { out += String.fromCharCode(parseInt(s.slice(j + 2, j + 4), 16)); j += 4; }
      else { out += n; j += 2; }
    } else { out += c; j++; }
  }
  return null;
}

export function extract(justSrc) {
  const dir = path.join(justSrc, 'tests');
  const cases = [];
  for (const f of fs.readdirSync(dir).filter((f) => f.endsWith('.rs')).sort()) {
    const s = fs.readFileSync(path.join(dir, f), 'utf8');
    const re = /\.justfile\(\s*/g;
    let m, n = 0;
    while ((m = re.exec(s))) {
      const r = rustString(s, m.index + m[0].length);
      if (!r) continue;
      cases.push({ name: `${f.replace(/\.rs$/, '')}-${String(n++).padStart(3, '0')}`, text: unindent(r[0]) });
    }
  }
  return cases;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const [justSrc, out] = process.argv.slice(2);
  fs.mkdirSync(out, { recursive: true });
  const cases = extract(justSrc);
  for (const c of cases) fs.writeFileSync(path.join(out, c.name + '.just'), c.text);
  for (const f of ['justfile']) fs.copyFileSync(path.join(justSrc, f), path.join(out, 'just-repo-justfile.just'));
  for (const f of fs.readdirSync(path.join(justSrc, 'examples'))) {
    if (f.endsWith('.just') || f === 'justfile') fs.copyFileSync(path.join(justSrc, 'examples', f), path.join(out, 'example-' + f.replace(/\.just$/, '') + '.just'));
  }
  console.log(`wrote ${cases.length} cases to ${out}`);
}
