package tests

import jc "../core"
import "core:testing"

// ---------------------------------------------------------------------------
// Arena

@(test)
arena_push_pop_across_blocks :: proc(t: ^testing.T) {
	a := jc.arena_alloc(64 * 1024)
	defer jc.arena_release(a)

	base := jc.arena_pos(a)
	p1 := jc.arena_push(a, 100)
	testing.expect(t, p1 != nil)
	mark := jc.temp_begin(a)
	// Force several new blocks, including one larger than the block size.
	for _ in 0 ..< 10 {
		jc.arena_push(a, 40 * 1024)
	}
	big := jc.arena_push(a, 1024 * 1024)
	testing.expect(t, big != nil)
	testing.expect(t, jc.arena_pos(a) > mark.pos + 1024 * 1024)
	jc.temp_end(mark)
	testing.expect_value(t, jc.arena_pos(a), mark.pos)
	testing.expect(t, a.current == a, "popping back must return to the first block")
	jc.arena_clear(a)
	testing.expect_value(t, jc.arena_pos(a), base)
}

@(test)
arena_alignment_and_zeroing :: proc(t: ^testing.T) {
	a := jc.arena_alloc()
	defer jc.arena_release(a)
	jc.arena_push(a, 3, 1)
	p := jc.arena_push(a, 8, 16)
	testing.expect_value(t, uintptr(p) % 16, 0)
	xs := jc.push_array(a, u64, 1000)
	ok := true
	for x in xs {
		if x != 0 {
			ok = false
		}
	}
	testing.expect(t, ok, "push_array zeroes")
}

@(test)
scratch_avoids_conflicts :: proc(t: ^testing.T) {
	s1 := jc.scratch_begin()
	s2 := jc.scratch_begin(s1.arena)
	testing.expect(t, s1.arena != s2.arena)
	s3 := jc.scratch_begin(s2.arena)
	testing.expect(t, s3.arena == s1.arena)
	jc.scratch_end(s3)
	jc.scratch_end(s2)
	jc.scratch_end(s1)
}

@(test)
chunk_list_flatten :: proc(t: ^testing.T) {
	a := jc.arena_alloc()
	defer jc.arena_release(a)
	l: jc.List(int)
	for i in 0 ..< 100_000 {
		jc.list_push(a, &l, i)
	}
	s := jc.list_flatten(a, l)
	testing.expect_value(t, len(s), 100_000)
	ok := true
	for v, i in s {
		if v != i {
			ok = false
		}
	}
	testing.expect(t, ok)
	testing.expect_value(t, jc.list_at(&l, 77_777)^, 77_777)
}

// ---------------------------------------------------------------------------
// Lexer

lex_all :: proc(a: ^jc.Arena, src: string) -> ([]jc.Token, ^jc.Diag_Sink) {
	d := jc.push_struct(a, jc.Diag_Sink)
	jc.diag_sink_init(d, a)
	l: jc.List(jc.Token)
	jc.lex(a, transmute([]u8)src, &l, d)
	return jc.list_flatten(a, l), d
}

tiles :: proc(toks: []jc.Token, n: int) -> bool {
	pos: u32 = 0
	for tk in toks {
		if tk.start != pos {
			return false
		}
		pos += tk.len
	}
	return int(pos) == n && toks[len(toks) - 1].kind == .Eof
}

SAMPLES := [?]string {
	"",
	"\n",
	"set shell := ['bash', '-cu']\n\nexport FOO := 'x' + \"y\\n\"\n\n# build it\n[group('dev')]\nbuild target='debug' *args: (dep 'a') && post\n    echo {{target}} {{{{literal}}\n    @-cargo build {{ if target == 'release' { '--release' } else { '' } }}\n\ndep x:\n\techo {{x}}\npost:\n",
	"x := f'a{{ y }}b{{ z }}c'\ny := \"\"\"\n  indented\n  \"\"\"\nz := ```\n  echo hi\n  ```\n",
	"a:\n  #!/usr/bin/env python3\n  print('{{x}}')\n\n\n  more\nb: a\r\n\techo crlf\r\n",
	"x := (\n  'a' # dropped\n  + 'b'\n)\n",
	"unterminated := 'abc\nfoo:\n",
	"bad := {{ }}\né := 1\nré:\n",
	"mod? foo 'bar.just'\nimport? 'x.just'\nalias b := foo::bar\n",
	"\xef\xbb\xbfa:\n  {{ unterminated\n",
}

@(test)
tokens_tile_samples :: proc(t: ^testing.T) {
	a := jc.arena_alloc()
	defer jc.arena_release(a)
	for s in SAMPLES {
		toks, _ := lex_all(a, s)
		testing.expectf(t, tiles(toks, len(s)), "tokens must tile %q", s)
		jc.arena_clear(a)
	}
}

@(test)
tokens_tile_random :: proc(t: ^testing.T) {
	ALPHA := [?]string {
		"a",
		"x",
		"f",
		" ",
		"\t",
		"\n",
		"\r\n",
		"\r",
		":",
		":=",
		"=",
		"(",
		")",
		"[",
		"]",
		"{",
		"}",
		"{{",
		"}}",
		"{{{{",
		"\"",
		"'",
		"`",
		"\"\"\"",
		"'''",
		"\\",
		"#",
		"#!",
		"@",
		"-",
		"+",
		"*",
		"$",
		",",
		"/",
		"&",
		"|",
		"!",
		"?",
		"é",
		"😀",
		"\xff",
		"\x00",
	}
	a := jc.arena_alloc()
	defer jc.arena_release(a)
	seed: u32 = 12345
	buf: [512]u8
	for _ in 0 ..< 20_000 {
		n := 0
		seed = seed * 1664525 + 1013904223
		count := int(seed >> 24)
		for _ in 0 ..< count {
			seed = seed * 1664525 + 1013904223
			s := ALPHA[(seed >> 16) % len(ALPHA)]
			if n + len(s) > len(buf) {
				break
			}
			copy(buf[n:], s)
			n += len(s)
		}
		src := string(buf[:n])
		toks, _ := lex_all(a, src)
		if !tiles(toks, n) {
			testing.expectf(t, false, "tokens do not tile %q", src)
			return
		}
		jc.arena_clear(a)
	}
}

@(test)
lexer_recipe_body_and_interpolation :: proc(t: ^testing.T) {
	a := jc.arena_alloc()
	defer jc.arena_release(a)
	toks, d := lex_all(a, "a:\n  echo {{x}} {{{{y}}\n")
	kinds: [dynamic]jc.Token_Kind
	defer delete(kinds)
	for tk in toks {
		if tk.kind != .Whitespace {
			append(&kinds, tk.kind)
		}
	}
	want := []jc.Token_Kind {
		.Identifier,
		.Colon,
		.Eol,
		.Indent,
		.Text,
		.Interpolation_Start,
		.Identifier,
		.Interpolation_End,
		.Text,
		.Eol,
		.Dedent,
		.Eof,
	}
	testing.expect_value(t, len(kinds), len(want))
	for k, i in want {
		if i < len(kinds) {
			testing.expectf(t, kinds[i] == k, "token %d: got %v want %v", i, kinds[i], k)
		}
	}
	testing.expect_value(t, d.items.count, 0)
}

@(test)
lexer_reports_and_continues :: proc(t: ^testing.T) {
	a := jc.arena_alloc()
	defer jc.arena_release(a)
	_, d := lex_all(a, "a := ~\nb := )\nc:\n \techo\n")
	testing.expectf(t, d.items.count >= 3, "expected 3+ diagnostics, got %d", d.items.count)
}

// ---------------------------------------------------------------------------
// Whole pipeline

diag_messages :: proc(an: jc.Analysis) -> [dynamic]string {
	out: [dynamic]string
	for i := 0; i < len(an.diags); i += jc.DIAG_STRIDE {
		off, n := an.diags[i + 6], an.diags[i + 7]
		append(&out, string(an.text[off:][:n]))
	}
	return out
}

// Find the ref at (line, col) and return its target entity index (or -1).
ref_target :: proc(an: jc.Analysis, line, col: u32) -> (target: i64, found: bool) {
	for i := 0; i < len(an.refs); i += jc.REF_STRIDE {
		if an.refs[i] == line && an.refs[i + 1] <= col && col < an.refs[i + 2] {
			tg := an.refs[i + 3]
			return -1 if tg == jc.NONE else i64(tg), true
		}
	}
	return -1, false
}

ent_kind :: proc(an: jc.Analysis, e: i64) -> jc.Entity_Kind {
	if e < 0 {
		return .None
	}
	return jc.Entity_Kind(an.ents[int(e) * jc.ENT_STRIDE])
}

@(test)
valid_file_has_no_errors :: proc(t: ^testing.T) {
	a := jc.arena_alloc()
	defer jc.arena_release(a)
	src := SAMPLES[2]
	an := jc.analyze(a, transmute([]u8)src)
	msgs := diag_messages(an)
	defer delete(msgs)
	testing.expectf(t, len(msgs) == 0, "unexpected diagnostics: %v", msgs)
}

@(test)
resolution_params_shadow_variables :: proc(t: ^testing.T) {
	a := jc.arena_alloc()
	defer jc.arena_release(a)
	src := "target := 'x'\nbuild target=target:\n  echo {{target}} {{os()}} {{HEX}}\nother: build\n  echo {{target}}\n"
	an := jc.analyze(a, transmute([]u8)src)
	// default value 'target' sees no parameters yet -> the variable
	tg, ok := ref_target(an, 1, 14)
	testing.expect(t, ok)
	testing.expect_value(t, ent_kind(an, tg), jc.Entity_Kind.Variable)
	// body interpolation -> the parameter
	tg, ok = ref_target(an, 2, 10)
	testing.expect(t, ok)
	testing.expect_value(t, ent_kind(an, tg), jc.Entity_Kind.Parameter)
	// dependency -> recipe
	tg, ok = ref_target(an, 3, 8)
	testing.expect(t, ok)
	testing.expect_value(t, ent_kind(an, tg), jc.Entity_Kind.Recipe)
	// a different recipe's body -> the variable
	tg, ok = ref_target(an, 4, 10)
	testing.expect(t, ok)
	testing.expect_value(t, ent_kind(an, tg), jc.Entity_Kind.Variable)
}

@(test)
doc_comments :: proc(t: ^testing.T) {
	a := jc.arena_alloc()
	defer jc.arena_release(a)
	src := "#!/usr/bin/env just\n\n# Build the thing\n[private]\nbuild:\n\n# not a doc\n\ntest:\nx := 1 # trailing\nlint:\n"
	an := jc.analyze(a, transmute([]u8)src)
	docs := 0
	for i := 0; i < len(an.ents); i += jc.ENT_STRIDE {
		if jc.Entity_Kind(an.ents[i]) != .Recipe {
			continue
		}
		if an.ents[i + 14] != jc.NONE {
			docs += 1
			testing.expect_value(t, an.ents[i + 14], 2) // line of "# Build the thing"
		}
	}
	testing.expect_value(t, docs, 1)
}

@(test)
semantic_errors_are_local_only :: proc(t: ^testing.T) {
	a := jc.arena_alloc()
	defer jc.arena_release(a)
	// Undefined names may come from imports: never errors.
	src := "import 'other.just'\na: missing\n  echo {{ undefined }}\n"
	an := jc.analyze(a, transmute([]u8)src)
	testing.expect_value(t, len(an.diags), 0)
	testing.expect(t, .Has_Import in an.flags)
}

@(test)
checks_just_reports_at_parse_time :: proc(t: ^testing.T) {
	a := jc.arena_alloc()
	defer jc.arena_release(a)
	src := "x := \"\\q\"\na b b:\nc d='1' e:\n[private, private]\nf:\ng:\n    one\n      two\n"
	an := jc.analyze(a, transmute([]u8)src)
	msgs := diag_messages(an)
	defer delete(msgs)
	want := []string {
		"`\\q` is not a valid escape sequence",
		"recipe `a` has duplicate parameter `b`",
		"non-default parameter `e` follows default parameter",
		"attribute `private` first used on line 4 is duplicated on line 4",
		"recipe line has extra leading whitespace",
	}
	for w in want {
		found := false
		for m in msgs {
			if m == w {
				found = true
			}
		}
		testing.expectf(t, found, "missing diagnostic %q in %v", w, msgs)
	}
}

@(test)
utf16_columns :: proc(t: ^testing.T) {
	a := jc.arena_alloc()
	defer jc.arena_release(a)
	// the emoji is 4 UTF-8 bytes / 2 UTF-16 units; é is 2 bytes / 1 unit.
	src := "x := '😀é' + y\r\n"
	an := jc.analyze(a, transmute([]u8)src)
	testing.expect_value(t, len(an.semantic), 10)
	testing.expect_value(t, an.semantic[5], 0)
	testing.expect_value(t, an.semantic[6], 13)
	testing.expect_value(t, an.semantic[7], 1)
}
