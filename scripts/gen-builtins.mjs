#!/usr/bin/env node
// Regenerates core/tables.odin and extension/builtins.json from a checkout of casey/just.
//   node scripts/gen-builtins.mjs <path-to-just-checkout>
// Function arities come from src/function.rs, settings from src/parser.rs, attributes
// from src/attribute.rs, constants from src/constants.rs, descriptions from README.md.
import fs from 'node:fs';
import path from 'node:path';

const root = path.resolve(path.dirname(new URL(import.meta.url).pathname), '..');
const just = process.argv[2];
if (!just) { console.error('usage: gen-builtins.mjs <path-to-just-checkout>'); process.exit(2); }
const read = (f) => fs.readFileSync(path.join(just, f), 'utf8');
const strip = (s) => { const i = s.indexOf('#[cfg(test)]\nmod tests'); return i > 0 ? s.slice(0, i) : s; };
const kebab = (s) => s.replace(/([a-z])([A-Z])/g, '$1-$2').toLowerCase();
const byName = (a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0);

// --- functions -------------------------------------------------------------
const ARITY = { Nullary: [0, 0], ValueNullary: [0, 0], Unary: [1, 1], ValueUnary: [1, 1], UnaryMap: [1, 1], UnaryToValue: [1, 1],
  ValueBinaryOpt: [1, 2], BinaryOptToValue: [1, 2], BinaryOptValueStrToValue: [1, 2], BinaryOptValueStr: [1, 2], UnaryPlus: [1, null],
  Binary: [2, 2], BinaryStrValue: [2, 2], ValueBinary: [2, 2], BinaryToValue: [2, 2], BinaryPlus: [2, null], Ternary: [3, 3] };
const functions = [...strip(read('src/function.rs')).matchAll(/^\s+"([a-z_0-9]+)" => (\w+)\(/gm)].map((m) => {
  if (!ARITY[m[2]]) throw new Error('unknown function kind ' + m[2]);
  return { name: m[1], min: ARITY[m[2]][0], max: ARITY[m[2]][1] };
});
// just also accepts `foo_dir` for `foo_directory` and `foo_dir_native` for
// `foo_directory_native`; the aliases become entries of their own so that every
// consumer does a plain lookup.
for (const f of [...functions]) {
  const m = f.name.match(/^(.*)_directory(_native)?$/);
  if (m) functions.push({ ...f, name: m[1] + '_dir' + (m[2] ?? ''), aliasOf: f.name });
}
functions.sort(byName);

// --- settings --------------------------------------------------------------
const parser = strip(read('src/parser.rs'));
const setFn = parser.slice(parser.indexOf('fn parse_set('), parser.indexOf('fn parse_set_string_literal'));
const boolPart = setFn.slice(0, setFn.indexOf('self.expect(ColonEquals)'));
const valuePart = setFn.slice(setFn.indexOf('self.expect(ColonEquals)'));
const settings = [];
for (const m of boolPart.matchAll(/Keyword::(\w+) =>/g)) settings.push({ name: kebab(m[1]), kind: 'bool' });
{
  const arms = [...valuePart.matchAll(/Keyword::(\w+) =>/g)];
  arms.forEach((m, i) => {
    const body = valuePart.slice(m.index, i + 1 < arms.length ? arms[i + 1].index : undefined);
    settings.push({ name: kebab(m[1]), kind: /parse_interpreter/.test(body) ? 'list' : 'value' });
  });
}
settings.sort(byName);

// --- attributes ------------------------------------------------------------
const attr = strip(read('src/attribute.rs'));
const attrEnum = attr.slice(attr.indexOf('pub(crate) enum Attribute'), attr.indexOf('impl AttributeKind'));
const attrNames = [...attrEnum.matchAll(/^  ([A-Z]\w*)/gm)].map((m) => m[1]);
const section = (fn) => attr.slice(attr.indexOf('fn ' + fn), attr.indexOf('\n  }\n', attr.indexOf('fn ' + fn)));
const variants = (src) => new Set([...src.matchAll(/Self::(\w+)/g)].map((m) => m[1]));
const range = {};
const ar = section('argument_range');
for (const m of ar.matchAll(/((?:\|?\s*Self::\w+\s*)+)=>\s*(\d+)\.\.=(\d+|usize::MAX)/g)) {
  for (const v of variants(m[1])) range[v] = [Number(m[2]), m[3] === 'usize::MAX' ? null : Number(m[3])];
}
const enablers = variants(section('is_enabler'));
const kwargs = variants(section('accepts_keyword_arguments'));
const repeatable = new Set([...attr.slice(attr.indexOf('fn repeatable'), attr.indexOf('fn repeatable') + 400).matchAll(/Attribute::(\w+)/g)].map((m) => m[1]));
const attributes = attrNames.map((n) => {
  if (!range[n]) throw new Error('no argument range for attribute ' + n);
  return { name: kebab(n), min: range[n][0], max: range[n][1], enabler: enablers.has(n), repeatable: repeatable.has(n), kwargs: kwargs.has(n) };
}).sort(byName);

// --- constants -------------------------------------------------------------
const constants = [...read('src/constants.rs').matchAll(/\("([A-Z_]+)", "((?:[^"\\]|\\.)*)", (?:None|Some\("(?:[^"\\]|\\.)*"\)), "([\d.]+)"\)/g)]
  .map((m) => ({ name: m[1], unix: m[2], since: m[3] }));

// --- docs from README ------------------------------------------------------
const lines = read('README.md').split('\n');
const clean = (s) => s.replace(/<sup>[^<]*<\/sup>/g, '').replace(/\[([^\]]+)\]\(#[^)]*\)/g, '$1').trim();
const fdocs = {};
{
  const cands = {};
  for (let i = 0; i < lines.length; i++) {
    const m = lines[i].match(/^(\s*)- `([a-z_0-9]+)\(([^`]*)\)`(?:<sup>[\d.a-z]+<\/sup>)?\s*(?:-\s*)?(.*)$/);
    if (!m) continue;
    let desc = m[4];
    for (let j = i + 1; j < lines.length && lines[j].trim() && !/^\s*- /.test(lines[j]) && lines[j].match(/^\s*/)[0].length > m[1].length; j++) desc += ' ' + lines[j].trim();
    (cands[m[2]] ??= []).push({ args: m[3], doc: clean(desc) });
  }
  const listy = (d) => /^(Applies to each|Returns the canonical|Evaluates to `condition`)/.test(d);
  for (const [n, cs] of Object.entries(cands)) {
    const best = [...cs].sort((a, b) => (listy(a.doc) - listy(b.doc)) || (b.args.length - a.args.length))[0];
    fdocs[n] = { signature: n + '(' + best.args + ')', doc: best.doc };
  }
}
const sdocs = {};
for (const l of lines.filter((l) => /^\| `[a-z-]+`(<sup>[^<]*<\/sup>)?\s*\|/.test(l))) {
  const c = l.split('|').map((s) => s.trim());
  sdocs[clean(c[1]).replace(/`/g, '')] = { type: c[2], default: c[3], doc: clean(c[4]) };
}
const adocs = {};
for (const l of lines.filter((l) => /^\| `\[[a-z-]+/.test(l))) {
  const c = l.split('|').map((s) => s.trim());
  const syntax = clean(c[1]).replace(/`/g, '');
  (adocs[syntax.match(/^\[([a-z-]+)/)[1]] ??= []).push({ syntax, appliesTo: c[2], doc: clean(c[3]) });
}
const constDoc = (c) => {
  if (c.name.startsWith('HEX')) return 'Hexadecimal digits: `"' + c.unix + '"`.';
  if (c.name === 'PATH_SEP') return 'Path separator: `"/"` on Unix, `"\\\\"` on Windows.';
  if (c.name === 'PATH_VAR_SEP') return 'Separator for `PATH`-like variables: `":"` on Unix, `";"` on Windows.';
  if (c.name === 'CLEAR') return 'ANSI escape sequence that clears the screen.';
  if (c.name === 'NORMAL') return 'ANSI escape sequence that resets all styles.';
  const pretty = c.name.replace(/^BG_/, '').toLowerCase();
  return c.name.startsWith('BG_') ? 'ANSI escape sequence for a ' + pretty + ' background.' : 'ANSI escape sequence for ' + pretty + ' text.';
};

const missing = [
  ...functions.filter((f) => !f.aliasOf && !fdocs[f.name]).map((f) => 'function ' + f.name),
  ...settings.filter((s) => !sdocs[s.name]).map((s) => 'setting ' + s.name),
  ...attributes.filter((a) => !adocs[a.name]).map((a) => 'attribute ' + a.name),
];
if (missing.length) console.warn('undocumented in README:', missing.join(', '));

const version = (read('Cargo.toml').match(/^version = "([^"]+)"/m) ?? [, '?'])[1];

// --- core/tables.odin ------------------------------------------------------
const q = JSON.stringify;
const odin = `package jcore

// Builtin tables, generated by scripts/gen-builtins.mjs from the just ${version} sources
// (src/function.rs, src/parser.rs, src/attribute.rs, src/constants.rs). Sorted by name
// for binary search. Used for colouring, hover, completion and warnings; never for hard
// errors, since the user's just may be older or newer than these tables.

Builtin_Function :: struct { name: string, min_args, max_args: u8 }
VARIADIC :: 255

BUILTIN_FUNCTIONS := [?]Builtin_Function{
${functions.map((f) => '\t{' + q(f.name) + ', ' + f.min + ', ' + (f.max ?? 'VARIADIC') + '},').join('\n')}
}

Setting_Kind :: enum u8 { Bool, Value, List }
Builtin_Setting :: struct { name: string, kind: Setting_Kind }

BUILTIN_SETTINGS := [?]Builtin_Setting{
${settings.map((s) => '\t{' + q(s.name) + ', .' + s.kind[0].toUpperCase() + s.kind.slice(1) + '},').join('\n')}
}

Attr_Flag :: enum u8 { Enabler, Repeatable, Keyword_Args }
Attr_Flags :: bit_set[Attr_Flag; u8]
Builtin_Attribute :: struct { name: string, min_args, max_args: u8, flags: Attr_Flags }

BUILTIN_ATTRIBUTES := [?]Builtin_Attribute{
${attributes.map((a) => '\t{' + q(a.name) + ', ' + a.min + ', ' + (a.max ?? 'VARIADIC') + ', {' + [a.enabler && '.Enabler', a.repeatable && '.Repeatable', a.kwargs && '.Keyword_Args'].filter(Boolean).join(', ') + '}},').join('\n')}
}

BUILTIN_CONSTANTS := [?]string{
${[...constants].sort(byName).map((c) => '\t' + q(c.name) + ',').join('\n')}
}

` + fs.readFileSync(path.join(root, 'scripts', 'tables-helpers.odin.txt'), 'utf8');
fs.writeFileSync(path.join(root, 'core', 'tables.odin'), odin);

// --- extension/builtins.json ------------------------------------------------
// Documentation for hover, completion and signature help. Loaded by extension.js.
const json = {
  generatedFrom: 'just ' + version + ' (src/*.rs and README.md), by scripts/gen-builtins.mjs',
  version,
  functions: functions.map((f) => {
    const d = fdocs[f.aliasOf ?? f.name];
    const signature = d ? f.name + d.signature.slice(d.signature.indexOf('(')) : f.name + '()';
    return { ...f, signature, doc: (f.aliasOf ? 'Alias for `' + f.aliasOf + '`. ' : '') + (d?.doc ?? '') };
  }),
  settings: settings.map((s) => ({ ...s, type: sdocs[s.name]?.type ?? '', default: sdocs[s.name]?.default ?? '', doc: sdocs[s.name]?.doc ?? '' })),
  attributes: attributes.map((a) => ({ name: a.name, min: a.min, max: a.max, forms: adocs[a.name] ?? [] })),
  constants: constants.map((c) => ({ name: c.name, doc: constDoc(c), since: c.since })),
};
fs.writeFileSync(path.join(root, 'extension', 'builtins.json'), JSON.stringify(json, null, 1) + '\n');
console.log(`generated ${functions.length} functions, ${settings.length} settings, ${attributes.length} attributes, ${constants.length} constants (just ${version})`);

// --- extension/syntaxes/just.tmLanguage.json ---------------------------------
// The grammar's builtin function and constant alternations (longest first).
{
  const grammarPath = path.join(root, 'extension', 'syntaxes', 'just.tmLanguage.json');
  const grammar = JSON.parse(fs.readFileSync(grammarPath, 'utf8'));
  const alt = (names) => [...names].sort((a, b) => b.length - a.length || (a < b ? -1 : 1)).join('|');
  for (const p of grammar.repository.expression.patterns) {
    if (p.name === 'support.function.builtin.just') p.match = '\\b(' + alt(functions.map((f) => f.name)) + ')(?=\\s*\\()';
    if (p.name === 'support.constant.just') p.match = '\\b(' + alt(constants.map((c) => c.name)) + ')\\b';
  }
  fs.writeFileSync(grammarPath, JSON.stringify(grammar, null, 2) + '\n');
}
