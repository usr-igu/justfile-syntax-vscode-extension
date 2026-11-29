// @ts-check
// Justfile syntax support for VS Code.
// Lexing, parsing, name resolution, diagnostics, semantic tokens, outline and folding
// happen in the analyzer (just.wasm). This file copies text into it, copies the result
// tables out, adapts them to VS Code providers, and holds the editor-side heuristics
// (completion context, signature help) that read the text near the cursor.
'use strict';
const vscode = require('vscode');

// ---------------------------------------------------------------------------
// Engine. Every pointer in a result header is valid until the next jf_input/jf_analyze
// call, so tables are copied out with .slice() immediately.
// Views on memory.buffer are re-created after each call: memory.grow detaches it.

const ABI_VERSION = 1, ENT = 20, REF = 6, DIAG = 8, FOLD = 3, NONE = 0xffffffff, HEADER_WORDS = 17;
const HAS_IMPORT = 1;

const EMPTY = {
  semantic: new Uint32Array(0), diags: new Uint32Array(0), ents: new Uint32Array(0), refs: new Uint32Array(0),
  folds: new Uint32Array(0), text: new Uint8Array(0), flags: 0, lineCount: 0, tokenCount: 0, memoryPages: 0,
};

class Engine {
  /** @param {WebAssembly.Module} module */
  constructor(module) {
    this.module = module;
    this.encoder = new TextEncoder();
    this.ex = Engine.instantiate(module);
  }

  /** @param {Uint8Array} bytes */
  static async load(bytes) {
    const module = await WebAssembly.compile(/** @type {Uint8Array<ArrayBuffer>} */ (bytes));
    if (WebAssembly.Module.imports(module).length) throw new Error('just.wasm is not a compatible analyzer module');
    return new Engine(module);
  }

  /** @param {WebAssembly.Module} module */
  static instantiate(module) {
    const ex = /** @type {any} */ (new WebAssembly.Instance(module, {}).exports);
    if (ex.jf_abi_version() !== ABI_VERSION || ex.jf_ent_stride() !== ENT || ex.jf_ref_stride() !== REF) {
      throw new Error('just.wasm ABI does not match extension.js');
    }
    return ex;
  }

  /** @param {string} text @returns {typeof EMPTY} */
  analyze(text) {
    try {
      return this.run(text);
    } catch (err) {
      // A trap leaves the instance in an unknown state: start over with a fresh one.
      this.ex = Engine.instantiate(this.module);
      if (err instanceof WebAssembly.RuntimeError) return EMPTY;
      throw err;
    }
  }

  /** @param {string} text */
  run(text) {
    const ex = this.ex;
    const capacity = text.length * 3; // UTF-16 -> UTF-8 grows by at most 3x
    const ptr = ex.jf_input(capacity);
    const written = this.encoder.encodeInto(text, new Uint8Array(ex.memory.buffer, ptr, capacity)).written || 0;
    const h = ex.jf_analyze(written);
    const buf = ex.memory.buffer;
    const H = new Uint32Array(buf, h, HEADER_WORDS);
    /** @param {number} p @param {number} n */
    const words = (p, n) => (n ? new Uint32Array(buf, p, n).slice() : new Uint32Array(0));
    return {
      semantic: words(H[1], H[2]), diags: words(H[3], H[4]), ents: words(H[5], H[6]),
      refs: words(H[7], H[8]), folds: words(H[9], H[10]),
      text: H[12] ? new Uint8Array(buf, H[11], H[12]).slice() : new Uint8Array(0),
      flags: H[13], lineCount: H[14], tokenCount: H[15], memoryPages: H[16],
    };
  }
}

// Numbering shared with core/ (Entity_Kind, Entity_Flag, Ref ns/flags, Sem_Type).
const Kind = { Recipe: 1, Alias: 2, Variable: 3, Parameter: 4, Function: 5, FunctionParam: 6, Module: 7, Import: 8, Setting: 9 };
const Flag = { Private: 1, Exported: 2, VariadicPlus: 8, VariadicStar: 16, HasDefault: 32, Optional: 64, DocAttr: 2048 };
const Ns = { Variable: 0, Recipe: 1, Function: 2 };
const RefFlag = { Def: 1, Unresolved: 2, Builtin: 4 };
const Tok = { Property: 4, Decorator: 5 };
const LEGEND = new vscode.SemanticTokensLegend(
  ['keyword', 'function', 'variable', 'parameter', 'property', 'decorator', 'namespace'],
  ['declaration', 'readonly', 'defaultLibrary'],
);

const decoder = new TextDecoder();

/** Diagnostics of a raw analysis as plain objects, positions in (line, UTF-16 column). @param {typeof EMPTY} raw */
function decodeDiagnostics(raw) {
  const d = raw.diags, out = [];
  for (let i = 0; i < d.length; i += DIAG) {
    out.push({
      line: d[i], col: d[i + 1], endLine: d[i + 2], endCol: d[i + 3], severity: d[i + 4],
      message: decoder.decode(raw.text.subarray(d[i + 6], d[i + 6] + d[i + 7])),
    });
  }
  return out;
}

/**
 * Indices of the refs reported as undefined names: unresolved variables and recipes.
 * Files with imports can see definitions from elsewhere, so they report none unless
 * 'ignoreImports'. Functions are never reported: a newer just may know builtins these
 * tables do not.
 * @param {typeof EMPTY} raw @param {boolean} [ignoreImports]
 */
function undefinedNames(raw, ignoreImports = false) {
  /** @type {number[]} */
  const out = [];
  if (raw.flags & HAS_IMPORT && !ignoreImports) return out;
  const r = raw.refs;
  for (let i = 0; i < r.length; i += REF) {
    const ns = r[i + 4] & 0xff, flags = (r[i + 4] >>> 8) & 0xff;
    if (flags & RefFlag.Unresolved && (ns === Ns.Variable || ns === Ns.Recipe)) out.push(i / REF);
  }
  return out;
}

// ---------------------------------------------------------------------------
// Analysis: typed views over the flat tables. Positions are already (line, UTF-16 col).

/** @param {number} v */
const opt = (v) => (v === NONE ? undefined : v);

/**
 * @typedef {{ index: number, kind: number, flags: number, parent: number | undefined, nameRange: vscode.Range,
 *   range: vscode.Range, detailRange: vscode.Range, docRange: vscode.Range | undefined,
 *   firstChild: number | undefined, childCount: number }} Entity
 * @typedef {{ index: number, range: vscode.Range, target: number | undefined, ns: number, flags: number }} Ref
 */

const SEM = 4; // decoded semantic token: line, start, length, type

class Analysis {
  /** @param {typeof EMPTY} raw @param {number} version */
  constructor(raw, version) {
    this.raw = raw;
    this.version = version;
    // Lazily built per analysis (one per document version).
    /** @type {(Entity | undefined)[]} */
    this.entityCache = [];
    /** @type {number[] | undefined} indices of top-level entities, in source order */
    this.topCache = undefined;
    /** @type {Map<number, number[]> | undefined} target entity -> ref indices */
    this.refIndex = undefined;
    /** @type {Uint32Array | undefined} absolute semantic tokens, SEM words each */
    this.semCache = undefined;
  }

  get entityCount() { return this.raw.ents.length / ENT; }
  get refCount() { return this.raw.refs.length / REF; }

  /** @param {number} i @returns {Entity} */
  entity(i) {
    const hit = this.entityCache[i];
    if (hit) return hit;
    const d = this.raw.ents.subarray(i * ENT, (i + 1) * ENT);
    const e = {
      index: i, kind: d[0], flags: d[1], parent: opt(d[2]),
      nameRange: new vscode.Range(d[3], d[4], d[3], d[5]),
      range: new vscode.Range(d[6], d[7], d[8], d[9]),
      detailRange: new vscode.Range(d[10], d[11], d[12], d[13]),
      docRange: d[14] === NONE ? undefined : new vscode.Range(d[14], d[15], d[16], d[17]),
      firstChild: opt(d[18]), childCount: d[19],
    };
    return (this.entityCache[i] = e);
  }

  /** Entities of the given kinds; the kind is tested on the raw table first. @param {...number} kinds */
  *ofKind(...kinds) {
    const d = this.raw.ents;
    for (let i = 0; i < this.entityCount; i++) if (kinds.includes(d[i * ENT])) yield this.entity(i);
  }

  topLevel() {
    if (!this.topCache) {
      const d = this.raw.ents;
      this.topCache = [];
      for (let i = 0; i < this.entityCount; i++) if (d[i * ENT + 2] === NONE) this.topCache.push(i);
    }
    return this.topCache;
  }

  /** @param {Entity} e */
  children(e) {
    const out = [];
    if (e.firstChild !== undefined) for (let i = 0; i < e.childCount; i++) out.push(this.entity(e.firstChild + i));
    return out;
  }

  /** @param {number} i @returns {Ref} */
  ref(i) {
    const r = this.raw.refs, o = i * REF;
    return { index: i, range: new vscode.Range(r[o], r[o + 1], r[o], r[o + 2]), target: opt(r[o + 3]), ns: r[o + 4] & 0xff, flags: (r[o + 4] >>> 8) & 0xff };
  }

  /** The ref or def whose identifier contains or touches pos (refs are sorted). @param {vscode.Position} pos */
  refAt(pos) {
    const r = this.raw.refs;
    let lo = 0, hi = this.refCount - 1;
    while (lo <= hi) {
      const mid = (lo + hi) >>> 1, o = mid * REF;
      if (r[o] < pos.line || (r[o] === pos.line && r[o + 1] <= pos.character)) lo = mid + 1;
      else hi = mid - 1;
    }
    const o = (lo - 1) * REF;
    return lo > 0 && r[o] === pos.line && pos.character <= r[o + 2] ? this.ref(lo - 1) : undefined;
  }

  /** @param {number} target */
  refsTo(target) {
    if (!this.refIndex) {
      this.refIndex = new Map();
      for (let i = 0; i < this.refCount; i++) {
        const t = this.raw.refs[i * REF + 3];
        if (t === NONE) continue;
        const list = this.refIndex.get(t);
        if (list) list.push(i); else this.refIndex.set(t, [i]);
      }
    }
    return (this.refIndex.get(target) || []).map((i) => this.ref(i));
  }

  /** The semantic token containing or touching pos, as [line, start, length, type]. @param {vscode.Position} pos */
  semanticAt(pos) {
    if (!this.semCache) {
      const d = this.raw.semantic, out = new Uint32Array((d.length / 5) * SEM);
      let line = 0, start = 0;
      for (let i = 0, j = 0; i < d.length; i += 5, j += SEM) {
        if (d[i]) { line += d[i]; start = d[i + 1]; } else start += d[i + 1];
        out[j] = line; out[j + 1] = start; out[j + 2] = d[i + 2]; out[j + 3] = d[i + 3];
      }
      this.semCache = out;
    }
    const t = this.semCache;
    let lo = 0, hi = t.length / SEM - 1;
    while (lo <= hi) {
      const mid = (lo + hi) >>> 1, o = mid * SEM;
      if (t[o] < pos.line || (t[o] === pos.line && t[o + 1] + t[o + 2] < pos.character)) lo = mid + 1;
      else if (t[o] > pos.line || t[o + 1] > pos.character) hi = mid - 1;
      else return { line: t[o], start: t[o + 1], length: t[o + 2], type: t[o + 3] };
    }
    return undefined;
  }

  /** The top-level item at or above pos, if it is a recipe or a function. @param {vscode.Position} pos */
  scopeAt(pos) {
    const top = this.topLevel(), d = this.raw.ents;
    let lo = 0, hi = top.length - 1, found = -1;
    while (lo <= hi) {
      const mid = (lo + hi) >>> 1;
      if (d[top[mid] * ENT + 6] <= pos.line) { found = mid; lo = mid + 1; } else hi = mid - 1;
    }
    if (found < 0) return undefined;
    const e = this.entity(top[found]);
    return e.kind === Kind.Recipe || e.kind === Kind.Function ? e : undefined;
  }
}

/** One analysis per document version: the core runs at most once per edit. */
class Cache {
  /** @param {Engine} engine @param {vscode.LogOutputChannel} log */
  constructor(engine, log) {
    this.engine = engine;
    this.log = log;
    /** @type {Map<string, Analysis>} */
    this.entries = new Map();
  }

  /** @param {vscode.TextDocument} doc */
  get(doc) {
    const key = doc.uri.toString();
    const hit = this.entries.get(key);
    if (hit && hit.version === doc.version) return hit;
    const t0 = performance.now();
    const a = new Analysis(this.engine.analyze(doc.getText()), doc.version);
    this.entries.set(key, a);
    if (vscode.workspace.getConfiguration('just').get('trace')) {
      this.log.info(vscode.workspace.asRelativePath(doc.uri) + ' v' + doc.version + ': ' + a.raw.tokenCount + ' tokens in ' +
        (performance.now() - t0).toFixed(2) + ' ms, ' + a.raw.memoryPages * 64 + ' KiB memory');
    }
    return a;
  }

  /** @param {vscode.TextDocument} doc */
  delete(doc) { this.entries.delete(doc.uri.toString()); }
}

// ---------------------------------------------------------------------------
// Builtin documentation; builtins.json is generated from the just sources.

/** @typedef {{ name: string, min: number, max: number | null, signature: string, doc: string, aliasOf?: string }} BuiltinFunction */
/** @typedef {{ name: string, kind: string, type: string, default: string, doc: string }} BuiltinSetting */
/** @typedef {{ name: string, min: number, max: number, forms: { syntax: string, appliesTo: string, doc: string }[] }} BuiltinAttribute */
/** @typedef {{ name: string, doc: string, since: string }} BuiltinConstant */

/** @type {{ functions: BuiltinFunction[], settings: BuiltinSetting[], attributes: BuiltinAttribute[], constants: BuiltinConstant[] }} */
let B = { functions: [], settings: [], attributes: [], constants: [] };
/** @type {Map<string, BuiltinFunction>} */ let fnByName = new Map();
/** @type {Map<string, BuiltinSetting>} */ let settingByName = new Map();
/** @type {Map<string, BuiltinAttribute>} */ let attrByName = new Map();
/** @type {Map<string, BuiltinConstant>} */ let constByName = new Map();


/** @param {string} s @param {number} [max] */
const oneLine = (s, max = 80) => { const t = s.replace(/\s+/g, ' ').trim(); return t.length > max ? t.slice(0, max - 1) + '…' : t; };
/** @param {string} text */
const code = (text) => new vscode.MarkdownString().appendCodeblock(text, 'just');
/** @param {string} s */
const tick = (s) => '`' + s + '`';
const IDENT = /^[A-Za-z_][A-Za-z0-9_-]*$/;

/** Text of an item's header: from its name (or just after it) to the end of its detail. @param {vscode.TextDocument} doc @param {Entity} e @param {boolean} withName */
const headerText = (doc, e, withName) => doc.getText(new vscode.Range(withName ? e.nameRange.start : e.nameRange.end, e.detailRange.end));

/** Documentation of every form of an attribute. @param {BuiltinAttribute} at @param {boolean} withAppliesTo */
function attrMarkdown(at, withAppliesTo) {
  const md = new vscode.MarkdownString();
  for (const f of at.forms) md.appendCodeblock(f.syntax, 'just').appendMarkdown(f.doc + (withAppliesTo ? ' *(' + f.appliesTo + ')*' : '') + '\n\n');
  return md;
}

// ---------------------------------------------------------------------------
// Providers. Each is a pure read of the cached analysis.

/** @type {Record<number, vscode.SymbolKind>} */
const SYMBOL_KIND = {
  [Kind.Recipe]: vscode.SymbolKind.Function, [Kind.Alias]: vscode.SymbolKind.Interface,
  [Kind.Variable]: vscode.SymbolKind.Variable, [Kind.Parameter]: vscode.SymbolKind.TypeParameter,
  [Kind.Function]: vscode.SymbolKind.Method, [Kind.FunctionParam]: vscode.SymbolKind.TypeParameter,
  [Kind.Module]: vscode.SymbolKind.Module, [Kind.Import]: vscode.SymbolKind.File, [Kind.Setting]: vscode.SymbolKind.Property,
};

/** @param {vscode.TextDocument} doc @param {Entity} e */
function symbolDetail(doc, e) {
  switch (e.kind) {
    case Kind.Recipe: return oneLine((e.flags & Flag.Private ? 'private ' : '') + headerText(doc, e, false));
    case Kind.Variable: return oneLine((e.flags & Flag.Exported ? 'export ' : '') + ':= ' + doc.getText(e.detailRange));
    case Kind.Alias: return '→ ' + doc.getText(e.detailRange);
    case Kind.Setting: return oneLine(doc.getText(e.detailRange));
    case Kind.Function: return oneLine(headerText(doc, e, false));
    case Kind.Parameter: {
      if (e.flags & Flag.VariadicPlus) return 'one or more';
      if (e.flags & Flag.VariadicStar) return 'zero or more';
      return e.flags & Flag.HasDefault ? oneLine(doc.getText(e.detailRange)) : '';
    }
    case Kind.Module: return e.flags & Flag.Optional ? 'optional module' : 'module';
    default: return '';
  }
}

/** @param {vscode.TextDocument} doc @param {Entity} e */
function symbol(doc, e) {
  const name = doc.getText(e.nameRange) || (e.kind === Kind.Import ? 'import' : '');
  if (!name) return undefined;
  // The core guarantees range contains nameRange, which DocumentSymbol requires.
  return new vscode.DocumentSymbol(name, symbolDetail(doc, e), SYMBOL_KIND[e.kind] || vscode.SymbolKind.Null, e.range, e.nameRange);
}

/** @param {vscode.TextDocument} doc @param {Entity} e */
function docText(doc, e) {
  if (!e.docRange) return undefined;
  const raw = doc.getText(e.docRange);
  if (e.flags & Flag.DocAttr) { const m = raw.match(/^x?("""|'''|"|')([\s\S]*)\1$/); return m ? m[2].trim() : raw; }
  return raw.replace(/^#\s?/, '').trim();
}

/** @param {vscode.TextDocument} doc @param {Analysis} a @param {Entity} e */
function entityHover(doc, a, e) {
  let md;
  if (e.kind === Kind.Recipe) {
    md = code(doc.getText(new vscode.Range(e.range.start, doc.lineAt(e.nameRange.start.line).range.end)).trim());
  } else if (e.kind === Kind.Parameter || e.kind === Kind.FunctionParam) {
    md = code(doc.getText(e.range));
    if (e.parent !== undefined) {
      md.appendMarkdown('parameter of ' + (e.kind === Kind.Parameter ? 'recipe ' : 'function ') + tick(doc.getText(a.entity(e.parent).nameRange)));
    }
  } else {
    let t = doc.getText(e.range);
    const lines = t.split(/\r?\n/);
    if (lines.length > 8) t = lines.slice(0, 8).join('\n') + '\n…';
    md = code(t.length > 1200 ? t.slice(0, 1200) + '…' : t);
  }
  const d = docText(doc, e);
  if (d) md.appendMarkdown('\n\n' + d);
  return md;
}

/** @param {(d: vscode.TextDocument) => Analysis} get */
function providers(get) {
  /** @type {vscode.DocumentSemanticTokensProvider} */
  const semantic = { provideDocumentSemanticTokens: (doc) => new vscode.SemanticTokens(get(doc).raw.semantic) };

  /** @type {vscode.DocumentSymbolProvider} */
  const symbols = {
    provideDocumentSymbols(doc) {
      const a = get(doc), out = [];
      for (const i of a.topLevel()) {
        const e = a.entity(i);
        const s = symbol(doc, e);
        if (!s) continue;
        for (const c of a.children(e)) { const cs = symbol(doc, c); if (cs) s.children.push(cs); }
        out.push(s);
      }
      return out;
    },
  };

  /** @type {vscode.FoldingRangeProvider} */
  const folding = {
    provideFoldingRanges(doc) {
      const f = get(doc).raw.folds, out = [];
      for (let i = 0; i < f.length; i += FOLD) out.push(new vscode.FoldingRange(f[i], f[i + 1], f[i + 2] === 1 ? vscode.FoldingRangeKind.Comment : undefined));
      return out;
    },
  };

  /** @param {vscode.TextDocument} doc @param {vscode.Position} pos */
  const resolved = (doc, pos) => {
    const a = get(doc), r = a.refAt(pos);
    return r && r.target !== undefined ? { a, r, target: r.target } : undefined;
  };

  /** @type {vscode.DefinitionProvider & vscode.ReferenceProvider & vscode.DocumentHighlightProvider & vscode.RenameProvider} */
  const navigation = {
    provideDefinition(doc, pos) {
      const x = resolved(doc, pos);
      return x && new vscode.Location(doc.uri, x.a.entity(x.target).nameRange);
    },
    provideReferences(doc, pos, ctx) {
      const x = resolved(doc, pos);
      if (!x) return [];
      return x.a.refsTo(x.target).filter((r) => ctx.includeDeclaration || !(r.flags & RefFlag.Def)).map((r) => new vscode.Location(doc.uri, r.range));
    },
    provideDocumentHighlights(doc, pos) {
      const x = resolved(doc, pos);
      if (!x) return [];
      return x.a.refsTo(x.target).map((r) => new vscode.DocumentHighlight(r.range, r.flags & RefFlag.Def ? vscode.DocumentHighlightKind.Write : vscode.DocumentHighlightKind.Read));
    },
    prepareRename(doc, pos) {
      const x = resolved(doc, pos);
      if (!x) throw new Error('Only recipes, variables, parameters, functions and modules defined in this file can be renamed.');
      return x.r.range;
    },
    provideRenameEdits(doc, pos, newName) {
      if (!IDENT.test(newName)) throw new Error("'" + newName + "' is not a valid just identifier.");
      const x = resolved(doc, pos);
      if (!x) return undefined;
      const edit = new vscode.WorkspaceEdit();
      for (const r of x.a.refsTo(x.target)) edit.replace(doc.uri, r.range, newName);
      return edit;
    },
  };

  /** @type {vscode.HoverProvider} */
  const hover = {
    provideHover(doc, pos) {
      const a = get(doc), r = a.refAt(pos);
      if (r) {
        if (r.target !== undefined) return new vscode.Hover(entityHover(doc, a, a.entity(r.target)), r.range);
        if (!(r.flags & RefFlag.Builtin)) return undefined;
        const name = doc.getText(r.range);
        if (r.ns === Ns.Function) {
          const f = fnByName.get(name);
          return f && new vscode.Hover(code(f.signature).appendMarkdown(f.doc ? '\n\n' + f.doc : ''), r.range);
        }
        const c = constByName.get(name);
        return c && new vscode.Hover(code(name).appendMarkdown('\n\n' + c.doc + ' *(since ' + c.since + ')*'), r.range);
      }
      const t = a.semanticAt(pos);
      if (!t) return undefined;
      const range = new vscode.Range(t.line, t.start, t.line, t.start + t.length);
      const word = doc.getText(range);
      if (t.type === Tok.Decorator) {
        const at = attrByName.get(word);
        if (!at) return undefined;
        return new vscode.Hover(attrMarkdown(at, true), range);
      }
      if (t.type === Tok.Property) {
        const s = settingByName.get(word);
        if (!s) return undefined;
        const dflt = s.default && s.default !== '-' ? ', default ' + s.default : '';
        return new vscode.Hover(code('set ' + s.name + (s.kind === 'bool' ? '' : ' := …')).appendMarkdown(s.doc + '\n\n*' + s.type + '*' + dflt), range);
      }
      return undefined;
    },
  };

  return { semantic, symbols, folding, navigation, hover, completion: completion(get), signatures: signatures(get) };
}

// ---------------------------------------------------------------------------
// Completion. The context comes from the text before the cursor (robust while the
// line is half typed); names and scopes come from the last analysis.

/** @type {[string, string, string][]} */
const KEYWORDS = [
  ['alias', 'alias ${1:name} := ${2:recipe}', 'Recipe alias'],
  ['export', 'export ${1:NAME} := ${2:value}', 'Exported variable'],
  ['eager', 'eager ${1:name} := ${2:value}', 'Variable evaluated even when unused'],
  ['unexport', 'unexport ${1:NAME}', 'Remove a variable from recipe environments'],
  ['import', "import '${1:path}'", 'Include another justfile'],
  ['mod', 'mod ${1:name}', 'Submodule'],
  ['set', 'set ', 'Setting'],
];
const ITEM_KEYWORD = new RegExp('^\\s*(' + KEYWORDS.map((k) => k[0]).join('|') + ')\\b');

/**
 * Lexical state at the end of a top-level line prefix: inside a string or comment, the
 * offset of the recipe-header colon (outside strings and brackets, not ':=' or '::'),
 * whether an assignment ':=' was seen, and the bracket depth.
 * @param {string} s
 */
function scanLine(s) {
  let quote = '', depth = 0, colon = -1, assign = false;
  for (let i = 0; i < s.length; i++) {
    const c = s[i];
    if (quote) {
      if (c === '\\' && quote === '"') i++;
      else if (c === quote) quote = '';
      continue;
    }
    if (c === '#') return { string: false, comment: true, colon, assign, depth };
    if (c === "'" || c === '"' || c === '`') quote = c;
    else if (c === '(' || c === '[' || c === '{') depth++;
    else if (c === ')' || c === ']' || c === '}') depth = Math.max(0, depth - 1);
    else if (c === ':') {
      if (s[i + 1] === '=') { if (colon < 0) assign = true; i++; }
      else if (s[i + 1] === ':') i++;
      else if (colon < 0 && !assign && depth === 0) colon = i;
    }
  }
  return { string: !!quote, comment: false, colon, assign, depth };
}
/** @param {string} label @param {vscode.CompletionItemKind} kind @param {Partial<vscode.CompletionItem>} props */
const item = (label, kind, props) => Object.assign(new vscode.CompletionItem(label, kind), props);

/**
 * Completion items that depend only on builtins.json: built once, on first use, and
 * shared by every request.
 * @type {{ settings: vscode.CompletionItem[], attributes: vscode.CompletionItem[], keywords: vscode.CompletionItem[], expressions: vscode.CompletionItem[] } | undefined}
 */
let staticCache;
function staticItems() {
  if (staticCache) return staticCache;
  const C = vscode.CompletionItemKind;
  const settings = B.settings.map((s) => item(s.name, C.Property, {
    insertText: new vscode.SnippetString(s.kind === 'bool' ? s.name : s.kind === 'list' ? s.name + " := ['$1']" : s.name + " := '$1'"),
    detail: s.type, documentation: new vscode.MarkdownString(s.doc),
  }));
  const attributes = B.attributes.map((at) => item(at.name, C.Event, {
    insertText: at.min > 0 ? new vscode.SnippetString(at.name + "('$1')") : at.name,
    documentation: attrMarkdown(at, false), detail: at.forms.length ? at.forms[0].appliesTo : undefined,
  }));
  const keywords = KEYWORDS.map(([label, snippet, detail]) => item(label, C.Keyword, {
    insertText: new vscode.SnippetString(snippet), detail,
    command: label === 'set' ? { command: 'editor.action.triggerSuggest', title: 'settings' } : undefined,
  }));
  const expressions = [
    ...B.functions.filter((f) => !f.aliasOf).map((f) => item(f.name, C.Function, {
      insertText: new vscode.SnippetString(f.name + (f.max === 0 ? '()' : '($1)')), detail: f.signature,
      documentation: new vscode.MarkdownString(f.doc), sortText: '3',
      command: f.max === 0 ? undefined : { command: 'editor.action.triggerParameterHints', title: 'signature' },
    })),
    ...B.constants.map((c) => item(c.name, C.Constant, { documentation: new vscode.MarkdownString(c.doc), sortText: '4' })),
    item('if', C.Keyword, { insertText: new vscode.SnippetString("if ${1:a} == ${2:b} { ${3:'yes'} } else { ${4:'no'} }"), sortText: '5' }),
    item('else', C.Keyword, { sortText: '5' }),
    item('assert', C.Keyword, { insertText: new vscode.SnippetString('assert(${1:condition}, ${2:message})'), sortText: '5' }),
  ];
  return (staticCache = { settings, attributes, keywords, expressions });
}

/** @param {(d: vscode.TextDocument) => Analysis} get @returns {vscode.CompletionItemProvider} */
function completion(get) {
  const C = vscode.CompletionItemKind;
  return {
    provideCompletionItems(doc, pos) {
      const line = doc.lineAt(pos.line).text;
      const before = line.slice(0, pos.character);
      const a = get(doc);

      if (/^\s*set\s+[\w-]*$/.test(before)) return staticItems().settings;
      if (/^\s*\[(?:[^\]]*,)?\s*[\w-]*$/.test(before) && !before.slice(before.lastIndexOf(',') + 1).includes('(')) return staticItems().attributes;

      const scope = a.scopeAt(pos);
      const interp = before.lastIndexOf('{{') > before.lastIndexOf('}}');
      const inBody = /^[ \t]/.test(line) && !!scope && scope.kind === Kind.Recipe && scope.nameRange.start.line < pos.line;
      if (inBody) return interp ? expressions(doc, a, scope) : undefined; // shell text
      if (interp) return expressions(doc, a, scope); // f-string interpolation

      const s = scanLine(before);
      if (s.string || s.comment) return undefined;
      if (/^\s*alias\s+[\w-]+\s*:=\s*[\w:-]*$/.test(before)) return recipes(doc, a);
      if (ITEM_KEYWORD.test(before)) return s.assign ? expressions(doc, a, undefined) : undefined;
      if (s.colon >= 0 && /^@?[A-Za-z_]/.test(before)) {
        // After the header colon: dependency names, or argument expressions inside '(dep ...'.
        const deps = before.slice(s.colon + 1);
        const open = deps.lastIndexOf('(');
        if (open > deps.lastIndexOf(')') && /^\(\s*[\w:-]+\s/.test(deps.slice(open))) return expressions(doc, a, undefined);
        return recipes(doc, a);
      }
      if (s.assign) return expressions(doc, a, scope);
      // a parameter default in a header being typed: 'build target='
      if (/^@?[A-Za-z_][\w-]*\s.*=\s*[\w-]*$/.test(before) || s.depth > 0) return expressions(doc, a, undefined);
      if (/^@?[\w-]*$/.test(before)) return staticItems().keywords;
      return undefined;
    },
  };

  /** @param {vscode.TextDocument} doc @param {Analysis} a */
  function recipes(doc, a) {
    return [...a.ofKind(Kind.Recipe, Kind.Alias)].map((e) => item(doc.getText(e.nameRange), e.kind === Kind.Recipe ? C.Function : C.Interface, { detail: e.kind === Kind.Recipe ? 'recipe' : 'alias' }));
  }

  /** @param {vscode.TextDocument} doc @param {Analysis} a @param {Entity | undefined} scope */
  function expressions(doc, a, scope) {
    /** @type {vscode.CompletionItem[]} */
    const out = [];
    const seen = new Set();
    /** @param {vscode.CompletionItem} it */
    const add = (it) => { const k = String(it.label); if (!seen.has(k)) { seen.add(k); out.push(it); } };
    if (scope) for (const p of a.children(scope)) add(item(doc.getText(p.nameRange), C.TypeParameter, { detail: 'parameter', sortText: '0' }));
    for (const e of a.ofKind(Kind.Variable, Kind.Function)) {
      if (e.kind === Kind.Variable) {
        add(item(doc.getText(e.nameRange), C.Variable, { detail: oneLine(':= ' + doc.getText(e.detailRange), 60), sortText: '1' }));
      } else if (e.kind === Kind.Function) {
        const name = doc.getText(e.nameRange);
        add(item(name, C.Method, {
          insertText: new vscode.SnippetString(name + (e.childCount ? '($1)' : '()')),
          detail: oneLine(headerText(doc, e, true)), sortText: '2',
        }));
      }
    }
    for (const it of staticItems().expressions) add(it);
    return out;
  }
}

/** The identifier that ends just before offset 'end' (whitespace allowed in between). @param {string} text @param {number} end */
function identifierBefore(text, end) {
  let j = end;
  while (j > 0 && /\s/.test(text[j - 1])) j--;
  const stop = j;
  while (j > 0 && /[A-Za-z0-9_-]/.test(text[j - 1])) j--;
  while (j < stop && !/[A-Za-z_]/.test(text[j])) j++; // an identifier starts with a letter or '_'
  return j < stop ? text.slice(j, stop) : undefined;
}

/** The innermost unclosed 'name(' in text (which ends at the cursor) and its argument index. @param {string} text */
function enclosingCall(text) {
  /** @type {{ name: string | undefined, arg: number }[]} */
  const stack = [];
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (c === '#' && !stack.length) {
      const nl = text.indexOf('\n', i);
      if (nl < 0) break;
      i = nl;
    } else if (c === "'" || c === '`') {
      const end = text.indexOf(c, i + 1);
      if (end < 0) break;
      i = end;
    } else if (c === '"') {
      let j = i + 1;
      while (j < text.length && text[j] !== '"') j += text[j] === '\\' ? 2 : 1;
      if (j >= text.length) break;
      i = j;
    } else if (c === '(') {
      stack.push({ name: identifierBefore(text, i), arg: 0 });
    } else if (c === '[') {
      stack.push({ name: undefined, arg: 0 });
    } else if (c === ')' || c === ']') {
      stack.pop();
    } else if (c === ',' && stack.length) {
      stack[stack.length - 1].arg++;
    }
  }
  const top = stack[stack.length - 1];
  return top && top.name ? { name: top.name, arg: top.arg } : undefined;
}

/** @param {(d: vscode.TextDocument) => Analysis} get @returns {vscode.SignatureHelpProvider} */
function signatures(get) {
  return {
    provideSignatureHelp(doc, pos) {
      const call = enclosingCall(doc.getText(new vscode.Range(Math.max(0, pos.line - 20), 0, pos.line, pos.character)));
      if (!call) return undefined;
      /** @type {string | undefined} */ let label;
      /** @type {string | undefined} */ let docs;
      for (const e of get(doc).ofKind(Kind.Function)) {
        if (doc.getText(e.nameRange) === call.name) label = headerText(doc, e, true);
      }
      const f = label ? undefined : fnByName.get(call.name);
      if (f) { label = f.signature; docs = f.doc; }
      if (!label) return undefined;
      const sig = new vscode.SignatureInformation(label, docs ? new vscode.MarkdownString(docs) : undefined);
      let offset = label.indexOf('(') + 1;
      for (const part of label.slice(offset, label.lastIndexOf(')')).split(',')) {
        const name = part.trim();
        const at = label.indexOf(name, offset);
        if (name) sig.parameters.push(new vscode.ParameterInformation([at, at + name.length]));
        offset = at + name.length;
      }
      const help = new vscode.SignatureHelp();
      help.signatures = [sig];
      help.activeSignature = 0;
      help.activeParameter = Math.min(call.arg, Math.max(0, sig.parameters.length - 1));
      return help;
    },
  };
}

// ---------------------------------------------------------------------------
// Diagnostics (debounced per document).

const SEVERITY = [vscode.DiagnosticSeverity.Error, vscode.DiagnosticSeverity.Error, vscode.DiagnosticSeverity.Warning, vscode.DiagnosticSeverity.Information, vscode.DiagnosticSeverity.Hint];

/** @param {(d: vscode.TextDocument) => Analysis} get */
function diagnostics(get) {
  const collection = vscode.languages.createDiagnosticCollection('just');
  /** @type {Map<string, ReturnType<typeof setTimeout>>} */
  const timers = new Map();

  /** @param {vscode.TextDocument} doc */
  function update(doc) {
    if (doc.isClosed || doc.languageId !== 'just') return;
    const config = vscode.workspace.getConfiguration('just', doc);
    if (!config.get('diagnostics.enabled', true)) return collection.delete(doc.uri);
    const a = get(doc), out = [];
    for (const d of decodeDiagnostics(a.raw)) {
      const severity = SEVERITY[d.severity] === undefined ? vscode.DiagnosticSeverity.Error : SEVERITY[d.severity];
      out.push(new vscode.Diagnostic(new vscode.Range(d.line, d.col, d.endLine, d.endCol), d.message, severity));
    }
    // Undefined names: in 'auto' mode only in files named like a justfile (a *.just file
    // is usually imported by one, so it sees definitions from elsewhere).
    const mode = String(config.get('diagnostics.undefinedNames', 'auto'));
    const base = doc.uri.path.slice(doc.uri.path.lastIndexOf('/') + 1);
    if (mode === 'always' || (mode === 'auto' && /^\.?justfile$/i.test(base))) {
      for (const i of undefinedNames(a.raw, mode === 'always')) {
        const r = a.ref(i);
        const what = r.ns === Ns.Recipe ? 'recipe ' : 'variable ';
        const diag = new vscode.Diagnostic(r.range, what + tick(doc.getText(r.range)) + ' is not defined', vscode.DiagnosticSeverity.Warning);
        diag.code = 'undefined-name';
        out.push(diag);
      }
    }
    for (const diag of out) diag.source = 'just';
    collection.set(doc.uri, out);
  }

  return {
    /** @param {vscode.TextDocument} doc @param {number} [delay] */
    schedule(doc, delay = 120) {
      if (doc.languageId !== 'just') return;
      const key = doc.uri.toString();
      clearTimeout(timers.get(key));
      timers.set(key, setTimeout(() => { timers.delete(key); update(doc); }, delay));
    },
    /** @param {vscode.TextDocument} doc */
    clear(doc) { clearTimeout(timers.get(doc.uri.toString())); collection.delete(doc.uri); },
    dispose() { for (const t of timers.values()) clearTimeout(t); collection.dispose(); },
  };
}

// ---------------------------------------------------------------------------

/** @param {vscode.ExtensionContext} context */
async function activate(context) {
  const log = vscode.window.createOutputChannel('Just', { log: true });
  /** @param {string} name */
  const read = (name) => vscode.workspace.fs.readFile(vscode.Uri.joinPath(context.extensionUri, name));
  const [wasm, builtins] = await Promise.all([read('just.wasm'), read('builtins.json')]);
  B = JSON.parse(decoder.decode(builtins));
  fnByName = new Map(B.functions.map((f) => [f.name, f]));
  settingByName = new Map(B.settings.map((s) => [s.name, s]));
  attrByName = new Map(B.attributes.map((a) => [a.name, a]));
  constByName = new Map(B.constants.map((c) => [c.name, c]));

  const cache = new Cache(await Engine.load(wasm), log);
  /** @param {vscode.TextDocument} d */
  const get = (d) => cache.get(d);
  const diags = diagnostics(get);
  const p = providers(get);
  const sel = { language: 'just' };
  const L = vscode.languages;

  context.subscriptions.push(
    log, diags,
    L.registerDocumentSemanticTokensProvider(sel, p.semantic, LEGEND),
    L.registerDocumentSymbolProvider(sel, p.symbols, { label: 'Just' }),
    L.registerFoldingRangeProvider(sel, p.folding),
    L.registerDefinitionProvider(sel, p.navigation),
    L.registerReferenceProvider(sel, p.navigation),
    L.registerDocumentHighlightProvider(sel, p.navigation),
    L.registerRenameProvider(sel, p.navigation),
    L.registerHoverProvider(sel, p.hover),
    L.registerCompletionItemProvider(sel, p.completion, '{', '['),
    L.registerSignatureHelpProvider(sel, p.signatures, '(', ','),
    vscode.workspace.onDidOpenTextDocument((d) => diags.schedule(d, 0)),
    vscode.workspace.onDidChangeTextDocument((e) => diags.schedule(e.document)),
    vscode.workspace.onDidCloseTextDocument((d) => { diags.clear(d); cache.delete(d); }),
    vscode.workspace.onDidChangeConfiguration((e) => {
      if (e.affectsConfiguration('just')) for (const d of vscode.workspace.textDocuments) diags.schedule(d, 0);
    }),
    vscode.commands.registerCommand('just.showRecipes', async () => {
      const editor = vscode.window.activeTextEditor;
      if (!editor || editor.document.languageId !== 'just') return;
      const doc = editor.document;
      const picks = [...get(doc).ofKind(Kind.Recipe)].map((e) => ({
        label: doc.getText(e.nameRange), description: headerText(doc, e, false).trim(), range: e.nameRange,
      }));
      const pick = await vscode.window.showQuickPick(picks, { placeHolder: 'Go to recipe' });
      if (pick) {
        editor.selection = new vscode.Selection(pick.range.start, pick.range.end);
        editor.revealRange(pick.range, vscode.TextEditorRevealType.InCenterIfOutsideViewport);
      }
    }),
  );
  for (const d of vscode.workspace.textDocuments) diags.schedule(d, 0);
  log.info('analyzer loaded (' + wasm.byteLength + ' bytes)');
}

// Engine and the pure decoders are also exported for the node test scripts (test/engine-node.mjs).
module.exports = { activate, deactivate() {}, Engine, decodeDiagnostics, undefinedNames, layout: { ENT, REF, DIAG, FOLD, NONE } };
