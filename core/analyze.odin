package jcore

// analyze: the whole pipeline. Pure function of the input bytes: no I/O, no globals
// besides the scratch pool. Everything the caller can see is pushed into 'out';
// everything else (tokens, entity lists, hash maps, line tables) lives in a scratch
// arena that is popped before returning.
//
// Output tables are flat u32 arrays with fixed strides, positions already converted to
// (line, UTF-16 column) so a JS host can hand them to VS Code without translation.

ENT_STRIDE :: 20
REF_STRIDE :: 6
DIAG_STRIDE :: 8
FOLD_STRIDE :: 3
NONE :: 0xFFFF_FFFF

Analysis_Flag :: enum u32 {
	Has_Import,
	Has_Module,
}
Analysis_Flags :: bit_set[Analysis_Flag;u32]

Analysis :: struct {
	semantic:    []u32, // VS Code semantic token data (delta encoded, 5 per token)
	diags:       []u32, // DIAG_STRIDE: sl, sc, el, ec, severity, code, msg_off, msg_len
	ents:        []u32, // ENT_STRIDE, see emit_entities
	refs:        []u32, // REF_STRIDE: line, col, end_col, target, ns|flags<<8|args<<16, scope
	folds:       []u32, // FOLD_STRIDE: start_line, end_line, kind (0 region, 1 comment)
	text:        []u8, // UTF-8 message text referenced by diags
	flags:       Analysis_Flags,
	line_count:  u32,
	token_count: u32, // lexer tokens (diagnostic/benchmark aid)
}

// Semantic token legend shared with the host (order matters).
Sem_Type :: enum u32 {
	Keyword,
	Function,
	Variable,
	Parameter,
	Property,
	Decorator,
	Namespace,
}
SEM_DECLARATION :: 1
SEM_READONLY :: 2
SEM_DEFAULT_LIBRARY :: 4

analyze :: proc(out: ^Arena, src: []u8) -> Analysis {
	scratch := scratch_begin(out)
	defer scratch_end(scratch)
	sa := scratch.arena

	diags: Diag_Sink
	diag_sink_init(&diags, sa)

	token_list: List(Token)
	lex(sa, src, &token_list, &diags)
	toks := list_flatten(sa, token_list)

	sig_count := 0
	for t in toks {
		if t.kind != .Whitespace && t.kind != .Dropped_Comment {
			sig_count += 1
		}
	}
	sig := push_array_nz(sa, u32, sig_count)
	{
		j := 0
		for t, i in toks {
			if t.kind != .Whitespace && t.kind != .Dropped_Comment {sig[j] = u32(i); j += 1}
		}
	}

	p := Parser {
		src   = src,
		toks  = toks,
		sig   = sig,
		arena = sa,
		diags = &diags,
	}
	parse_tokens(&p)

	ents := list_flatten(sa, p.ents)
	refs := list_flatten(sa, p.refs)
	resolve(sa, &p, ents, refs, &diags)

	if .Default_Script not_in p.file && .Ignore_Comments not_in p.file {
		for c := p.ws_candidates.first; c != nil; c = c.next {
			for w in c.items[:c.count] {
				e := ents[w.recipe]
				if (.Shebang in e.flags || .Script_Attr in e.flags) && .Shell_Attr not_in e.flags {
					continue
				}
				t := toks[w.tok]
				n: u32 = 0
				for n < t.len && (src[t.start + n] == ' ' || src[t.start + n] == '\t') {
					n += 1
				}
				diag_add(
					&diags,
					int(t.start),
					int(t.start + n),
					.Error,
					"recipe line has extra leading whitespace",
				)
			}
		}
	}

	pm := pos_map_build(sa, src)

	a: Analysis
	a.token_count = u32(len(toks))
	a.line_count = u32(len(pm.starts))
	if .Has_Import in p.file {
		a.flags += {.Has_Import}
	}
	if .Has_Module in p.file {
		a.flags += {.Has_Module}
	}
	a.semantic = emit_semantic(out, &pm, toks)
	a.diags = emit_diags(out, &pm, diags.items)
	a.text = list_flatten(out, diags.text.bytes)
	a.ents = emit_entities(out, &pm, toks, ents)
	a.refs = emit_refs(out, &pm, toks, refs)
	a.folds = emit_folds(out, sa, &pm, src, toks, ents)
	return a
}

// ---------------------------------------------------------------------------
// Name resolution

@(private)
Name_Map :: struct {
	slots: []i32, // entity index + 1; 0 = empty
	mask:  u32,
}

@(private)
fnv1a :: #force_inline proc "contextless" (s: []u8) -> u32 {
	h: u32 = 2166136261
	for c in s {h ~= u32(c); h *= 16777619}
	return h
}

@(private)
map_build :: proc(a: ^Arena, p: ^Parser, ents: []Entity, kind: Entity_Kind) -> Name_Map {
	n := 0
	for e in ents {
		if e.kind == kind {
			n += 1
		}
	}
	cap := 16
	for cap < n * 2 {
		cap *= 2
	}
	m := Name_Map {
		slots = push_array(a, i32, cap),
		mask  = u32(cap - 1),
	}
	for e, i in ents {
		if e.kind != kind {
			continue
		}
		name := lexeme(p, u32(e.name_tok))
		h := fnv1a(name) & m.mask
		for {
			s := m.slots[h]
			if s == 0 || bytes_is_bytes(lexeme(p, u32(ents[s - 1].name_tok)), name) {
				m.slots[h] = i32(i + 1) // later definitions win, like just's dedup
				break
			}
			h = (h + 1) & m.mask
		}
	}
	return m
}

@(private)
map_get :: proc "contextless" (m: ^Name_Map, p: ^Parser, ents: []Entity, name: []u8) -> i32 {
	h := fnv1a(name) & m.mask
	for {
		s := m.slots[h]
		if s == 0 {
			return -1
		}
		if bytes_is_bytes(lexeme(p, u32(ents[s - 1].name_tok)), name) {
			return s - 1
		}
		h = (h + 1) & m.mask
	}
}

@(private)
resolve :: proc(a: ^Arena, p: ^Parser, ents: []Entity, refs: []Ref, diags: ^Diag_Sink) {
	recipes := map_build(a, p, ents, .Recipe)
	variables := map_build(a, p, ents, .Variable)
	functions := map_build(a, p, ents, .Function)
	modules := map_build(a, p, ents, .Module)

	for &r in refs {
		if .Def in r.flags {
			continue
		}
		name := lexeme(p, r.tok)
		target: i32 = -1
		switch r.ns {
		case .Variable:
			if r.scope >= 0 {
				s := ents[r.scope]
				limit := s.child_count if r.param_limit < 0 else min(r.param_limit, s.child_count)
				for c in 0 ..< limit {
					ci := s.first_child + c
					if bytes_is_bytes(lexeme(p, u32(ents[ci].name_tok)), name) {
						target = ci
						p.toks[r.tok].role = .Param_Ref
						break
					}
				}
			}
			if target < 0 {
				target = map_get(&variables, p, ents, name)
				if target < 0 && find_builtin_constant(name) >= 0 {
					p.toks[r.tok].role = .Constant
					r.flags += {.Builtin}
				}
			}
		case .Recipe:
			target = map_get(&recipes, p, ents, name)
			// 'alias f := foo' / 'dep: foo' may name a module (just accepts these)
			if target < 0 {
				target = map_get(&modules, p, ents, name)
			}
		case .Module:
			target = map_get(&modules, p, ents, name)
		case .Function:
			target = map_get(&functions, p, ents, name)
			if target < 0 {
				if bi := find_builtin_function(name); bi >= 0 {
					p.toks[r.tok].role = .Builtin_Function
					r.flags += {.Builtin}
					f := BUILTIN_FUNCTIONS[bi]
					if r.args < f.min_args || (f.max_args != VARIADIC && r.args > f.max_args) {
						t := p.toks[r.tok]
						b := diag_begin(diags)
						sb_str(b, "function `"); sb_bytes(b, name); sb_str(b, "` called with ")
						sb_uint(
							b,
							u64(r.args),
						); sb_str(b, " argument" if r.args == 1 else " arguments")
						sb_str(b, " but takes ")
						switch {
						case f.max_args == VARIADIC:
							sb_str(b, "at least "); sb_uint(b, u64(f.min_args))
						case f.min_args == f.max_args:
							sb_uint(b, u64(f.min_args))
						case:
							sb_uint(b, u64(f.min_args)); sb_str(b, " or ")
							sb_uint(b, u64(f.max_args))
						}
						diag_end(diags, b, int(t.start), int(t.start + t.len), .Warning)
					}
				}
			}
		}
		r.target = target
		ignored :=
			.Comment_Line in r.flags && .Ignore_Comments in p.file && .Default_Script not_in p.file
		if target < 0 && .Builtin not_in r.flags && !ignored {
			r.flags += {.Unresolved}
		}
	}
}

// ---------------------------------------------------------------------------
// Positions: byte offset -> (line, UTF-16 column)

Pos_Map :: struct {
	src:    []u8,
	starts: []u32,
	ascii:  []bool,
	// cursor cache for monotonic queries
	c_line: int,
	c_byte: u32,
	c_col:  u32,
}

pos_map_build :: proc(a: ^Arena, src: []u8) -> Pos_Map {
	n := 1
	for c in src {
		if c == '\n' {
			n += 1
		}
	}
	m := Pos_Map {
		src    = src,
		starts = push_array_nz(a, u32, n),
		ascii  = push_array_nz(a, bool, n),
		c_line = -1,
	}
	m.starts[0] = 0
	line := 0
	ascii := true
	for c, i in src {
		if c >= 0x80 {
			ascii = false
		}
		if c == '\n' {
			m.ascii[line] = ascii
			line += 1
			m.starts[line] = u32(i + 1)
			ascii = true
		}
	}
	m.ascii[line] = ascii
	return m
}

pos_line :: proc "contextless" (m: ^Pos_Map, off: u32) -> int {
	if m.c_line >= 0 &&
	   off >= m.starts[m.c_line] &&
	   (m.c_line + 1 >= len(m.starts) || off < m.starts[m.c_line + 1]) {
		return m.c_line
	}
	lo, hi := 0, len(m.starts) - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if m.starts[mid] <= off {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return lo
}

pos_of :: proc "contextless" (m: ^Pos_Map, offset: u32) -> (line: u32, col: u32) {
	off := min(offset, u32(len(m.src)))
	l := pos_line(m, off)
	start := m.starts[l]
	if m.ascii[l] {
		return u32(l), off - start
	}
	from, c16: u32 = start, 0
	if l == m.c_line && m.c_byte <= off {from = m.c_byte; c16 = m.c_col}
	for i in from ..< off {
		c := m.src[i]
		if c & 0xC0 != 0x80 {
			c16 += 2 if c >= 0xF0 else 1
		}
	}
	m.c_line = l
	m.c_byte = off
	m.c_col = c16
	return u32(l), c16
}

// ---------------------------------------------------------------------------
// Emitters

@(private)
role_sem :: proc "contextless" (r: Role) -> (t: Sem_Type, mods: u32, ok: bool) {
	switch r {
	case .None:
		return {}, 0, false
	case .Keyword:
		return .Keyword, 0, true
	case .String_Prefix:
		return .Keyword, 0, true
	case .Recipe_Def:
		return .Function, SEM_DECLARATION, true
	case .Alias_Def:
		return .Function, SEM_DECLARATION, true
	case .Recipe_Ref:
		return .Function, 0, true
	case .Variable_Def:
		return .Variable, SEM_DECLARATION | SEM_READONLY, true
	case .Variable_Ref:
		return .Variable, SEM_READONLY, true
	case .Param_Def:
		return .Parameter, SEM_DECLARATION, true
	case .Param_Ref:
		return .Parameter, 0, true
	case .Function_Def:
		return .Function, SEM_DECLARATION, true
	case .Function_Ref:
		return .Function, 0, true
	case .Builtin_Function:
		return .Function, SEM_DEFAULT_LIBRARY, true
	case .Constant:
		return .Variable, SEM_READONLY | SEM_DEFAULT_LIBRARY, true
	case .Setting:
		return .Property, 0, true
	case .Attribute:
		return .Decorator, 0, true
	case .Attribute_Key:
		return .Property, 0, true
	case .Module_Def:
		return .Namespace, SEM_DECLARATION, true
	case .Module_Ref:
		return .Namespace, 0, true
	}
	return {}, 0, false
}

@(private)
emit_semantic :: proc(out: ^Arena, pm: ^Pos_Map, toks: []Token) -> []u32 {
	n := 0
	for t in toks {
		if t.role != .None && t.len > 0 {
			n += 1
		}
	}
	data := push_array_nz(out, u32, n * 5)
	prev_line, prev_col: u32
	j := 0
	for t in toks {
		if t.role == .None || t.len == 0 {
			continue
		}
		ty, mods, _ := role_sem(t.role)
		line, col := pos_of(pm, t.start)
		_, end_col := pos_of(pm, t.start + t.len)
		data[j + 0] = line - prev_line
		data[j + 1] = col - prev_col if line == prev_line else col
		data[j + 2] = end_col - col
		data[j + 3] = u32(ty)
		data[j + 4] = mods
		prev_line, prev_col = line, col
		j += 5
	}
	return data
}

@(private)
emit_diags :: proc(out: ^Arena, pm: ^Pos_Map, items: List(Diag)) -> []u32 {
	data := push_array_nz(out, u32, items.count * DIAG_STRIDE)
	j := 0
	for c := items.first; c != nil; c = c.next {
		for d in c.items[:c.count] {
			sl, sc := pos_of(pm, d.start)
			el, ec := pos_of(pm, d.end)
			data[j + 0] = sl; data[j + 1] = sc; data[j + 2] = el; data[j + 3] = ec
			data[j + 4] = u32(d.severity); data[j + 5] = u32(d.code)
			data[j + 6] = d.msg_off; data[j + 7] = d.msg_len
			j += DIAG_STRIDE
		}
	}
	return data
}

@(private)
emit_entities :: proc(out: ^Arena, pm: ^Pos_Map, toks: []Token, ents: []Entity) -> []u32 {
	data := push_array_nz(out, u32, len(ents) * ENT_STRIDE)
	for e, i in ents {
		d := data[i * ENT_STRIDE:][:ENT_STRIDE]
		nt := toks[e.name_tok]
		d[0] = u32(e.kind)
		d[1] = u32(transmute(u16)e.flags)
		d[2] = u32(e.parent) if e.parent >= 0 else NONE
		d[3], d[4] = pos_of(pm, nt.start)
		name_end_line, name_end_col := pos_of(pm, nt.start + nt.len)
		d[5] = name_end_col if name_end_line == d[3] else d[4]
		d[6], d[7] = pos_of(pm, e.start)
		d[8], d[9] = pos_of(pm, max(e.end, e.start))
		d[10], d[11] = pos_of(pm, e.detail_start)
		d[12], d[13] = pos_of(pm, max(e.detail_end, e.detail_start))
		if e.doc_tok >= 0 {
			dt := toks[e.doc_tok]
			d[14], d[15] = pos_of(pm, dt.start)
			d[16], d[17] = pos_of(pm, dt.start + dt.len)
		} else {
			d[14], d[15], d[16], d[17] = NONE, NONE, NONE, NONE
		}
		d[18] = u32(e.first_child) if e.first_child >= 0 else NONE
		d[19] = u32(e.child_count)
	}
	return data
}

@(private)
emit_refs :: proc(out: ^Arena, pm: ^Pos_Map, toks: []Token, refs: []Ref) -> []u32 {
	// Refs are recorded in parse order, which is source order except that a
	// definition is recorded right as it is parsed; insertion sort is linear here.
	for i in 1 ..< len(refs) {
		r := refs[i]
		j := i
		for j > 0 && refs[j - 1].tok > r.tok {refs[j] = refs[j - 1]; j -= 1}
		refs[j] = r
	}
	data := push_array_nz(out, u32, len(refs) * REF_STRIDE)
	for r, i in refs {
		d := data[i * REF_STRIDE:][:REF_STRIDE]
		t := toks[r.tok]
		d[0], d[1] = pos_of(pm, t.start)
		_, d[2] = pos_of(pm, t.start + t.len)
		d[3] = u32(r.target) if r.target >= 0 else NONE
		d[4] = u32(r.ns) | u32(transmute(u8)r.flags) << 8 | u32(r.args) << 16
		d[5] = u32(r.scope) if r.scope >= 0 else NONE
	}
	return data
}

@(private)
Fold :: struct {
	start, end, kind: u32,
}

@(private)
emit_folds :: proc(
	out: ^Arena,
	sa: ^Arena,
	pm: ^Pos_Map,
	src: []u8,
	toks: []Token,
	ents: []Entity,
) -> []u32 {
	folds: List(Fold)
	for e in ents {
		if e.kind != .Recipe && e.kind != .Function && e.kind != .Variable && e.kind != .Setting {
			continue
		}
		sl, _ := pos_of(pm, toks[e.name_tok].start)
		el, _ := pos_of(pm, max(e.end, e.start))
		if el > sl {
			list_push(sa, &folds, Fold{sl, el, 0})
		}
	}

	// Multi-line tokens, delimiter pairs and runs of whole-line comments.
	Open :: struct {
		line: u32,
	}
	stack: [64]Open
	depth := 0
	run_start, run_end: u32 = NONE, NONE
	for t in toks {
		#partial switch t.kind {
		case .String, .Backtick, .Format_String_Start, .Format_String_Continue, .Format_String_End:
			sl, _ := pos_of(pm, t.start)
			el, _ := pos_of(pm, t.start + t.len)
			if el > sl {
				list_push(sa, &folds, Fold{sl, el, 0})
			}
		case .Paren_L, .Bracket_L, .Brace_L, .Interpolation_Start:
			if depth < len(stack) {l, _ := pos_of(pm, t.start); stack[depth] = {l}}
			depth += 1
		case .Paren_R, .Bracket_R, .Brace_R, .Interpolation_End:
			if depth > 0 {
				depth -= 1
				if depth < len(stack) {
					l, _ := pos_of(pm, t.start)
					// keep the closing line visible
					if l > stack[depth].line + 1 {
						list_push(sa, &folds, Fold{stack[depth].line, l - 1, 0})
					}
				}
			}
		case .Comment:
			l, _ := pos_of(pm, t.start)
			whole_line := true
			for b in src[pm.starts[l]:t.start] {
				if b != ' ' && b != '	' {whole_line = false; break}
			}
			if whole_line && run_end != NONE && l == run_end + 1 {
				run_end = l
			} else {
				if run_start != NONE && run_end > run_start {
					list_push(sa, &folds, Fold{run_start, run_end, 1})
				}
				run_start, run_end = NONE, NONE
				if whole_line {
					run_start, run_end = l, l
				}
			}
		}
	}
	if run_start != NONE && run_end > run_start {
		list_push(sa, &folds, Fold{run_start, run_end, 1})
	}

	data := push_array_nz(out, u32, folds.count * FOLD_STRIDE)
	j := 0
	for c := folds.first; c != nil; c = c.next {
		for f in c.items[:c.count] {
			data[j], data[j + 1], data[j + 2] = f.start, f.end, f.kind
			j += FOLD_STRIDE
		}
	}
	return data
}
