package jcore

// Recursive-descent parser mirroring just's src/parser.rs. It does not build an
// expression tree: it validates the grammar, assigns each identifier token a
// semantic role, and records definitions (entities) and references for the
// resolver. Errors are recovered per item (and per recipe line), so one typo does
// not hide the rest of the file.

Role :: enum u8 {
	None,
	Keyword,
	Recipe_Def,
	Recipe_Ref,
	Alias_Def,
	Variable_Def,
	Variable_Ref,
	Param_Def,
	Param_Ref,
	Function_Def,
	Function_Ref,
	Builtin_Function,
	Constant,
	Setting,
	Attribute,
	Attribute_Key,
	Module_Def,
	Module_Ref,
	String_Prefix,
}

Entity_Kind :: enum u8 {
	None,
	Recipe,
	Alias,
	Variable,
	Parameter,
	Function,
	Function_Param,
	Module,
	Import,
	Setting,
}

Entity_Flag :: enum u16 {
	Private,
	Exported,
	Quiet,
	Variadic_Plus,
	Variadic_Star,
	Has_Default,
	Optional,
	Eager,
	Shebang,
	Script_Attr,
	Shell_Attr,
	Doc_Attr,
	Has_Arg_Attr,
	Has_Body,
}
Entity_Flags :: bit_set[Entity_Flag;u16]

Entity :: struct {
	kind:         Entity_Kind,
	flags:        Entity_Flags,
	parent:       i32,
	name_tok:     i32,
	start, end:   u32, // whole item, attributes included
	detail_start: u32, // recipe: name..last parameter; variable, setting, parameter default: value
	detail_end:   u32,
	doc_tok:      i32, // comment token (or doc attribute string token if Doc_Attr)
	first_child:  i32, // first parameter entity
	child_count:  i32,
}

Namespace :: enum u8 {
	Variable,
	Recipe,
	Function,
	Module,
}

// Comment_Line: inside a recipe body line starting with '#' (skipped by just under
// `set ignore-comments`, so its interpolations are never evaluated).
Ref_Flag :: enum u8 {
	Def,
	Unresolved,
	Builtin,
	Comment_Line,
}
Ref_Flags :: bit_set[Ref_Flag;u8]

Ref :: struct {
	tok:         u32,
	target:      i32,
	scope:       i32, // entity whose parameters are visible, -1 for none
	param_limit: i32, // number of those parameters visible, -1 for all
	ns:          Namespace,
	flags:       Ref_Flags,
	args:        u8, // call argument count (saturating)
}

File_Flag :: enum u8 {
	Has_Import,
	Has_Module,
	Default_Script,
	Ignore_Comments,
}
File_Flags :: bit_set[File_Flag;u8]

@(private)
SCOPE_PENDING :: -2
@(private)
RECURSION_LIMIT :: 256
@(private)
MAX_ITEM_ATTRS :: 32

@(private)
Item_Tag :: enum u8 {
	Other,
	Newline,
	Comment,
}
@(private)
Hist :: struct {
	tag: Item_Tag,
	tok: i32,
}

@(private)
Ws_Candidate :: struct {
	recipe: i32,
	tok:    u32,
}

Parser :: struct {
	src:            []u8,
	toks:           []Token,
	sig:            []u32, // indices of significant (non-trivia) tokens; ends with Eof
	i:              int,
	arena:          ^Arena,
	diags:          ^Diag_Sink,
	ents:           List(Entity),
	refs:           List(Ref),
	expected:       bit_set[Token_Kind;u64],
	failed:         bool,
	depth:          int,
	scope:          i32,
	param_limit:    i32,
	last_end:       u32,
	file:           File_Flags,
	hist:           [8]Hist,
	hist_len:       int,
	hist_total:     int,
	attr_kinds:     [MAX_ITEM_ATTRS]i16,
	attr_toks:      [MAX_ITEM_ATTRS]u32,
	attr_count:     int,
	attr_first_tok: i32,
	attr_start:     u32,
	attr_ref_start: int,
	attr_doc_tok:   i32,
	attrs_taken:    bool,
	ws_candidates:  List(Ws_Candidate),
	settings_seen:  [len(BUILTIN_SETTINGS)]u32, // name token index + 1 of the first 'set'
}

parse_tokens :: proc(p: ^Parser) {
	p.scope = -1
	p.param_limit = -1
	accept(p, .Byte_Order_Mark)
	for cur(p).kind != .Eof {
		p.failed = false
		if cur(p).kind == .Dedent {advance(p); continue}

		parse_attributes(p)
		tag := Item_Tag.Other
		has_body := false
		if !p.failed {
			tag, has_body = parse_item(p)
		}

		if !p.failed && p.attr_count > 0 && !p.attrs_taken {
			t := p.toks[p.attr_first_tok]
			b := diag_begin(p.diags)
			sb_str(b, "extraneous attribute" if p.attr_count == 1 else "extraneous attributes")
			diag_end_tok(p.diags, t, .Error)
		}

		if p.failed {
			sync_item(p)
			hist_push(p, .Other, -1)
			continue
		}

		switch {
		case tag == .Newline:
			hist_push(p, .Newline, -1)
		case has_body:
			hist_push(p, .Other, -1)
			hist_push(p, .Newline, -1)
		case:
			if tag == .Comment {
				hist_push(p, .Comment, i32(p.sig[p.i - 1]))
			} else {
				hist_push(p, .Other, -1)
			}
			if t, ok := accept(p, .Comment); ok {
				hist_push(p, .Comment, i32(t))
			}
			if cur(p).kind != .Eof {
				if _, ok := expect(p, .Eol); ok {
					hist_push(p, .Newline, -1)
				} else {
					sync_item(p)
				}
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Token stream helpers

@(private)
cur :: #force_inline proc "contextless" (p: ^Parser) -> ^Token {
	return &p.toks[p.sig[p.i]]
}

@(private)
kind_at :: #force_inline proc "contextless" (p: ^Parser, off: int) -> Token_Kind {
	j := p.i + off
	return p.toks[p.sig[j]].kind if j < len(p.sig) else .Eof
}

@(private)
lexeme :: #force_inline proc "contextless" (p: ^Parser, ti: u32) -> []u8 {
	t := p.toks[ti]
	return p.src[t.start:][:t.len]
}

@(private)
next_is :: #force_inline proc "contextless" (p: ^Parser, k: Token_Kind) -> bool {
	p.expected += {k}
	return cur(p).kind == k
}

@(private)
next_are :: proc "contextless" (p: ^Parser, kinds: ..Token_Kind) -> bool {
	p.expected += {kinds[0]}
	for k, j in kinds {
		if kind_at(p, j) != k {
			return false
		}
	}
	return true
}

@(private)
line_is :: proc "contextless" (p: ^Parser, kinds: ..Token_Kind) -> bool {
	if !next_are(p, ..kinds) {
		return false
	}
	k := kind_at(p, len(kinds))
	return k == .Comment || k == .Eof || k == .Eol
}

@(private)
next_is_keyword :: proc "contextless" (p: ^Parser, kw: string) -> bool {
	t := cur(p)
	return t.kind == .Identifier && bytes_is(p.src[t.start:][:t.len], kw)
}

@(private)
advance :: proc "contextless" (p: ^Parser) -> u32 {
	p.expected = {}
	ti := p.sig[p.i]
	t := &p.toks[ti]
	#partial switch t.kind {
	case .Eol, .Indent, .Dedent, .Eof:
	case:
		p.last_end = t.start + t.len
	}
	if p.i < len(p.sig) - 1 {
		p.i += 1
	}
	return ti
}

@(private)
accept :: proc "contextless" (p: ^Parser, k: Token_Kind) -> (u32, bool) {
	if next_is(p, k) {
		return advance(p), true
	}
	return 0, false
}

@(private)
accepted :: #force_inline proc "contextless" (p: ^Parser, k: Token_Kind) -> bool {
	_, ok := accept(p, k)
	return ok
}

@(private)
expect :: proc(p: ^Parser, k: Token_Kind) -> (u32, bool) {
	if t, ok := accept(p, k); ok {
		return t, true
	}
	unexpected(p)
	return 0, false
}

@(private)
expect_eol :: proc(p: ^Parser) {
	accept(p, .Comment)
	if next_is(p, .Eof) {
		return
	}
	expect(p, .Eol)
}

@(private)
accept_keyword :: proc "contextless" (p: ^Parser, kw: string) -> bool {
	if !next_is_keyword(p, kw) {
		return false
	}
	t := advance(p)
	p.toks[t].role = .Keyword
	return true
}

@(private)
presume_keyword :: #force_inline proc "contextless" (p: ^Parser) {
	t := advance(p)
	p.toks[t].role = .Keyword
}

// x"..." (shell-expanded) and f"..." (format) prefixes are whitespace sensitive:
// the string must immediately follow the identifier.
@(private)
next_is_prefixed_string :: proc "contextless" (p: ^Parser, prefix: u8, format: bool) -> bool {
	ti := p.sig[p.i]
	t := p.toks[ti]
	if t.kind != .Identifier || t.len != 1 || p.src[t.start] != prefix {
		return false
	}
	if int(ti) + 1 >= len(p.toks) {
		return false
	}
	nk := p.toks[ti + 1].kind
	return nk == .String || (format && nk == .Format_String_Start)
}

TOKEN_KIND_NAMES := [Token_Kind]string {
	.Unspecified            = "unspecified",
	.Ampersand_Ampersand    = "'&&'",
	.Asterisk               = "'*'",
	.At                     = "'@'",
	.Backtick               = "backtick",
	.Bang                   = "'!'",
	.Bang_Equals            = "'!='",
	.Bang_Tilde             = "'!~'",
	.Bar_Bar                = "'||'",
	.Brace_L                = "'{'",
	.Brace_R                = "'}'",
	.Bracket_L              = "'['",
	.Bracket_R              = "']'",
	.Byte_Order_Mark        = "byte order mark",
	.Colon                  = "':'",
	.Colon_Colon            = "'::'",
	.Colon_Equals           = "':='",
	.Comma                  = "','",
	.Comment                = "comment",
	.Dedent                 = "dedent",
	.Dollar                 = "'$'",
	.Eof                    = "end of file",
	.Eol                    = "end of line",
	.Equals                 = "'='",
	.Equals_Equals          = "'=='",
	.Equals_Tilde           = "'=~'",
	.Format_String_Continue = "format string continue",
	.Format_String_End      = "format string end",
	.Format_String_Start    = "format string",
	.Identifier             = "identifier",
	.Indent                 = "indent",
	.Interpolation_End      = "'}}'",
	.Interpolation_Start    = "'{{'",
	.Paren_L                = "'('",
	.Paren_R                = "')'",
	.Plus                   = "'+'",
	.Plus_Plus              = "'++'",
	.Question_Mark          = "?",
	.Slash                  = "'/'",
	.String                 = "string",
	.Text                   = "command text",
	.Whitespace             = "whitespace",
	.Dropped_Comment        = "comment",
}

@(private)
unexpected :: proc(p: ^Parser) {
	if p.failed {
		return
	}
	p.failed = true
	t := cur(p)
	if t.kind == .Unspecified {
		return // the lexer already reported this byte
	}
	b := diag_begin(p.diags)
	sb_str(b, "expected ")
	exp := p.expected - {.Byte_Order_Mark}
	n := card(exp)
	i := 0
	for k in Token_Kind {
		if k not_in exp {
			continue
		}
		if i > 0 {
			if n > 2 {
				sb_str(b, ",")
			}
			sb_str(b, " ")
			if i == n - 1 {
				sb_str(b, "or ")
			}
		}
		sb_str(b, TOKEN_KIND_NAMES[k])
		i += 1
	}
	if n == 0 {
		sb_str(b, "something else")
	}
	sb_str(b, ", but found ")
	sb_str(b, TOKEN_KIND_NAMES[t.kind])
	start := int(t.start)
	end := int(t.start + t.len)
	if t.kind == .Indent || t.kind == .Dedent || t.kind == .Eof {
		end = start
	}
	// Like just, report a missing token at the end of the last line rather than on
	// the empty line after the final newline.
	if t.kind == .Eof || t.kind == .Dedent {
		for start > 0 && (p.src[start - 1] == '\n' || p.src[start - 1] == '\r') {
			start -= 1
		}
		end = start
	}
	diag_end(p.diags, start, end, .Error)
}

@(private)
error_at :: proc(p: ^Parser, ti: u32, msg: string) {
	t := p.toks[ti]
	diag_add(p.diags, int(t.start), int(t.start + t.len), .Error, msg)
}

@(private)
error_name :: proc(p: ^Parser, ti: u32, sev: Severity, before: string, name: []u8, after: string) {
	t := p.toks[ti]
	b := diag_begin(p.diags)
	sb_str(b, before); sb_bytes(b, name); sb_str(b, after)
	diag_end_tok(p.diags, t, sev)
}

@(private)
sync_item :: proc(p: ^Parser) {
	loop: for {
		#partial switch cur(p).kind {
		case .Eof:
			return
		case .Eol:
			advance(p); break loop
		case .Indent:
			skip_block(p); break loop
		case:
			advance(p)
		}
	}
	for cur(p).kind == .Indent {
		skip_block(p)
	}
}

@(private)
skip_block :: proc(p: ^Parser) {
	depth := 0
	for {
		#partial switch cur(p).kind {
		case .Eof:
			return
		case .Indent:
			depth += 1
		case .Dedent:
			depth -= 1
			advance(p)
			if depth <= 0 {
				return
			}
			continue
		}
		advance(p)
	}
}

@(private)
hist_push :: proc "contextless" (p: ^Parser, tag: Item_Tag, tok: i32) {
	if p.hist_len == len(p.hist) {
		for j in 1 ..< len(p.hist) {
			p.hist[j - 1] = p.hist[j]
		}
		p.hist_len -= 1
	}
	p.hist[p.hist_len] = Hist{tag, tok}
	p.hist_len += 1
	p.hist_total += 1
}

// just's take_doc_comment: a comment on the line right before the item (attributes
// in between are fine), itself preceded by a newline or the start of the file.
@(private)
take_doc_comment :: proc "contextless" (p: ^Parser) -> i32 {
	if p.attr_doc_tok >= 0 {
		return -1
	}
	if p.hist_total < 2 || p.hist_len < 2 {
		return -1
	}
	last := p.hist[p.hist_len - 1]
	prev := p.hist[p.hist_len - 2]
	if last.tag != .Newline || prev.tag != .Comment {
		return -1
	}
	first: bool
	if p.hist_total == 2 {
		first = true
	} else if p.hist_len >= 3 {
		if p.hist[p.hist_len - 3].tag != .Newline {
			return -1
		}
		first = false
	} else {
		return -1
	}
	text := lexeme(p, u32(prev.tok))
	if first && len(text) >= 2 && text[1] == '!' {
		return -1
	}
	empty := true
	for c in text[1:] {
		if c != ' ' && c != '\t' && c != '\r' {empty = false; break}
	}
	if empty {
		return -1
	}
	p.hist_len -= 2
	p.hist_total -= 2
	return prev.tok
}

@(private)
new_entity :: proc(
	p: ^Parser,
	kind: Entity_Kind,
	name_tok: u32,
	parent: i32 = -1,
) -> (
	^Entity,
	i32,
) {
	t := p.toks[name_tok]
	e := list_push(
		p.arena,
		&p.ents,
		Entity {
			kind = kind,
			parent = parent,
			name_tok = i32(name_tok),
			start = t.start,
			end = t.start + t.len,
			detail_start = t.start,
			detail_end = t.start + t.len,
			doc_tok = -1,
			first_child = -1,
		},
	)
	idx := i32(p.ents.count - 1)
	// Imports are named by a string token, which is not a symbol (and may span lines).
	if kind != .Import {
		list_push(
			p.arena,
			&p.refs,
			Ref{tok = name_tok, target = idx, scope = -1, param_limit = -1, flags = {.Def}},
		)
	}
	return e, idx
}

@(private)
add_ref :: proc(p: ^Parser, ti: u32, ns: Namespace, args: int = 0) {
	list_push(
		p.arena,
		&p.refs,
		Ref {
			tok = ti,
			target = -1,
			scope = p.scope,
			param_limit = p.param_limit,
			ns = ns,
			args = u8(min(args, 255)),
		},
	)
}

@(private)
item_start :: #force_inline proc "contextless" (p: ^Parser, name_tok: u32) -> u32 {
	return p.attr_start if p.attr_count > 0 else p.toks[name_tok].start
}

// ---------------------------------------------------------------------------
// Items

@(private)
parse_item :: proc(p: ^Parser) -> (tag: Item_Tag, has_body: bool) {
	if _, ok := accept(p, .Comment); ok {
		return .Comment, false
	}
	if accepted(p, .Eol) {
		return .Newline, false
	}

	if next_is(p, .Identifier) {
		p.attrs_taken = true
		lx := lexeme(p, p.sig[p.i])
		switch {
		case bytes_is(lx, "alias") && next_are(p, .Identifier, .Identifier, .Colon_Equals):
			parse_alias(p)
		case bytes_is(lx, "eager") && next_are(p, .Identifier, .Identifier, .Colon_Equals):
			presume_keyword(p)
			parse_assignment(p, {.Eager})
		case bytes_is(lx, "export") && next_are(p, .Identifier, .Identifier, .Colon_Equals):
			presume_keyword(p)
			parse_assignment(p, {.Exported})
		case bytes_is(lx, "unexport") && line_is(p, .Identifier, .Identifier):
			presume_keyword(p)
			n := advance(p)
			p.toks[n].role = .Variable_Ref
			check_attributes(p, "unexport", n, nil)
		case bytes_is(lx, "import") &&
		     (next_are(p, .Identifier, .Identifier, .String) ||
				     next_are(p, .Identifier, .Question_Mark) ||
				     next_are(p, .Identifier, .String)):
			kw := p.sig[p.i]
			presume_keyword(p)
			optional := accepted(p, .Question_Mark)
			s, ok := parse_string_literal(p)
			if !ok {
				return
			}
			e, _ := new_entity(p, .Import, s)
			e.start = item_start(p, kw)
			e.end = p.last_end
			if optional {
				e.flags += {.Optional}
			}
			p.file += {.Has_Import}
			check_attributes(p, "import", s, nil)
		case bytes_is(lx, "mod") &&
		     (line_is(p, .Identifier, .Identifier) ||
				     next_are(p, .Identifier, .Identifier, .Identifier, .String) ||
				     next_are(p, .Identifier, .Identifier, .String) ||
				     next_are(p, .Identifier, .Question_Mark)):
			kw := p.sig[p.i]
			presume_keyword(p)
			optional := accepted(p, .Question_Mark)
			n, ok := expect(p, .Identifier)
			if !ok {
				return
			}
			p.toks[n].role = .Module_Def
			e, _ := new_entity(p, .Module, n)
			e.start = item_start(p, kw)
			if optional {
				e.flags += {.Optional}
			}
			if next_is(p, .String) || next_are(p, .Identifier, .String) {
				if _, ok2 := parse_string_literal(p); !ok2 {
					return
				}
			}
			e.end = p.last_end
			p.file += {.Has_Module}
			check_attributes(p, "module", n, {"doc", "group", "private"})
			e.doc_tok = p.attr_doc_tok if p.attr_doc_tok >= 0 else take_doc_comment(p)
			if p.attr_doc_tok >= 0 {
				e.flags += {.Doc_Attr}
			}
		case bytes_is(lx, "set") &&
		     (next_are(p, .Identifier, .Identifier, .Colon_Equals) ||
				     line_is(p, .Identifier, .Identifier)):
			parse_set(p)
		case:
			if next_are(p, .Identifier, .Paren_L) {
				parse_function_definition(p)
			} else if next_are(p, .Identifier, .Colon_Equals) {
				parse_assignment(p, {})
			} else {
				has_body = parse_recipe(p, false)
			}
		}
		return .Other, has_body
	}

	if next_is(p, .At) {
		p.attrs_taken = true
		advance(p)
		return .Other, parse_recipe(p, true)
	}

	unexpected(p)
	return .Other, false
}

@(private)
check_attributes :: proc(p: ^Parser, item_kind: string, name_tok: u32, valid: []string) {
	for i in 0 ..< min(p.attr_count, MAX_ITEM_ATTRS) {
		ai := p.attr_kinds[i]
		if ai < 0 {
			continue
		}
		a := BUILTIN_ATTRIBUTES[ai]
		if .Enabler in a.flags {
			continue
		}
		ok := false
		for v in valid {
			if v == a.name {ok = true; break}
		}
		if ok {
			continue
		}
		t := p.toks[name_tok]
		b := diag_begin(p.diags)
		sb_str(b, item_kind); sb_str(b, " `"); sb_bytes(b, p.src[t.start:][:t.len])
		sb_str(b, "` has invalid attribute `"); sb_str(b, a.name); sb_str(b, "`")
		diag_end_tok(p.diags, t, .Error)
		return
	}
}

@(private)
has_attr :: proc "contextless" (p: ^Parser, name: string) -> bool {
	for i in 0 ..< min(p.attr_count, MAX_ITEM_ATTRS) {
		ai := p.attr_kinds[i]
		if ai >= 0 && BUILTIN_ATTRIBUTES[ai].name == name {
			return true
		}
	}
	return false
}

@(private)
parse_attributes :: proc(p: ^Parser) {
	p.attr_count = 0
	p.attr_first_tok = -1
	p.attr_ref_start = p.refs.count
	p.attr_doc_tok = -1
	p.attrs_taken = false

	for {
		tb, ok := accept(p, .Bracket_L)
		if !ok {
			return
		}
		if p.attr_first_tok < 0 {
			p.attr_first_tok = i32(tb)
			p.attr_start = p.toks[tb].start
		}
		saved_scope := p.scope
		p.scope = SCOPE_PENDING
		defer p.scope = saved_scope
		for {
			n, ok2 := expect(p, .Identifier)
			if !ok2 {
				return
			}
			p.toks[n].role = .Attribute
			ai := find_builtin_attribute(lexeme(p, n))
			if ai < 0 {
				error_name(p, n, .Warning, "unknown attribute `", lexeme(p, n), "`")
			}
			if ai >= 0 && .Repeatable not_in BUILTIN_ATTRIBUTES[ai].flags {
				for k in 0 ..< min(p.attr_count, MAX_ITEM_ATTRS) {
					if p.attr_kinds[k] != i16(ai) {
						continue
					}
					first_line := line_number(p, p.toks[p.attr_toks[k]].start)
					b := diag_begin(p.diags)
					sb_str(
						b,
						"attribute `",
					); sb_str(b, BUILTIN_ATTRIBUTES[ai].name); sb_str(b, "` first used on line ")
					sb_uint(
						b,
						u64(first_line),
					); sb_str(b, " is duplicated on line "); sb_uint(b, u64(line_number(p, p.toks[n].start)))
					t := p.toks[n]
					diag_end_tok(p.diags, t, .Error)
					break
				}
			}
			if p.attr_count < MAX_ITEM_ATTRS {
				p.attr_kinds[p.attr_count] = i16(ai)
				p.attr_toks[p.attr_count] = n
			}
			p.attr_count += 1
			positional := 0
			is_doc := bytes_is(lexeme(p, n), "doc")
			kwargs := ai >= 0 && .Keyword_Args in BUILTIN_ATTRIBUTES[ai].flags

			if accepted(p, .Colon) {
				if is_doc {
					p.attr_doc_tok = i32(p.sig[p.i])
				}
				parse_expression(p)
				positional = 1
			} else if accepted(p, .Paren_L) {
				if !next_is(p, .Paren_R) {
					for {
						if kwargs &&
						   next_is(p, .Identifier) &&
						   !next_is_prefixed_string(p, 'x', false) {
							k := advance(p)
							p.toks[k].role = .Attribute_Key
							if accepted(p, .Equals) {
								parse_expression(p)
							}
						} else {
							if is_doc && p.attr_doc_tok < 0 {
								p.attr_doc_tok = i32(p.sig[p.i])
							}
							parse_expression(p)
							positional += 1
						}
						if p.failed {
							return
						}
						if !accepted(p, .Comma) || next_is(p, .Paren_R) {
							break
						}
					}
				}
				if _, ok3 := expect(p, .Paren_R); !ok3 {
					return
				}
			}
			if p.failed {
				return
			}
			if ai >= 0 {
				check_attribute_arity(p, n, BUILTIN_ATTRIBUTES[ai], positional)
			}
			if !accepted(p, .Comma) {
				break
			}
		}
		if _, ok4 := expect(p, .Bracket_R); !ok4 {
			return
		}
		accept(p, .Comment)
		expect_eol(p)
		if p.failed {
			return
		}
	}
}

@(private)
line_number :: proc "contextless" (p: ^Parser, off: u32) -> int {
	n := 1
	for c in p.src[:off] {
		if c == '\n' {
			n += 1
		}
	}
	return n
}

@(private)
count_noun :: proc "contextless" (b: ^Str_Buf, n: int, noun: string) {
	sb_uint(b, u64(n)); sb_str(b, " "); sb_str(b, noun)
	if n != 1 {
		sb_str(b, "s")
	}
}

@(private)
check_attribute_arity :: proc(p: ^Parser, n: u32, a: Builtin_Attribute, found: int) {
	lo, hi := int(a.min_args), int(a.max_args)
	if found >= lo && (a.max_args == VARIADIC || found <= hi) {
		return
	}
	t := p.toks[n]
	b := diag_begin(p.diags)
	sb_str(
		b,
		"attribute `",
	); sb_str(b, a.name); sb_str(b, "` got "); count_noun(b, found, "argument"); sb_str(b, " but takes ")
	switch {
	case lo == hi:
		count_noun(b, lo, "argument")
	case found < lo:
		sb_str(b, "at least "); count_noun(b, lo, "argument")
	case:
		sb_str(b, "at most "); count_noun(b, hi, "argument")
	}
	diag_end_tok(p.diags, t, .Error)
}

// An item is private with [private] or a leading underscore in its name.
@(private)
is_private :: proc(p: ^Parser, name_tok: u32) -> bool {
	return has_attr(p, "private") || lexeme(p, name_tok)[0] == '_'
}

// Attribute expressions may see the parameters of the recipe they decorate.
@(private)
bind_attribute_refs :: proc(p: ^Parser, scope: i32) {
	if p.attr_count == 0 || p.attr_ref_start >= p.refs.count {
		return
	}
	base := 0 // index of the chunk's first item
	for c := p.refs.first; c != nil; base, c = base + c.count, c.next {
		if base + c.count <= p.attr_ref_start {
			continue // whole chunk precedes the attributes
		}
		for j in max(p.attr_ref_start - base, 0) ..< c.count {
			if c.items[j].scope == SCOPE_PENDING {
				c.items[j].scope = scope
			}
		}
	}
}

@(private)
parse_alias :: proc(p: ^Parser) {
	kw := p.sig[p.i]
	presume_keyword(p)
	n := advance(p)
	p.toks[n].role = .Alias_Def
	e, _ := new_entity(p, .Alias, n)
	e.start = item_start(p, kw)
	if is_private(p, n) {
		e.flags += {.Private}
	}
	advance(p) // ':=' (or '=')
	e.detail_start = cur(p).start
	parse_namepath(p)
	e.detail_end = p.last_end
	e.end = p.last_end
	check_attributes(p, "alias", n, {"private"})
}

@(private)
parse_namepath :: proc(p: ^Parser) -> bool {
	first, ok := expect(p, .Identifier)
	if !ok {
		return false
	}
	if !next_is(p, .Colon_Colon) {
		p.toks[first].role = .Recipe_Ref
		add_ref(p, first, .Recipe)
		return true
	}
	p.toks[first].role = .Module_Ref
	add_ref(p, first, .Module)
	last := first
	for accepted(p, .Colon_Colon) {
		n, ok2 := expect(p, .Identifier)
		if !ok2 {
			return false
		}
		p.toks[n].role = .Module_Ref
		last = n
	}
	p.toks[last].role = .Recipe_Ref
	return true
}

@(private)
parse_assignment :: proc(p: ^Parser, flags: Entity_Flags) {
	kw_start := cur(p).start
	if (.Eager in flags || .Exported in flags) && p.i > 0 {
		kw_start = p.toks[p.sig[p.i - 1]].start
	}
	n := advance(p)
	p.toks[n].role = .Variable_Def
	e, _ := new_entity(p, .Variable, n)
	e.flags = flags
	e.start = p.attr_start if p.attr_count > 0 else kw_start
	if is_private(p, n) {
		e.flags += {.Private}
	}
	advance(p) // ':='
	e.detail_start = cur(p).start
	parse_expression(p)
	e.detail_end = p.last_end
	e.end = p.last_end
	check_attributes(p, "assignment", n, {"private"})
}

@(private)
parse_function_definition :: proc(p: ^Parser) {
	n := advance(p)
	p.toks[n].role = .Function_Def
	e, fi := new_entity(p, .Function, n)
	e.start = item_start(p, n)
	check_attributes(p, "function", n, nil)
	advance(p) // '('
	e.first_child = i32(p.ents.count)
	for !next_is(p, .Paren_R) {
		pn, ok := expect(p, .Identifier)
		if !ok {
			return
		}
		p.toks[pn].role = .Param_Def
		name := lexeme(p, pn)
		for c := e.first_child; c < i32(p.ents.count); c += 1 {
			// entities are pushed contiguously, so the parameters are a run in the list
			if bytes_is_bytes(lexeme(p, u32(list_at(&p.ents, int(c)).name_tok)), name) {
				error_name(p, pn, .Error, "duplicate function parameter `", name, "`")
				break
			}
		}
		new_entity(p, .Function_Param, pn, fi)
		e.child_count += 1
		if !accepted(p, .Comma) {
			break
		}
	}
	if _, ok := expect(p, .Paren_R); !ok {
		return
	}
	e.detail_end = p.last_end
	if _, ok := expect(p, .Colon_Equals); !ok {
		return
	}
	p.scope = fi
	parse_expression(p)
	p.scope = -1
	e.end = p.last_end
}

@(private)
parse_set :: proc(p: ^Parser) {
	kw := p.sig[p.i]
	presume_keyword(p)
	n := advance(p)
	p.toks[n].role = .Setting
	e, _ := new_entity(p, .Setting, n)
	e.start = item_start(p, kw)
	check_attributes(p, "setting", n, nil)
	name := lexeme(p, n)
	si := find_builtin_setting(name)

	defer e.end = p.last_end
	if si < 0 {
		error_name(p, n, .Warning, "unknown setting `", name, "`")
		if accepted(p, .Colon_Equals) {
			e.detail_start = cur(p).start
			parse_expression(p)
			e.detail_end = p.last_end
		}
		return
	}

	// Items gated by OS attributes ([linux], [windows], ...) may legitimately repeat.
	gated := false
	for k in 0 ..< min(p.attr_count, MAX_ITEM_ATTRS) {
		if ak := p.attr_kinds[k]; ak >= 0 && .Enabler in BUILTIN_ATTRIBUTES[ak].flags {
			gated = true
		}
	}
	if gated {
	} else if first := p.settings_seen[si]; first != 0 {
		b := diag_begin(p.diags)
		sb_str(b, "setting `"); sb_bytes(b, name); sb_str(b, "` first set on line ")
		sb_uint(
			b,
			u64(line_number(p, p.toks[first - 1].start)),
		); sb_str(b, " is redefined on line ")
		sb_uint(b, u64(line_number(p, p.toks[n].start)))
		t := p.toks[n]
		diag_end_tok(p.diags, t, .Error)
	} else {
		p.settings_seen[si] = n + 1
	}

	switch BUILTIN_SETTINGS[si].kind {
	case .Bool:
		truthy := true
		if accepted(p, .Colon_Equals) {
			v, ok := expect(p, .Identifier)
			if !ok {
				return
			}
			e.detail_start = p.toks[v].start
			e.detail_end = p.last_end
			lx := lexeme(p, v)
			if bytes_is(lx, "true") || bytes_is(lx, "false") {
				p.toks[v].role = .Keyword
				truthy = bytes_is(lx, "true")
			} else {
				error_name(
					p,
					v,
					.Error,
					"expected keyword `true` or `false` but found identifier `",
					lx,
					"`",
				)
			}
		}
		if truthy && bytes_is(name, "default-script") {
			p.file += {.Default_Script}
		}
		if truthy && bytes_is(name, "ignore-comments") {
			p.file += {.Ignore_Comments}
		}
	case .Value:
		if _, ok := expect(p, .Colon_Equals); !ok {
			return
		}
		e.detail_start = cur(p).start
		parse_expression(p)
		e.detail_end = p.last_end
	case .List:
		if _, ok := expect(p, .Colon_Equals); !ok {
			return
		}
		e.detail_start = cur(p).start
		if _, ok := expect(p, .Bracket_L); !ok {
			return
		}
		parse_expression(p)
		if p.failed {
			return
		}
		if accepted(p, .Comma) {
			for !next_is(p, .Bracket_R) {
				parse_expression(p)
				if p.failed {
					return
				}
				if !accepted(p, .Comma) {
					break
				}
			}
		}
		expect(p, .Bracket_R)
		e.detail_end = p.last_end
	}
}

// ---------------------------------------------------------------------------
// Recipes

@(private)
parse_recipe :: proc(p: ^Parser, quiet: bool) -> (has_body: bool) {
	n, ok := expect(p, .Identifier)
	if !ok {
		return false
	}
	p.toks[n].role = .Recipe_Def
	e, ri := new_entity(p, .Recipe, n)
	e.start = item_start(p, n)
	if quiet {
		e.flags += {.Quiet}
	}
	if is_private(p, n) {
		e.flags += {.Private}
	}
	if has_attr(p, "script") {
		e.flags += {.Script_Attr}
	}
	if has_attr(p, "shell") {
		e.flags += {.Shell_Attr}
	}
	if has_attr(p, "arg") {
		e.flags += {.Has_Arg_Attr}
	}
	bind_attribute_refs(p, ri)
	Conflict :: struct {
		a, b: string,
	}
	for c in ([?]Conflict{{"no-cd", "working-directory"}, {"exit-message", "no-exit-message"}, {"script", "shell"}}) {
		if has_attr(p, c.a) && has_attr(p, c.b) {
			t := p.toks[n]
			b := diag_begin(p.diags)
			sb_str(
				b,
				"recipe `",
			); sb_bytes(b, lexeme(p, n)); sb_str(b, "` has both `["); sb_str(b, c.a)
			sb_str(b, "]` and `["); sb_str(b, c.b); sb_str(b, "]` attributes")
			diag_end_tok(p.diags, t, .Error)
		}
	}

	p.scope = ri
	defer p.scope = -1
	e.first_child = i32(p.ents.count)

	passed_default := false
	for next_is(p, .Identifier) || next_is(p, .Dollar) {
		if !parse_parameter(p, e, ri, {}, &passed_default) {
			return false
		}
	}
	variadic: Entity_Flags
	if accepted(p, .Plus) {
		variadic = {.Variadic_Plus}
	} else if accepted(p, .Asterisk) {
		variadic = {.Variadic_Star}
	}
	if variadic != {} {
		if !parse_parameter(p, e, ri, variadic, &passed_default) {
			return false
		}
		if cur(p).kind == .Identifier {
			error_name(
				p,
				p.sig[p.i],
				.Error,
				"parameter `",
				lexeme(p, p.sig[p.i]),
				"` follows variadic parameter",
			)
			p.failed = true
			return false
		}
	}
	e.detail_end = p.last_end

	if _, ok2 := expect(p, .Colon); !ok2 {
		return false
	}

	for accept_dependency(p) {}
	if p.failed {
		return false
	}
	if accepted(p, .Ampersand_Ampersand) {
		count := 0
		for accept_dependency(p) {
			count += 1
		}
		if p.failed {
			return false
		}
		if count == 0 {unexpected(p); return false}
	}
	e.end = p.last_end

	if next_are(p, .Comment, .Eol, .Indent) {
		accept(p, .Comment)
	}
	if next_are(p, .Eol, .Indent) {
		expect(p, .Eol)
	}

	has_body = parse_body(p, e, ri)
	if has_body {
		e.flags += {.Has_Body}
	}
	e.end = max(e.end, p.last_end)

	if p.attr_doc_tok >= 0 {
		e.doc_tok = p.attr_doc_tok
		e.flags += {.Doc_Attr}
	} else {
		e.doc_tok = take_doc_comment(p)
	}
	return has_body
}

@(private)
parse_parameter :: proc(
	p: ^Parser,
	recipe: ^Entity,
	ri: i32,
	variadic: Entity_Flags,
	passed_default: ^bool,
) -> bool {
	dollar := accepted(p, .Dollar)
	n, ok := expect(p, .Identifier)
	if !ok {
		return false
	}
	p.toks[n].role = .Param_Def
	name := lexeme(p, n)
	index := recipe.child_count
	for c in 0 ..< index {
		pe := list_at(&p.ents, int(recipe.first_child + c))
		if bytes_is_bytes(lexeme(p, u32(pe.name_tok)), name) {
			t := p.toks[n]
			b := diag_begin(p.diags)
			sb_str(b, "recipe `"); sb_bytes(b, lexeme(p, u32(recipe.name_tok)))
			sb_str(b, "` has duplicate parameter `"); sb_bytes(b, name); sb_str(b, "`")
			diag_end_tok(p.diags, t, .Error)
			break
		}
	}
	pe, _ := new_entity(p, .Parameter, n, ri)
	pe.flags = variadic
	if dollar {
		pe.flags += {.Exported}
		pe.start = p.toks[p.sig[p.i - 2]].start
	}
	recipe.child_count += 1

	if accepted(p, .Equals) {
		pe.flags += {.Has_Default}
		pe.detail_start = cur(p).start // detail: the default value
		p.param_limit = index
		parse_value(p)
		pe.detail_end = p.last_end
		p.param_limit = -1
		if p.failed {
			return false
		}
	}
	pe.end = p.last_end

	if .Has_Arg_Attr not_in recipe.flags {
		if .Has_Default in pe.flags {
			passed_default^ = true
		} else if passed_default^ && .Variadic_Star not_in variadic {
			error_name(
				p,
				n,
				.Error,
				"non-default parameter `",
				name,
				"` follows default parameter",
			)
		}
	}
	return true
}

@(private)
accept_dependency :: proc(p: ^Parser) -> bool {
	if p.failed {
		return false
	}
	if next_is(p, .Identifier) {
		return parse_namepath(p)
	}
	if next_is(p, .Asterisk) || next_is(p, .Paren_L) {
		star, mapped := accept(p, .Asterisk)
		if _, ok := expect(p, .Paren_L); !ok {
			return false
		}
		if !parse_namepath(p) {
			return false
		}
		starred: u32
		have_starred := false
		for !p.failed && !accepted(p, .Paren_R) {
			if t, ok := accept(p, .Asterisk); ok {
				if have_starred {
					error_at(p, t, "mapped dependencies may not have multiple starred arguments")
				}
				starred, have_starred = t, true
				parse_value(p)
			} else {
				parse_expression(p)
			}
		}
		if p.failed {
			return false
		}
		if mapped && !have_starred {
			error_at(p, star, "mapped dependencies must have starred argument")
		}
		if !mapped && have_starred {
			error_at(p, starred, "starred arguments may not be used outside mapped dependencies")
		}
		return true
	}
	return false
}

@(private)
parse_body :: proc(p: ^Parser, recipe: ^Entity, ri: i32) -> bool {
	if !accepted(p, .Indent) {
		return false
	}
	first_line := true
	continued := false
	for {
		if accepted(p, .Dedent) {
			break
		}
		if cur(p).kind == .Eof {
			break
		}
		if accepted(p, .Eol) {first_line = false; continued = false; continue}

		first_text: i32 = -1
		line_refs := p.refs.count
		first_fragment := true
		last_is_text := false
		last_text: u32
		for !p.failed {
			if accepted(p, .Eol) {
				break
			}
			if next_is(p, .Dedent) || cur(p).kind == .Eof {
				break
			}
			if t, ok := accept(p, .Text); ok {
				if first_fragment {
					first_text = i32(t)
				}
				last_is_text = true
				last_text = t
			} else if accepted(p, .Interpolation_Start) {
				last_is_text = false
				parse_expression(p)
				if !p.failed {
					expect(p, .Interpolation_End)
				}
			} else {
				unexpected(p)
			}
			first_fragment = false
		}
		if p.failed {
			for {
				k := cur(p).kind
				if k == .Eol {advance(p); break}
				if k == .Dedent || k == .Eof {
					break
				}
				advance(p)
			}
			p.failed = false
		}

		if first_text >= 0 {
			text := lexeme(p, u32(first_text))
			// just skips comment lines only in linewise recipes, never on a continued line
			if text[0] == '#' &&
			   !continued &&
			   .Shebang not_in recipe.flags &&
			   .Script_Attr not_in recipe.flags {
				for i in line_refs ..< p.refs.count {
					list_at(&p.refs, i).flags += {.Comment_Line}
				}
			}
			if first_line && len(text) >= 2 && text[0] == '#' && text[1] == '!' {
				recipe.flags += {.Shebang}
			}
			if !continued && (text[0] == ' ' || text[0] == '\t') {
				list_push(p.arena, &p.ws_candidates, Ws_Candidate{ri, u32(first_text)})
			}
		}
		lt := lexeme(p, last_text) if last_is_text else nil
		continued = last_is_text && len(lt) > 0 && lt[len(lt) - 1] == '\\'
		first_line = false
	}
	return true
}

// ---------------------------------------------------------------------------
// Expressions

// Recursion guard for the expression parser: reports the limit once and fails the item.
@(private)
enter :: proc(p: ^Parser) -> bool {
	if p.depth >= RECURSION_LIMIT {
		if !p.failed {
			t := cur(p)
			diag_add(
				p.diags,
				int(t.start),
				int(t.start + t.len),
				.Error,
				"parsing recursion depth exceeded",
			)
		}
		p.failed = true
		return false
	}
	p.depth += 1
	return true
}

@(private)
parse_expression :: proc(p: ^Parser) {
	if p.failed {
		return
	}
	if !enter(p) {
		return
	}
	defer p.depth -= 1

	parse_disjunct(p)
	if !p.failed && accepted(p, .Bar_Bar) {
		parse_expression(p)
	}
}

@(private)
parse_disjunct :: proc(p: ^Parser) {
	parse_comparison(p)
	if !p.failed && accepted(p, .Ampersand_Ampersand) {
		parse_disjunct(p)
	}
}

@(private)
parse_comparison :: proc(p: ^Parser) {
	parse_conjunct(p)
	if p.failed {
		return
	}
	if accepted(p, .Bang_Equals) ||
	   accepted(p, .Equals_Tilde) ||
	   accepted(p, .Bang_Tilde) ||
	   accepted(p, .Equals_Equals) {
		parse_conjunct(p)
	}
}

@(private)
parse_conjunct :: proc(p: ^Parser) {
	if p.failed {
		return
	}
	if !enter(p) {
		return
	}
	defer p.depth -= 1

	if next_is_keyword(p, "if") {
		parse_conditional(p)
		return
	}
	if accepted(p, .Slash) {
		parse_conjunct(p)
		return
	}
	parse_value(p)
	if p.failed {
		return
	}
	if accepted(p, .Slash) || accepted(p, .Plus_Plus) || accepted(p, .Plus) {
		parse_conjunct(p)
	}
}

@(private)
parse_conditional :: proc(p: ^Parser) {
	presume_keyword(p) // if
	parse_expression(p)
	if p.failed {
		return
	}
	if _, ok := expect(p, .Brace_L); !ok {
		return
	}
	parse_expression(p)
	if p.failed {
		return
	}
	if _, ok := expect(p, .Brace_R); !ok {
		return
	}
	if accept_keyword(p, "else") {
		if next_is_keyword(p, "if") {
			if !enter(p) {
				return
			}
			parse_conditional(p)
			p.depth -= 1
		} else {
			if _, ok := expect(p, .Brace_L); !ok {
				return
			}
			parse_expression(p)
			if p.failed {
				return
			}
			expect(p, .Brace_R)
		}
	}
}

@(private)
parse_value :: proc(p: ^Parser) {
	if p.failed {
		return
	}
	if !enter(p) {
		return
	}
	defer p.depth -= 1

	switch {
	case accepted(p, .Bang):
		parse_value(p)
	case next_is(p, .String) || next_is_prefixed_string(p, 'x', false):
		parse_string_literal(p)
	case next_is_prefixed_string(p, 'f', true):
		parse_format_string(p)
	case next_is(p, .Backtick):
		check_string(p, advance(p), false)
	case next_is(p, .Identifier):
		if next_is_keyword(p, "assert") {
			presume_keyword(p)
			if _, ok := expect(p, .Paren_L); !ok {
				return
			}
			parse_expression(p)
			if p.failed {
				return
			}
			if accepted(p, .Comma) {
				parse_expression(p)
			}
			if p.failed {
				return
			}
			expect(p, .Paren_R)
			return
		}
		n := advance(p)
		if next_is(p, .Paren_L) {
			advance(p)
			args := 0
			for !next_is(p, .Paren_R) {
				parse_expression(p)
				if p.failed {
					return
				}
				args += 1
				if !accepted(p, .Comma) {
					break
				}
			}
			if _, ok := expect(p, .Paren_R); !ok {
				return
			}
			p.toks[n].role = .Function_Ref
			add_ref(p, n, .Function, args)
		} else {
			p.toks[n].role = .Variable_Ref
			add_ref(p, n, .Variable)
		}
	case accepted(p, .Paren_L):
		parse_expression(p)
		if p.failed {
			return
		}
		expect(p, .Paren_R)
	case accepted(p, .Bracket_L):
		for !next_is(p, .Bracket_R) {
			parse_expression(p)
			if p.failed {
				return
			}
			if !accepted(p, .Comma) {
				break
			}
		}
		expect(p, .Bracket_R)
	case:
		unexpected(p)
	}
}

@(private)
parse_string_literal :: proc(p: ^Parser) -> (u32, bool) {
	if next_is(p, .Identifier) {
		t := cur(p)
		if !(t.len == 1 && p.src[t.start] == 'x') {
			ti := p.sig[p.i]
			error_name(
				p,
				ti,
				.Error,
				"expected keyword `x` but found identifier `",
				lexeme(p, ti),
				"`",
			)
			p.failed = true
			return 0, false
		}
		x := advance(p)
		p.toks[x].role = .String_Prefix
	}
	s, ok := expect(p, .String)
	if ok {
		check_string(p, s, false)
	}
	return s, ok
}

// just's cook_string, as a validator: escape sequences in "..." / """...""" strings.
@(private)
check_string :: proc(p: ^Parser, ti: u32, format_part: bool) {
	t := p.toks[ti]
	if .Unterminated in t.flags {
		return
	}
	kind := String_Kind(t.sub)
	if string_kind_is_backtick(kind) {
		body := lexeme(p, ti)
		if kind == .Backtick && len(body) >= 3 && body[1] == '#' && body[2] == '!' {
			error_at(p, ti, "backticks may not start with `#!`")
		}
		return
	}
	if !string_kind_escapes(kind) {
		return
	}
	raw := lexeme(p, ti)
	open :=
		2 if (t.kind == .Format_String_Continue || t.kind == .Format_String_End) else len(STRING_DELIMS[kind])
	close :=
		2 if (t.kind == .Format_String_Start || t.kind == .Format_String_Continue) else len(STRING_DELIMS[kind])
	if len(raw) < open + close {
		return
	}
	text := raw[open:len(raw) - close]

	fail :: proc(p: ^Parser, ti: u32, before: string, c: []u8, after: string) {
		error_name(p, ti, .Error, before, c, after)
	}
	State :: enum {
		Initial,
		Backslash,
		Backslash_CR,
		Unicode,
		Unicode_Value,
	}
	state := State.Initial
	hex: u32 = 0
	hex_len := 0
	hex_start := 0
	for i := 0; i < len(text); i += 1 {
		c := text[i]
		switch state {
		case .Initial:
			if c == '\\' {
				state = .Backslash
			}
		case .Backslash:
			state = .Initial
			switch c {
			case 'u':
				state = .Unicode
			case 'n', 'r', 't', '\\', '\n', '"':
			case '\r':
				state = .Backslash_CR
			case:
				shown: [8]u8
				m := 0
				switch {
				case c == '\t':
					shown[0], shown[1] = '\\', 't'; m = 2
				case c >= 0x20 && c < 0x7f:
					shown[0] = c; m = 1
				case c < 0x80:
					shown[0], shown[1], shown[2], shown[3] = '\\', 'u', '{', HEX_DIGITS[c >> 4]
					shown[4], shown[5] = HEX_DIGITS[c & 15], '}'
					m = 6
				case:
					// multi-byte character: show it verbatim
					e := i + 1
					for e < len(text) && text[e] & 0xC0 == 0x80 {
						e += 1
					}
					fail(p, ti, "`\\", text[i:e], "` is not a valid escape sequence")
					return
				}
				fail(p, ti, "`\\", shown[:m], "` is not a valid escape sequence")
				return
			}
		case .Backslash_CR:
			if c !=
			   '\n' {fail(p, ti, "`\\", {'\\', 'r'}, "` is not a valid escape sequence"); return}
			state = .Initial
		case .Unicode:
			if c != '{' {
				e := i + 1
				for e < len(text) && text[e] & 0xC0 == 0x80 {
					e += 1
				}
				fail(
					p,
					ti,
					"expected unicode escape sequence delimiter `{` but found `",
					text[i:e],
					"`",
				)
				return
			}
			state = .Unicode_Value
			hex, hex_len, hex_start = 0, 0, i + 1
		case .Unicode_Value:
			switch c {
			case '}':
				if hex_len ==
				   0 {error_at(p, ti, "unicode escape sequences must not be empty"); return}
				if hex > 0x10FFFF || (hex >= 0xD800 && hex <= 0xDFFF) {
					fail(
						p,
						ti,
						"unicode escape sequence value `",
						text[hex_start:i],
						"` greater than maximum valid code point `10FFFF`",
					)
					return
				}
				state = .Initial
			case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
				d := u32(c - '0') if c <= '9' else (u32(c | 0x20) - 'a' + 10)
				hex = hex * 16 + d
				hex_len += 1
				if hex_len > 6 {
					fail(
						p,
						ti,
						"unicode escape sequence starting with `\\u{",
						text[hex_start:i + 1],
						"` longer than six hex digits",
					)
					return
				}
			case:
				e := i + 1
				for e < len(text) && text[e] & 0xC0 == 0x80 {
					e += 1
				}
				fail(p, ti, "expected hex digit [0-9A-Fa-f] but found `", text[i:e], "`")
				return
			}
		}
	}
	switch state {
	case .Initial:
	case .Backslash_CR:
		fail(p, ti, "`\\", {'\\', 'r'}, "` is not a valid escape sequence")
	case .Backslash, .Unicode, .Unicode_Value:
		if !format_part || state != .Backslash {
			error_at(p, ti, "unterminated unicode escape sequence")
		}
	}
}

@(private)
HEX_DIGITS := "0123456789ABCDEF"

@(private)
parse_format_string :: proc(p: ^Parser) {
	f := advance(p)
	p.toks[f].role = .String_Prefix
	start := cur(p).kind
	if start != .String && start != .Format_String_Start {unexpected(p); return}
	check_string(p, advance(p), true)
	more := start == .Format_String_Start
	for more && !p.failed {
		parse_expression(p)
		if p.failed {
			return
		}
		more = next_is(p, .Format_String_Continue)
		k := cur(p).kind
		if k != .Format_String_Continue && k != .Format_String_End {
			p.expected += {.Format_String_End}
			unexpected(p)
			return
		}
		check_string(p, advance(p), true)
	}
}
