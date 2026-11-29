package jcore

// Lexer: a faithful port of just's context-sensitive lexer (src/lexer.rs, just 1.59),
// made total. just stops at the first error; this lexer records a diagnostic and keeps
// going, so every byte of the input ends up in exactly one token (tokens tile the input).

Token_Kind :: enum u8 {
	Unspecified, // stray / erroneous bytes
	Ampersand_Ampersand,
	Asterisk,
	At,
	Backtick,
	Bang,
	Bang_Equals,
	Bang_Tilde,
	Bar_Bar,
	Brace_L,
	Brace_R,
	Bracket_L,
	Bracket_R,
	Byte_Order_Mark,
	Colon,
	Colon_Colon,
	Colon_Equals,
	Comma,
	Comment,
	Dedent,
	Dollar,
	Eof,
	Eol,
	Equals,
	Equals_Equals,
	Equals_Tilde,
	Format_String_Continue,
	Format_String_End,
	Format_String_Start,
	Identifier,
	Indent,
	Interpolation_End,
	Interpolation_Start,
	Paren_L,
	Paren_R,
	Plus,
	Plus_Plus,
	Question_Mark,
	Slash,
	String,
	Text,
	Whitespace,
	Dropped_Comment, // a comment inside delimiters: trivia for the parser, still a comment for colouring
}

Token_Flag :: enum u8 {
	Unterminated, // string/backtick that runs to end of file
}
Token_Flags :: bit_set[Token_Flag;u8]

Token :: struct {
	start: u32,
	len:   u32,
	kind:  Token_Kind,
	role:  Role, // assigned by the parser
	sub:   u8, // string kind for String/Backtick/Format* tokens
	flags: Token_Flags,
}

// String kinds, in the order just tests them (indented first).
String_Kind :: enum u8 {
	Backtick_Indented,
	Backtick,
	Double_Indented,
	Double,
	Single_Indented,
	Single,
}

STRING_DELIMS := [String_Kind]string {
	.Backtick_Indented = "```",
	.Backtick          = "`",
	.Double_Indented   = "\"\"\"",
	.Double            = "\"",
	.Single_Indented   = "'''",
	.Single            = "'",
}

string_kind_escapes :: #force_inline proc "contextless" (k: String_Kind) -> bool {
	return k == .Double || k == .Double_Indented
}
string_kind_is_backtick :: #force_inline proc "contextless" (k: String_Kind) -> bool {
	return k == .Backtick || k == .Backtick_Indented
}

Delimiter :: enum u8 {
	Paren,
	Bracket,
	Brace,
	Format_String,
}

@(private = "file")
MAX_DELIMS :: 256
@(private = "file")
MAX_INDENTS :: 128

@(private = "file")
Open_Delim :: struct {
	kind: Delimiter,
	sub:  String_Kind,
	line: u32, // 0-based line of the opener
	tok:  u32,
}

@(private = "file")
Span :: struct {
	start, len: u32,
}

Lexer :: struct {
	src:                  []u8,
	pos:                  int, // token_end
	tok_start:            int,
	line:                 u32, // line of 'pos'
	line_start:           int, // byte offset of the line containing 'pos'
	tokens:               ^List(Token),
	diags:                ^Diag_Sink,
	arena:                ^Arena,
	indents:              [MAX_INDENTS]Span,
	indent_depth:         int, // indents[0] is the empty top-level indentation
	delims:               [MAX_DELIMS]Open_Delim,
	delim_depth:          int, // may exceed MAX_DELIMS; extra levels are counted, not stored
	interp_stack:         [MAX_DELIMS]u32, // byte offset of each open {{
	interp_depth:         int,
	recipe_body:          bool,
	recipe_body_pending:  bool,
	last_kind:            Token_Kind,
	last_start, last_len: int,
}

lex :: proc(arena: ^Arena, src: []u8, tokens: ^List(Token), diags: ^Diag_Sink) {
	l := Lexer {
		src    = src,
		tokens = tokens,
		diags  = diags,
		arena  = arena,
	}
	l.indent_depth = 1
	l.last_kind = .Eof

	for {
		if l.tok_start == l.line_start {
			lex_line_start(&l)
		}
		if l.pos >= len(l.src) {
			break
		}
		if l.interp_depth > 0 {
			lex_interpolation(&l)
		} else if l.recipe_body {
			lex_body(&l)
		} else {
			lex_normal(&l)
		}
	}

	if l.interp_depth > 0 {
		s := int(l.interp_stack[min(l.interp_depth, MAX_DELIMS) - 1])
		diag_add(diags, s, s + 2, .Error, "unterminated interpolation")
	}
	for l.indent_depth > 1 {
		lex_dedent(&l)
	}
	emit(&l, .Eof)
}

// ---------------------------------------------------------------------------

@(private = "file")
peek :: #force_inline proc "contextless" (l: ^Lexer, off := 0) -> u8 {
	i := l.pos + off
	return l.src[i] if i < len(l.src) else 0
}

@(private = "file")
at_eof :: #force_inline proc "contextless" (l: ^Lexer) -> bool {return l.pos >= len(l.src)}

@(private = "file")
rest_starts_with :: proc "contextless" (l: ^Lexer, s: string) -> bool {
	if l.pos + len(s) > len(l.src) {
		return false
	}
	for i in 0 ..< len(s) {
		if l.src[l.pos + i] != s[i] {
			return false
		}
	}
	return true
}

@(private = "file")
at_eol :: #force_inline proc "contextless" (l: ^Lexer) -> bool {
	return peek(l) == '\n' || (peek(l) == '\r' && peek(l, 1) == '\n')
}

// Advance over one UTF-8 scalar.
@(private = "file")
advance :: proc "contextless" (l: ^Lexer) {
	if l.pos >= len(l.src) {
		return
	}
	c := l.src[l.pos]
	n := 1
	if c >= 0xF0 {
		n = 4
	} else if c >= 0xE0 {
		n = 3
	} else if c >= 0xC0 {
		n = 2
	}
	l.pos = min(l.pos + n, len(l.src))
	if c == '\n' {
		l.line += 1
		l.line_start = l.pos
	}
}

@(private = "file")
advance_n :: #force_inline proc "contextless" (l: ^Lexer, n: int) {
	for _ in 0 ..< n {
		advance(l)
	}
}

@(private = "file")
emit :: proc(l: ^Lexer, kind: Token_Kind, sub: u8 = 0, flags: Token_Flags = {}) {
	list_push(
		l.arena,
		l.tokens,
		Token {
			start = u32(l.tok_start),
			len = u32(l.pos - l.tok_start),
			kind = kind,
			sub = sub,
			flags = flags,
		},
	)
	l.last_kind = kind
	l.last_start = l.tok_start
	l.last_len = l.pos - l.tok_start
	l.tok_start = l.pos
}

@(private = "file")
err :: proc(l: ^Lexer, start, end: int, msg: string) {
	diag_add(l.diags, start, end, .Error, msg)
}

@(private = "file")
is_ident_start :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}
@(private = "file")
is_ident_continue :: #force_inline proc "contextless" (c: u8) -> bool {
	return is_ident_start(c) || (c >= '0' && c <= '9') || c == '-'
}

@(private = "file")
open_delims_or_interp :: #force_inline proc "contextless" (l: ^Lexer) -> bool {
	return l.delim_depth > 0 || l.interp_depth > 0
}

@(private = "file")
indent_str :: #force_inline proc "contextless" (l: ^Lexer, i: int) -> []u8 {
	s := l.indents[i]
	return l.src[s.start:][:s.len]
}
@(private = "file")
cur_indent :: #force_inline proc "contextless" (l: ^Lexer) -> []u8 {
	return indent_str(l, l.indent_depth - 1)
}

@(private = "file")
bytes_eq :: proc "contextless" (a, b: []u8) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}
@(private = "file")
has_prefix :: proc "contextless" (a, prefix: []u8) -> bool {
	return len(a) >= len(prefix) && bytes_eq(a[:len(prefix)], prefix)
}

// ---------------------------------------------------------------------------

@(private = "file")
lex_line_start :: proc(l: ^Lexer) {
	n := 0
	for l.pos + n < len(l.src) && (l.src[l.pos + n] == ' ' || l.src[l.pos + n] == '\t') {
		n += 1
	}
	ws := l.src[l.pos:][:n]
	rest := l.src[l.pos + n:]

	if open_delims_or_interp(l) {
		if n > 0 {advance_n(l, n); emit(l, .Whitespace)}
		return
	}

	cur := cur_indent(l)
	body_ws := ws[:min(len(cur), n)]

	spaces, tabs, body_spaces, body_tabs: bool
	for c, i in ws {
		if c == ' ' {
			spaces = true
			body_spaces ||= i < len(body_ws)
		}
		if c == '\t' {
			tabs = true
			body_tabs ||= i < len(body_ws)
		}
	}

	in_stack := false
	for i in 0 ..< l.indent_depth {
		if bytes_eq(indent_str(l, i), ws) {in_stack = true; break}
	}

	Ind :: enum {
		Blank,
		Continue,
		Decrease,
		Inconsistent,
		Increase,
		Mixed,
	}
	ind: Ind
	mixed_len := n
	blank :=
		len(rest) == 0 || rest[0] == '\n' || (rest[0] == '\r' && len(rest) > 1 && rest[1] == '\n')
	switch {
	case blank:
		ind = .Blank
	case bytes_eq(ws, cur):
		ind = .Continue
	case in_stack:
		ind = .Decrease
	case l.recipe_body && has_prefix(ws, cur):
		ind = .Continue
	case l.recipe_body && body_spaces && body_tabs:
		ind = .Mixed; mixed_len = len(body_ws)
	case !l.recipe_body && spaces && tabs:
		ind = .Mixed
	case n < len(cur):
		ind = .Inconsistent
	case l.recipe_body && len(body_ws) >= len(cur) && !has_prefix(body_ws, cur):
		ind = .Inconsistent
	case n >= len(cur) && !has_prefix(ws, cur):
		ind = .Inconsistent
	case:
		ind = .Increase
	}

	switch ind {
	case .Blank:
		if dedent_re_matches(l) {
			for l.indent_depth > 1 {
				lex_dedent(l)
			}
		}
		if n > 0 {advance_n(l, n); emit(l, .Whitespace)}
	case .Continue:
		if len(cur) > 0 {advance_n(l, len(cur)); emit(l, .Whitespace)}
	case .Decrease:
		for !bytes_eq(cur_indent(l), ws) {
			lex_dedent(l)
		}
		if n > 0 {advance_n(l, n); emit(l, .Whitespace)}
	case .Mixed:
		start := l.pos
		advance_n(l, mixed_len)
		err(
			l,
			start,
			l.pos,
			"found a mix of tabs and spaces in leading whitespace; leading whitespace may consist of tabs or spaces, but not both",
		)
		// Recover: keep the current indentation level.
		if l.pos > l.tok_start {
			emit(l, .Whitespace)
		}
	case .Inconsistent:
		start := l.pos
		advance_n(l, n)
		err(l, start, l.pos, "recipe line has inconsistent leading whitespace")
		if l.pos > l.tok_start {
			emit(l, .Whitespace)
		}
	case .Increase:
		advance_n(l, n)
		if l.indent_depth < MAX_INDENTS {
			l.indents[l.indent_depth] = Span{u32(l.tok_start), u32(n)}
			l.indent_depth += 1
		}
		emit(l, .Indent)
		if l.recipe_body_pending {
			l.recipe_body = true
		}
	}
}

// ^[ \t\r\n]*\n[^ \t\r\n]
@(private = "file")
dedent_re_matches :: proc "contextless" (l: ^Lexer) -> bool {
	i := l.pos
	for i < len(l.src) {
		c := l.src[i]
		if c != ' ' && c != '\t' && c != '\r' && c != '\n' {
			break
		}
		i += 1
	}
	return i < len(l.src) && i > l.pos && l.src[i - 1] == '\n'
}

@(private = "file")
lex_dedent :: proc(l: ^Lexer) {
	emit(l, .Dedent)
	if l.indent_depth > 1 {
		l.indent_depth -= 1
	}
	l.recipe_body_pending = false
	l.recipe_body = false
}

@(private = "file")
lex_normal :: proc(l: ^Lexer) {
	c := peek(l)
	switch c {
	case ' ', '\t':
		for peek(l) == ' ' || peek(l) == '\t' {
			advance(l)
		}
		emit(l, .Whitespace)
	case '!':
		advance(l)
		if peek(l) ==
		   '=' {advance(l); emit(l, .Bang_Equals)} else if peek(l) == '~' {advance(l); emit(l, .Bang_Tilde)} else {
			emit(l, .Bang)
		}
	case '#':
		lex_comment(l)
	case '$':
		advance(l); emit(l, .Dollar)
	case '&':
		lex_digraph(l, '&', .Ampersand_Ampersand)
	case '|':
		lex_digraph(l, '|', .Bar_Bar)
	case '(':
		open_delim(l, .Paren); advance(l); emit(l, .Paren_L)
	case '[':
		open_delim(l, .Bracket); advance(l); emit(l, .Bracket_L)
	case '{':
		open_delim(l, .Brace); advance(l); emit(l, .Brace_L)
	case ')':
		close_delim(l, .Paren); advance(l); emit(l, .Paren_R)
	case ']':
		close_delim(l, .Bracket); advance(l); emit(l, .Bracket_R)
	case '}':
		if top, ok := top_delim(l); ok && top.kind == .Format_String && rest_starts_with(l, "}}") {
			lex_string(l, true, top.sub)
		} else {
			close_delim(l, .Brace); advance(l); emit(l, .Brace_R)
		}
	case '*':
		advance(l); emit(l, .Asterisk)
	case '+':
		advance(l)
		if peek(l) == '+' {advance(l); emit(l, .Plus_Plus)} else {
			emit(l, .Plus)
		}
	case ',':
		advance(l); emit(l, .Comma)
	case '/':
		advance(l); emit(l, .Slash)
	case ':':
		advance(l)
		if peek(l) ==
		   '=' {advance(l); emit(l, .Colon_Equals)} else if peek(l) == ':' {advance(l); emit(l, .Colon_Colon)} else {emit(l, .Colon); l.recipe_body_pending = true}
	case '=':
		advance(l)
		if peek(l) ==
		   '=' {advance(l); emit(l, .Equals_Equals)} else if peek(l) == '~' {advance(l); emit(l, .Equals_Tilde)} else {
			emit(l, .Equals)
		}
	case '?':
		advance(l); emit(l, .Question_Mark)
	case '@':
		advance(l); emit(l, .At)
	case '\\':
		lex_escape(l)
	case '\n', '\r':
		lex_eol(l)
	case '`', '"', '\'':
		lex_string(l, false, .Double)
	case 0xEF:
		if peek(l, 1) == 0xBB && peek(l, 2) == 0xBF {
			advance(l); emit(l, .Byte_Order_Mark)
		} else {
			lex_unknown(l)
		}
	case:
		if is_ident_start(c) {
			advance(l)
			for is_ident_continue(peek(l)) {
				advance(l)
			}
			emit(l, .Identifier)
		} else {
			lex_unknown(l)
		}
	}
}

@(private = "file")
lex_unknown :: proc(l: ^Lexer) {
	advance(l)
	b := diag_begin(l.diags)
	sb_str(b, "unknown start of token '"); sb_bytes(b, l.src[l.tok_start:l.pos]); sb_str(b, "'")
	diag_end(l.diags, b, l.tok_start, l.pos, .Error)
	emit(l, .Unspecified)
}

@(private = "file")
lex_interpolation :: proc(l: ^Lexer) {
	if rest_starts_with(l, "}}") && l.delim_depth == 0 {
		l.interp_depth -= 1
		advance_n(l, 2)
		emit(l, .Interpolation_End)
	} else {
		lex_normal(l)
	}
}

@(private = "file")
lex_body :: proc(l: ^Lexer) {
	for {
		if rest_starts_with(l, "{{{{") {advance_n(l, 4); continue}
		if at_eof(l) || at_eol(l) || rest_starts_with(l, "{{") {
			break
		}
		advance(l)
	}
	if l.pos > l.tok_start {
		emit(l, .Text)
	}
	if at_eof(l) {
		return
	}
	if peek(l) ==
	   '\n' {advance(l); emit(l, .Eol)} else if peek(l) == '\r' {advance_n(l, 2); emit(l, .Eol)} else {
		advance_n(l, 2)
		emit(l, .Interpolation_Start)
		if l.interp_depth < MAX_DELIMS {
			l.interp_stack[l.interp_depth] = u32(l.last_start)
		}
		l.interp_depth += 1
	}
}

@(private = "file")
top_delim :: proc "contextless" (l: ^Lexer) -> (Open_Delim, bool) {
	if l.delim_depth == 0 || l.delim_depth > MAX_DELIMS {
		return {}, false
	}
	return l.delims[l.delim_depth - 1], true
}

@(private = "file")
open_delim :: proc "contextless" (l: ^Lexer, kind: Delimiter, sub: String_Kind = .Double) {
	if l.delim_depth < MAX_DELIMS {
		l.delims[l.delim_depth] = Open_Delim {
			kind = kind,
			sub  = sub,
			line = l.line,
			tok  = u32(l.tokens.count),
		}
	}
	l.delim_depth += 1
}

DELIM_OPEN := [Delimiter]string {
	.Paren         = "(",
	.Bracket       = "[",
	.Brace         = "{",
	.Format_String = "{{",
}
DELIM_CLOSE := [Delimiter]string {
	.Paren         = ")",
	.Bracket       = "]",
	.Brace         = "}",
	.Format_String = "}}",
}

@(private = "file")
close_delim :: proc(l: ^Lexer, kind: Delimiter) {
	if l.delim_depth == 0 {
		b := diag_begin(l.diags)
		sb_str(b, "unexpected closing delimiter `"); sb_str(b, DELIM_CLOSE[kind]); sb_str(b, "`")
		diag_end(l.diags, b, l.pos, l.pos + 1, .Error)
		return
	}
	top, stored := top_delim(l)
	l.delim_depth -= 1
	if stored && top.kind != kind {
		b := diag_begin(l.diags)
		sb_str(b, "mismatched closing delimiter `"); sb_str(b, DELIM_CLOSE[kind])
		sb_str(b, "`, did you mean to close the `"); sb_str(b, DELIM_OPEN[top.kind])
		sb_str(b, "` on line "); sb_uint(b, u64(top.line) + 1); sb_str(b, "?")
		diag_end(l.diags, b, l.pos, l.pos + 1, .Error)
	}
}

@(private = "file")
lex_digraph :: proc(l: ^Lexer, c: u8, kind: Token_Kind) {
	advance(l)
	if peek(l) == c {advance(l); emit(l, kind); return}
	start := l.tok_start
	emit(l, .Unspecified)
	b := diag_begin(l.diags)
	sb_str(b, "expected character `"); sb_byte(b, c); sb_str(b, "`")
	diag_end(l.diags, b, start, start + 1, .Error)
}

@(private = "file")
lex_escape :: proc(l: ^Lexer) {
	advance(l)
	if peek(l) == '\n' || (peek(l) == '\r' && peek(l, 1) == '\n') {
		advance_n(l, 2 if peek(l) == '\r' else 1)
		for peek(l) == ' ' || peek(l) == '\t' {
			advance(l)
		}
		emit(l, .Whitespace)
		return
	}
	start := l.tok_start
	if at_eof(l) {
		err(l, start, l.pos, "expected escape sequence but found end-of-file")
	} else {
		advance(l)
		err(l, start, l.pos, "invalid escape sequence")
	}
	emit(l, .Unspecified)
}

@(private = "file")
lex_eol :: proc(l: ^Lexer) {
	if peek(l) == '\r' {
		advance(l)
		if peek(l) != '\n' {
			err(l, l.tok_start, l.pos, "unpaired carriage return")
			emit(l, .Whitespace)
			return
		}
	}
	advance(l)
	emit(l, .Whitespace if open_delims_or_interp(l) else .Eol)
}

@(private = "file")
lex_comment :: proc(l: ^Lexer) {
	advance(l)
	for !at_eof(l) && !at_eol(l) {
		advance(l)
	}
	emit(l, .Dropped_Comment if open_delims_or_interp(l) else .Comment)
}

@(private = "file")
string_kind_at :: proc "contextless" (l: ^Lexer) -> (String_Kind, bool) {
	for k in String_Kind {
		if rest_starts_with(l, STRING_DELIMS[k]) {
			return k, true
		}
	}
	return .Double, false
}

// Strings, raw strings, backticks (and their indented forms) and format strings.
// 'continued' is set when lexing the '}}...' tail of a format string.
@(private = "file")
lex_string :: proc(l: ^Lexer, continued: bool, cont_kind: String_Kind) {
	kind := cont_kind
	if continued {
		advance_n(l, 2)
	} else {
		k, ok := string_kind_at(l)
		if !ok {lex_unknown(l); return} 	// unreachable: caller checked the first byte
		kind = k
		advance_n(l, len(STRING_DELIMS[kind]))
	}
	delim := STRING_DELIMS[kind]

	format := continued
	if !continued && !string_kind_is_backtick(kind) && l.last_kind == .Identifier {
		format = l.last_len == 1 && l.src[l.last_start] == 'f'
	}

	escapes := string_kind_escapes(kind)
	escape := false
	for {
		if at_eof(l) {
			b := diag_begin(l.diags)
			sb_str(
				b,
				"unterminated backtick" if string_kind_is_backtick(kind) else "unterminated string",
			)
			hl := 2 if continued else len(delim)
			diag_end(l.diags, b, l.tok_start, l.tok_start + hl, .Error)
			tk: Token_Kind = .Backtick if string_kind_is_backtick(kind) else .String
			if continued {
				tk = .Format_String_End
			} else if format {
				tk = .String
			}
			if continued {
				close_delim_silent(l)
			}
			emit(l, tk, u8(kind), {.Unterminated})
			return
		} else if !escape && escapes && peek(l) == '\\' {
			escape = true
		} else if escape && escapes && peek(l) == 'u' {
			escape = false
		} else if format && rest_starts_with(l, "{{{{") {
			escape = false
			advance_n(l, 3)
		} else if !escape &&
		   (rest_starts_with(l, delim) || (format && rest_starts_with(l, "{{"))) {
			break
		} else {
			escape = false
		}
		advance(l)
	}

	if format && rest_starts_with(l, "{{") {
		advance_n(l, 2)
		if continued {
			emit(l, .Format_String_Continue, u8(kind))
		} else {
			open_delim(l, .Format_String, kind)
			emit(l, .Format_String_Start, u8(kind))
		}
	} else {
		advance_n(l, len(delim))
		if continued {
			close_delim_silent(l)
			emit(l, .Format_String_End, u8(kind))
		} else {
			emit(l, .Backtick if string_kind_is_backtick(kind) else .String, u8(kind))
		}
	}
}

@(private = "file")
close_delim_silent :: proc "contextless" (l: ^Lexer) {
	if l.delim_depth > 0 {
		l.delim_depth -= 1
	}
}
