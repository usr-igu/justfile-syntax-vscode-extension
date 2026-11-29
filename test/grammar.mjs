// TextMate grammar test, using the same engine as VS Code (vscode-textmate +
// oniguruma). The shell grammar is taken from a local VS Code install when present,
// so the recipe-body embedding is exercised too. Test-only dependencies live in .build/npm:
//   just test-grammar
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';

const here = path.dirname(new URL(import.meta.url).pathname);
const root = path.join(here, '..');
const require = createRequire(path.join(root, '.build', 'npm', 'package.json'));
let vsctm, oniguruma;
try {
  vsctm = require('vscode-textmate');
  oniguruma = require('vscode-oniguruma');
} catch {
  console.error('grammar: vscode-textmate is not installed; run: just test-grammar');
  process.exit(1);
}
const wasm = fs.readFileSync(path.join(path.dirname(require.resolve('vscode-oniguruma')), 'onig.wasm'));
await oniguruma.loadWASM(wasm.buffer.slice(wasm.byteOffset, wasm.byteOffset + wasm.byteLength));

const SHELL_CANDIDATES = [
  '/usr/share/code/resources/app/extensions/shellscript/syntaxes/shell-unix-bash.tmLanguage.json',
  '/usr/lib/code/extensions/shellscript/syntaxes/shell-unix-bash.tmLanguage.json',
  '/Applications/Visual Studio Code.app/Contents/Resources/app/extensions/shellscript/syntaxes/shell-unix-bash.tmLanguage.json',
];
const shellPath = SHELL_CANDIDATES.find((p) => fs.existsSync(p));

const registry = new vsctm.Registry({
  onigLib: Promise.resolve({ createOnigScanner: (s) => new oniguruma.OnigScanner(s), createOnigString: (s) => new oniguruma.OnigString(s) }),
  loadGrammar: async (scope) => {
    if (scope === 'source.just') return vsctm.parseRawGrammar(fs.readFileSync(path.join(root, 'extension/syntaxes/just.tmLanguage.json'), 'utf8'), 'just.json');
    if (scope === 'source.shell' && shellPath) return vsctm.parseRawGrammar(fs.readFileSync(shellPath, 'utf8'), shellPath);
    return null;
  },
});
const grammar = await registry.loadGrammar('source.just');

function tokenize(text) {
  let state = vsctm.INITIAL;
  return text.split('\n').map((line) => {
    const r = grammar.tokenizeLine(line, state);
    state = r.ruleStack;
    return { line, tokens: r.tokens };
  });
}

let failures = 0, passes = 0;
// Checks the scopes of the token covering the first character of 'needle' on 'line'
// (or 'needle' itself when it is a number: a column).
function expectScope(lines, line, needle, scope, not = false) {
  const L = lines[line];
  const col = typeof needle === 'number' ? needle : L.line.indexOf(needle);
  const t = col < 0 ? undefined : L.tokens.find((x) => x.startIndex <= col && col < x.endIndex);
  const has = !!t && t.scopes.some((s) => s.startsWith(scope));
  if (!t || has === not) {
    failures++;
    console.error(`FAIL ${line + 1}:${col + 1} '${needle}': expected ${not ? 'no ' : ''}${scope}; got ${t ? t.scopes.join(' ') : '(no token)'}`);
  } else passes++;
}

const src = [
  '# comment',                                   // 0
  "set shell := ['bash', '-cu']",                // 1
  'export FOO := "a\\nb" + x\'raw\'',           // 2
  "alias b := build",                            // 3
  "[group('dev'), private]",                     // 4
  "build target='debug' *args: (dep 'a') && post # trailing", // 5
  '    echo "building {{ target }} {{{{x}}" $HOME', // 6
  '    @-cargo build {{ if target == "release" { "--release" } else { "" } }}', // 7
  '',                                            // 8
  '    echo still body',                         // 9
  "after := f'{{ os() }}-{{ HEX }}'",            // 10
  'mod? tools "tools.just"',                     // 11
  'greet(name) := "hi " + name',                 // 12
  'dep x:',                                      // 13
  '  #!/usr/bin/env bash',                       // 14
  '  echo {{x}}',                                // 15
  'post:',                                       // 16
].join('\n');

const t = tokenize(src);
expectScope(t, 0, '# comment', 'comment.line');
expectScope(t, 1, 'set', 'keyword.other.set');
expectScope(t, 1, 'shell', 'support.type.property-name');
expectScope(t, 1, 'bash', 'string.quoted.single');
expectScope(t, 2, 'export', 'storage.modifier');
expectScope(t, 2, 'FOO', 'variable.other.definition');
expectScope(t, 2, '\\n', 'constant.character.escape');
expectScope(t, 2, "x'raw", 'storage.type.string');
expectScope(t, 2, "raw", 'string.quoted.single.raw');
expectScope(t, 3, 'alias', 'keyword.other.alias');
expectScope(t, 3, 'build', 'entity.name.function.recipe');
expectScope(t, 4, 'group', 'entity.name.function.decorator');
expectScope(t, 4, 'dev', 'string.quoted.single');
expectScope(t, 4, 'private', 'entity.name.function.decorator');
expectScope(t, 5, 'build', 'entity.name.function.recipe');
expectScope(t, 5, 'target', 'variable.parameter');
expectScope(t, 5, 'debug', 'string.quoted.single');
expectScope(t, 5, '*', 'keyword.operator.variadic');
expectScope(t, 5, 'dep', 'entity.name.function.recipe');
expectScope(t, 5, 'post', 'entity.name.function.recipe');
expectScope(t, 5, '# trailing', 'comment.line');
expectScope(t, 6, 'target', 'meta.interpolation.just');
expectScope(t, 6, 'target', 'variable.other');
expectScope(t, 6, '{{{{', 'constant.character.escape.interpolation');
expectScope(t, 6, 'echo', 'meta.embedded.block.shellscript.just');
expectScope(t, 7, '@-', 'keyword.operator.prefix');
expectScope(t, 7, 'if', 'keyword.control.conditional');
expectScope(t, 7, '--release', 'string.quoted.double.just');
expectScope(t, 9, 'still body', 'meta.embedded.block.shellscript.just');
expectScope(t, 10, 'after', 'variable.other.definition');
expectScope(t, 10, 'after', 'meta.embedded', true);
expectScope(t, 10, 'os', 'support.function.builtin');
expectScope(t, 10, 'HEX', 'support.constant');
expectScope(t, 10, '-{{', 'string.quoted.single.format');
expectScope(t, 11, 'mod', 'keyword.control.import');
expectScope(t, 11, 'tools', 'entity.name.namespace');
expectScope(t, 12, 'greet', 'entity.name.function');
expectScope(t, 12, 'name', 'variable.parameter');
expectScope(t, 13, 'dep', 'entity.name.function.recipe');
expectScope(t, 13, 'x', 'variable.parameter');
expectScope(t, 14, '#!/usr/bin/env bash', 'comment.line.shebang');
expectScope(t, 15, 'x', 'meta.interpolation.just');
expectScope(t, 16, 'post', 'entity.name.function.recipe');
expectScope(t, 16, 'post', 'meta.embedded', true);
if (shellPath) {
  expectScope(t, 6, 'building', 'string.quoted.double.shell');
  expectScope(t, 6, 'target', 'meta.interpolation.just'); // {{ }} inside a shell string
  expectScope(t, 6, 'HOME', 'variable.other');
  expectScope(t, 9, 'echo', 'support.function.builtin.shell');
}

console.log(`grammar: ${passes} passed, ${failures} failed${shellPath ? '' : ' (shell grammar not found: embedding untested)'}`);
process.exitCode = failures ? 1 : 0;
