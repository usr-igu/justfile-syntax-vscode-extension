package jcore

// Diagnostics and a tiny byte builder. Messages are formatted straight into an
// arena-backed byte list; no fmt, no heap.

Severity :: enum u8 {
	Error   = 1, // same numbering as LSP DiagnosticSeverity
	Warning = 2,
	Info    = 3,
	Hint    = 4,
}

Diag :: struct {
	start, end:       u32, // byte range
	msg_off, msg_len: u32, // into the sink's text
	severity:         Severity,
	code:             u8,
}

Str_Buf :: struct {
	arena: ^Arena,
	bytes: List(u8),
	muted: bool, // set while a diagnostic past DIAG_LIMIT is being formatted
}

Diag_Sink :: struct {
	items:   List(Diag),
	text:    Str_Buf,
	pending: u32,
}

DIAG_LIMIT :: 500

diag_sink_init :: proc "contextless" (d: ^Diag_Sink, arena: ^Arena) {
	d^ = {}
	d.text.arena = arena
}

// Starts formatting a message into the sink; past DIAG_LIMIT the text is discarded.
diag_begin :: proc "contextless" (d: ^Diag_Sink) -> ^Str_Buf {
	d.pending = u32(d.text.bytes.count)
	d.text.muted = d.items.count >= DIAG_LIMIT
	return &d.text
}

diag_end :: proc "contextless" (d: ^Diag_Sink, start, end: int, sev: Severity, code: u8 = 0) {
	if d.text.muted {
		d.text.muted = false
		return
	}
	off := d.pending
	list_push(
		d.text.arena,
		&d.items,
		Diag {
			start = u32(start),
			end = u32(max(end, start)),
			msg_off = off,
			msg_len = u32(d.text.bytes.count) - off,
			severity = sev,
			code = code,
		},
	)
}

diag_add :: proc "contextless" (
	d: ^Diag_Sink,
	start, end: int,
	sev: Severity,
	msg: string,
	code: u8 = 0,
) {
	b := diag_begin(d)
	sb_str(b, msg)
	diag_end(d, start, end, sev, code)
}

// Diagnostic over the source range of a token.
diag_end_tok :: proc "contextless" (d: ^Diag_Sink, t: Token, sev: Severity) {
	diag_end(d, int(t.start), int(t.start + t.len), sev)
}

sb_byte :: #force_inline proc "contextless" (b: ^Str_Buf, c: u8) {
	if !b.muted {
		list_push(b.arena, &b.bytes, c)
	}
}

sb_bytes :: proc "contextless" (b: ^Str_Buf, s: []u8) {
	for c in s {
		sb_byte(b, c)
	}
}

sb_str :: proc "contextless" (b: ^Str_Buf, s: string) {
	sb_bytes(b, transmute([]u8)s)
}

sb_uint :: proc "contextless" (b: ^Str_Buf, v: u64) {
	buf: [20]u8
	i := len(buf)
	v := v
	for {
		i -= 1
		buf[i] = u8('0' + v % 10)
		v /= 10
		if v == 0 {
			break
		}
	}
	sb_bytes(b, buf[i:])
}
