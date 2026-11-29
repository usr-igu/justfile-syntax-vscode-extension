// Extension-host smoke test: runs inside a real VS Code with the extension loaded.
// The workspace folder (first argument to code) receives the test files and report.json.
//   just test-host
const vscode = require('vscode');

const SRC = [
  "set shell := ['bash', '-cu']",          // 0
  'version := "1.0"',                       // 1
  'greeting := "hello world" # a comment here', // 2
  '',                                       // 3
  '# Build the project',                    // 4
  "[group('dev')]",                         // 5
  'build target="debug": (dep version)',    // 6
  '    echo {{ target }} {{ uppercase(version) }}', // 7
  '',                                       // 8
  'dep x:',                                 // 9
  '    echo {{ x }} {{ nope }}',            // 10
  '',                                       // 11
  'alias b := build',                       // 12
  '',                                       // 13
  'broken := (',                            // 14
].join('\n');
const LINES = SRC.split('\n');
/** position of the first character of needle on line (plus offset) */
const at = (line, needle, offset = 0) => new vscode.Position(line, LINES[line].indexOf(needle) + offset);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const text = (hovers) => (hovers || []).flatMap((h) => h.contents.map((c) => c.value || String(c))).join('\n');
// word-based suggestions (kind Text) come from the editor, not from this extension
const labels = (list) => (list ? list.items.filter((i) => i.kind !== vscode.CompletionItemKind.Text).map((i) => (typeof i.label === 'string' ? i.label : i.label.label)) : []);

async function diagnosticsOf(uri) {
  let d = [];
  for (let i = 0; i < 50 && !d.length; i++) { await sleep(100); d = vscode.languages.getDiagnostics(uri); }
  return d;
}

async function run() {
  const checks = [];
  const check = (name, ok, info) => checks.push({ name, ok: !!ok, info });
  const ws = vscode.workspace.workspaceFolders[0].uri;
  const enc = new TextEncoder();
  try {
    // With --extensionDevelopmentKind=web the extension runs in the web worker host while
    // this test runs in the node host: it is then invisible here, and is reached only
    // through the provider commands below (which go through the main thread).
    const web = typeof process !== 'undefined' && process.env.JUST_HOST_KIND === 'web';
    const ext = vscode.extensions.getExtension('local.justfile-syntax');
    check(web ? 'extension not in the node host' : 'extension found', web ? !ext : ext);
    const justfile = vscode.Uri.joinPath(ws, 'justfile');
    const other = vscode.Uri.joinPath(ws, 'tasks.just');
    await vscode.workspace.fs.writeFile(justfile, enc.encode(SRC));
    await vscode.workspace.fs.writeFile(other, enc.encode(SRC));
    const doc = await vscode.workspace.openTextDocument(justfile);
    const doc2 = await vscode.workspace.openTextDocument(other);
    await vscode.window.showTextDocument(doc);
    check('justfile language', doc.languageId === 'just', doc.languageId);
    check('*.just language', doc2.languageId === 'just', doc2.languageId);
    const uri = doc.uri;
    const P = (l, c) => new vscode.Position(l, c);
    if (ext) { await ext.activate(); check('activated', ext.isActive); }
    let symbols = [];
    for (let i = 0; i < 100 && !(symbols && symbols.length); i++) {
      symbols = await vscode.commands.executeCommand('vscode.executeDocumentSymbolProvider', uri);
      if (!(symbols && symbols.length)) await sleep(100);
    }
    const names = (symbols || []).map((s) => s.name);
    check('outline', ['shell', 'version', 'greeting', 'build', 'dep', 'b', 'broken'].every((n) => names.includes(n)), names);
    const build = (symbols || []).find((s) => s.name === 'build');
    check('outline params', build && build.children.some((c) => c.name === 'target'), build && build.children.map((c) => c.name));

    const sem = await vscode.commands.executeCommand('vscode.provideDocumentSemanticTokens', uri);
    check('semantic tokens', sem && sem.data.length > 20, sem && sem.data.length);

    const def = await vscode.commands.executeCommand('vscode.executeDefinitionProvider', uri, at(6, 'version'));
    const d0 = def && def[0], dr = d0 && (d0.range || d0.targetRange);
    check('definition', dr && dr.start.line === 1, dr);
    const refs = await vscode.commands.executeCommand('vscode.executeReferenceProvider', uri, P(1, 1));
    check('references', refs && refs.length === 3, refs && refs.map((r) => r.range.start.line));
    const edit = await vscode.commands.executeCommand('vscode.executeDocumentRenameProvider', uri, P(1, 1), 'ver');
    check('rename', edit && edit.get(uri).length === 3, edit && edit.get(uri).length);

    const h1 = text(await vscode.commands.executeCommand('vscode.executeHoverProvider', uri, at(7, 'uppercase')));
    check('hover builtin', /uppercase\(s\)/.test(h1), h1.slice(0, 120));
    const h2 = text(await vscode.commands.executeCommand('vscode.executeHoverProvider', uri, at(6, 'build')));
    check('hover recipe with doc', /Build the project/.test(h2), h2.slice(0, 120));
    const h3 = text(await vscode.commands.executeCommand('vscode.executeHoverProvider', uri, at(0, 'shell')));
    check('hover setting', /shell/.test(h3) && h3.length > 30, h3.slice(0, 120));
    const h4 = text(await vscode.commands.executeCommand('vscode.executeHoverProvider', uri, at(5, 'group')));
    check('hover attribute', /group/.test(h4) && h4.length > 30, h4.slice(0, 120));

    const complete = (pos) => vscode.commands.executeCommand('vscode.executeCompletionItemProvider', uri, pos).then(labels);
    let l = await complete(at(7, 'target'));
    check('completion in {{ }}', l.includes('target') && l.includes('version') && l.includes('uppercase'), l.slice(0, 8));
    l = await complete(at(2, 'world'));
    check('no completion in string', !l.includes('uppercase') && !l.includes('version'), l.slice(0, 8));
    l = await complete(at(2, 'here'));
    check('no completion in comment', !l.includes('uppercase') && !l.includes('version'), l.slice(0, 8));
    l = await complete(at(6, '(dep'));
    check('dependency completion after default param', l.includes('dep') && !l.includes('uppercase'), l.slice(0, 8));
    l = await complete(P(0, 4));
    check('setting completion', l.includes('shell') && l.includes('dotenv-load'), l.slice(0, 8));
    l = await complete(P(5, 1));
    check('attribute completion', l.includes('group') && l.includes('private'), l.slice(0, 8));
    l = await complete(at(10, 'echo'));
    check('no completion in shell text', !l.includes('uppercase'), l.slice(0, 8));

    const sig = await vscode.commands.executeCommand('vscode.executeSignatureHelpProvider', uri, at(7, 'version)'));
    check('signature help', sig && sig.signatures[0] && /uppercase/.test(sig.signatures[0].label) && sig.activeParameter === 0, sig && sig.signatures.map((s) => s.label));

    const folds = await vscode.commands.executeCommand('vscode.executeFoldingRangeProvider', uri);
    check('folding', folds && folds.length >= 2, folds && folds.map((f) => [f.start, f.end]));

    const diags = await diagnosticsOf(uri);
    const fmt = (ds) => ds.map((d) => d.range.start.line + ': ' + d.message);
    check('parse error reported', diags.some((d) => d.severity === vscode.DiagnosticSeverity.Error && d.range.start.line === 14), fmt(diags));
    const undef = diags.filter((d) => d.code === 'undefined-name');
    check('one undefined name in justfile', undef.length === 1 && /nope/.test(undef[0].message), fmt(undef));
    const diags2 = await diagnosticsOf(doc2.uri);
    check('no undefined names in *.just (auto)', diags2.length && !diags2.some((d) => d.code === 'undefined-name'), fmt(diags2));
  } catch (e) {
    check('no exception', false, String((e && e.stack) || e));
  }
  await vscode.workspace.fs.writeFile(vscode.Uri.joinPath(ws, 'report.json'), enc.encode(JSON.stringify(checks, null, 2)));
  const failed = checks.filter((c) => !c.ok);
  if (failed.length) throw new Error(failed.length + ' host checks failed');
}

module.exports = { run };
