module graphify

import os
import x.json2
import strings
import time

// save_graph writes the graph to `path` as JSON using a manual builder —
// json2.encode's reflection is far too slow at graph scale (616s for vlang's
// full 100k-symbol graph).
//
// The CLI used to need `-gc none` because Boehm GC made this encoder take
// minutes on V 0.5.2. Built by V3 with the GC, the vlang graph (98 MB) writes
// as fast as without it on macOS and Windows, at a third of the peak memory
// (1.3 GB vs 3.8 GB), so every binary now builds with the GC.
//
// The write itself is staged through a temp file and published with
// atomic_replace, so a reader of `path` (a long-lived graphify-mcp.exe, or a
// concurrent `graphify query`) never observes a partially-written file —
// only the complete previous content or the complete new content. The temp
// file's name includes this process's pid so two extracts racing on the same
// `path` never collide on the temp file itself (only one of them wins the
// final publish; the loser's own write is otherwise undisturbed).
//
// The JSON goes to the temp file graph_json_chunk bytes at a time: built whole,
// the vlang graph took a 264 MiB block and a 147 MiB copy of it, the kind of
// block Boehm can refuse (see write_graph_json_to). publish writes and places it.
pub fn save_graph(g Graph, path string) ! {
	publish(path, GraphBody{ g: g, chunk: graph_json_chunk })!
}

// FileBody is what publish writes: write_to writes it to `f` and returns how many
// bytes it wrote. An interface, not a closure: save_cache runs in a -prealloc scope,
// and the first closure of a run sets up V's closure table where it is made, which
// inside such a scope is memory the scope frees (graphify#157).
interface FileBody {
	write_to(mut f os.File) !u64
}

// GraphBody is graph.json, written `chunk` bytes at a time.
struct GraphBody {
	g     Graph
	chunk int
}

fn (b GraphBody) write_to(mut f os.File) !u64 {
	return write_graph_json_to(b.g, mut f, b.chunk)
}

// a temp file publish left is removed by a later publish once it is this old: a
// writer that is still running keeps its file newer than that
const stale_temp_age = 3600

// publish writes `body` to the file at `path` and puts it in place whole, so that
// `path` holds either what it held before or all of `body`, also when the process
// stops while it writes. It writes `<path>.tmp.<pid>`, checks that the file holds
// the bytes written (File.close drops fclose's result: vlib/os/os_nix.c.v:627,
// os_windows.c.v:1045), and moves it onto `path` with atomic_replace. When
// any step fails it removes the temp file and returns the error; `path` is left as
// it was. First it removes the temp files earlier runs of this account left
// (remove_stale_temps).
fn publish(path string, body FileBody) ! {
	remove_stale_temps(path, u32(os.getuid()))
	tmp := '${path}.tmp.${os.getpid()}'
	mut f := os.create(tmp)!
	wrote := body.write_to(mut f) or {
		close_and_remove(mut f, tmp)
		return err
	}
	f.close()
	got := os.file_size(tmp)
	if got != wrote {
		os.rm(tmp) or {}
		return error('${wrote} bytes were written to ${tmp} and ${got} reached it')
	}
	atomic_replace(tmp, path) or {
		os.rm(tmp) or {}
		return err
	}
}

// remove_stale_temps removes the temp files publish left beside `path` in runs that
// stopped while they wrote: regular files named `<file name>.tmp.<digits>`, last
// changed over stale_temp_age ago, not this process's, and on Linux and macOS owned by
// `owner`: a run as root leaves the temps of other accounts. On Windows the owner is
// not checked: os.getuid is 0 there (vlib/os/os_windows.c.v:1163), and stat's uid is
// the C runtime's st_uid (os_stat_windows.c.v:61). A link, a folder or any other
// name is left alone, and a removal that fails is not reported.
fn remove_stale_temps(path string, owner u32) {
	dir := os.dir(path)
	prefix := os.file_name(path) + '.tmp.'
	own := prefix + os.getpid().str()
	names := os.ls(dir) or { return }
	cutoff := time.now().unix() - stale_temp_age
	for name in names {
		if !name.starts_with(prefix) || name == own {
			continue
		}
		pid := name[prefix.len..]
		if pid == '' || !pid.bytes().all(it.is_digit()) {
			continue
		}
		p := os.join_path(dir, name)
		if os.is_link(p) || !os.is_file(p) || os.file_last_mod_unix(p) >= cutoff {
			continue
		}
		$if !windows {
			st := os.lstat(p) or { continue }
			if st.uid != owner {
				continue
			}
		}
		os.rm(p) or {}
	}
}

$if windows {
	#include <windows.h>
}

fn C.MoveFileExW(lp_existing_file_name &u16, lp_new_file_name &u16, dw_flags u32) int

const move_file_replace_existing = 0x1

// what MoveFileEx fails with while a program has the destination open, and while
// one has the source open
const error_access_denied = 5
const error_sharing_violation = 32

// how long atomic_replace waits for a reader to close either file
const replace_wait = 2 * time.second

// atomic_replace moves `src` onto `dst`, replacing any existing `dst`, as a
// single filesystem operation — the whole point being that no reader of
// `dst` can ever observe a state that is neither the old content nor the new
// content.
//
// POSIX `rename()` already does this, and refuses a `dst` that is a folder; it is
// called directly, since os.rename moves `src` into such a folder instead.
// Windows' C runtime `rename()` instead FAILS outright when `dst` already
// exists — confirmed empirically here, not assumed from documentation — so
// plain os.rename would error on every publish after the first one, when
// graph.json already exists. os.mv's cross-platform fallback for a failed
// rename is copy-then-delete-source, which reintroduces the exact torn-read
// window this function exists to avoid (a reader could see `dst` mid-copy),
// so it is deliberately not used here. Windows instead goes through
// MoveFileEx with MOVEFILE_REPLACE_EXISTING, which — like POSIX rename — is
// a single atomic filesystem operation when `src` and `dst` are on the same
// volume, which they always are here (same output directory).
//
// MoveFileEx fails while any program has `dst` or `src` open as V opens a file to
// read it, which POSIX rename() does not. A reader has it open for a moment, so
// the move is tried again for replace_wait, for the codes an open file gives;
// something else that gives one of them (a read-only `dst`) fails that much
// later. A program that inherits the open file from a reader has it open for as
// long as it runs, which no wait is long enough for: see read_graph_file.
pub fn atomic_replace(src string, dst string) ! {
	$if windows {
		wide_src := src.to_wide()
		wide_dst := dst.to_wide()
		waited := time.new_stopwatch()
		for C.MoveFileExW(wide_src, wide_dst, u32(move_file_replace_existing)) == 0 {
			code := int(C.GetLastError())
			if code !in [error_access_denied, error_sharing_violation]
				|| waited.elapsed() >= replace_wait {
				return error('failed to publish ${dst} (MoveFileEx, error ${code})')
			}
			time.sleep(20 * time.millisecond)
		}
	} $else {
		// rename() itself, not os.rename: os.rename moves `src` into `dst` when `dst` is
		// a folder (vlib/os/os.c.v:322), which would report a publish that did not happen
		if C.rename(&char(src.str), &char(dst.str)) != 0 {
			return error('failed to publish ${dst} (rename: ${os.posix_get_error_msg(C.errno)})')
		}
	}
}

// load_graph reads a graph previously written by save_graph.
pub fn load_graph(path string) !Graph {
	content := read_graph_file(path)!
	mut g := json2.decode[Graph](content)!
	// the source hashes the extract wrote beside it; a merged graph has none
	// that match its files, so it has no check
	if g.roots.len == 0 {
		if m := load_manifest(os.join_path(os.dir(path), 'manifest.json')) {
			g.file_hashes = map[string]string{}
			for f in m.source_files {
				g.file_hashes[f.path] = f.hash
			}
		}
	}
	return g
}

// read_graph_file reads the file at `path`, as os.read_file does. On Windows a
// program started while a file is open inherits it, unless its mode has 'N', and
// has it open for as long as it runs: the extract the MCP server starts while it
// reads a graph could not replace that graph (atomic_replace). Elsewhere V opens a
// file so that no program inherits it.
fn read_graph_file(path string) !string {
	$if windows {
		fp := os.vfopen(path, 'rbN')!
		defer {
			C.fclose(fp)
		}
		// the size is only how much room to make: V has none for a link. The text stays
		// where it is read to: a graph is too large to copy
		mut text := []u8{cap: int(os.file_size(path)) + 1}
		chunk := []u8{len: 64 * 1024}
		for {
			got := int(C.fread(chunk.data, 1, chunk.len, fp))
			if got == 0 {
				break
			}
			unsafe { text.push_many(chunk.data, got) }
		}
		if C.ferror(fp) != 0 {
			return error('cannot read ${path} to its end')
		}
		text << 0
		return unsafe { tos(text.data, text.len - 1) }
	}
	return os.read_file(path)!
}

// graph_json_chunk is how many bytes of graph.json save_graph holds before it
// writes them out.
const graph_json_chunk = 4 * 1024 * 1024

// JsonOut is where write_graph_json puts the JSON: `sb`, which spill empties into
// `file` once it holds `chunk` bytes. Without a file it keeps everything.
struct JsonOut {
	chunk int
mut:
	sb   strings.Builder
	file &os.File = unsafe { nil }
	// peak is the most `sb` held at a spill, so a test can see the bound hold
	peak int
	// written is how many bytes spill wrote to the file
	written u64
}

// spill writes what `sb` holds to the file and empties it, once it holds `chunk`
// bytes, or at all with `all`. Without a file it does nothing.
fn (mut o JsonOut) spill(all bool) ! {
	if o.sb.len > o.peak {
		o.peak = o.sb.len
	}
	if isnil(o.file) || (!all && o.sb.len < o.chunk) {
		return
	}
	unsafe { o.file.write_full_buffer(o.sb.data, uint(o.sb.len))! }
	o.written += u64(o.sb.len)
	o.sb.go_back_to(0)
}

// close_and_remove closes `f`, the file at `path` a write failed on, then removes it.
// Closed first: Windows can't remove a file that is open. A removal that fails is not
// reported, and leaves the cut file.
fn close_and_remove(mut f os.File, path string) {
	f.close()
	os.rm(path) or {}
}

// write_graph_json_to writes graph.json to `f`, holding at most about `chunk`
// bytes (more only while one symbol or edge is longer), and returns how many bytes
// it wrote. A failed write stops it and is returned.
fn write_graph_json_to(g Graph, mut f os.File, chunk int) !u64 {
	mut o := JsonOut{
		chunk: chunk
		sb:    strings.new_builder(chunk + 4096)
		file:  unsafe { &f }
	}
	write_graph_json(g, mut o)!
	o.spill(true)!
	return o.written
}

// write_graph_json writes compact JSON for the graph into `o`, which it spills
// after each symbol and edge. Every field write goes through
// write_string/write_u8/write_decimal (all allocation-free) to avoid string
// interpolation, which allocates a fresh string per call.
fn write_graph_json(g Graph, mut o JsonOut) ! {
	o.sb.write_string('{"root":')
	write_json_str(mut o.sb, g.root)
	o.sb.write_string(',"roots":{')
	mut ri := 0
	for label, root in g.roots {
		if ri > 0 {
			o.sb.write_u8(`,`)
		}
		write_json_str(mut o.sb, label)
		o.sb.write_u8(`:`)
		write_json_str(mut o.sb, root)
		ri++
	}
	o.sb.write_string('},"symbols":[')
	for i, s in g.symbols {
		if i > 0 {
			o.sb.write_u8(`,`)
		}
		write_symbol_json(mut o.sb, s)
		o.spill(false)!
	}
	o.sb.write_string('],"edges":[')
	for i, e in g.edges {
		if i > 0 {
			o.sb.write_u8(`,`)
		}
		o.sb.write_string('{"from":')
		write_json_str(mut o.sb, e.from)
		o.sb.write_string(',"to":')
		write_json_str(mut o.sb, e.to)
		o.sb.write_string(',"kind":')
		o.sb.write_decimal(i64(e.kind))
		o.sb.write_string(',"provenance":')
		o.sb.write_decimal(i64(e.provenance))
		if e.lines.len > 0 {
			o.sb.write_string(',"lines":[')
			for j, l in e.lines {
				if j > 0 {
					o.sb.write_u8(`,`)
				}
				o.sb.write_decimal(l)
			}
			o.sb.write_u8(`]`)
		}
		if e.build != '' {
			o.sb.write_string(',"build":')
			write_json_str(mut o.sb, e.build)
		}
		o.sb.write_u8(`}`)
		o.spill(false)!
	}
	o.sb.write_u8(`]`)
	// only a graph that reads a library has the section, so one without stays
	// byte for byte as before
	if g.library.symbols.len > 0 || g.library.roots.len > 0 {
		o.sb.write_string(',"library":{"roots":{')
		mut li := 0
		for label, root in g.library.roots {
			if li > 0 {
				o.sb.write_u8(`,`)
			}
			write_json_str(mut o.sb, label)
			o.sb.write_u8(`:`)
			write_json_str(mut o.sb, root)
			li++
		}
		o.sb.write_string('},"symbols":[')
		for i, s in g.library.symbols {
			if i > 0 {
				o.sb.write_u8(`,`)
			}
			write_symbol_json(mut o.sb, s)
			o.spill(false)!
		}
		o.sb.write_string(']}')
	}
	o.sb.write_u8(`}`)
}

// write_symbol_json writes one symbol of graph.json's `symbols` or `library`.
fn write_symbol_json(mut sb strings.Builder, s Symbol) {
	sb.write_string('{"id":')
	write_json_str(mut sb, s.id)
	sb.write_string(',"name":')
	write_json_str(mut sb, s.name)
	sb.write_string(',"kind":')
	sb.write_decimal(i64(s.kind))
	sb.write_string(',"signature":')
	write_json_str(mut sb, s.signature)
	sb.write_string(',"file":')
	write_json_str(mut sb, s.file)
	sb.write_string(',"line":')
	sb.write_decimal(i64(s.line))
	sb.write_string(',"end_line":')
	sb.write_decimal(i64(s.end_line))
	sb.write_string(',"is_pub":')
	sb.write_string(if s.is_pub { 'true' } else { 'false' })
	sb.write_string(',"parent":')
	write_json_str(mut sb, s.parent)
	sb.write_string(',"doc":')
	write_json_str(mut sb, s.doc)
	if s.build != '' {
		sb.write_string(',"build":')
		write_json_str(mut sb, s.build)
	}
	sb.write_u8(`}`)
}

// write_json_str writes a JSON-escaped string (with surrounding quotes) to sb.
fn write_json_str(mut sb strings.Builder, s string) {
	sb.write_u8(`"`)
	// fast path: no escaping needed (covers almost all ids, names, file paths)
	if !s.contains_any('"\\\n\r\t') {
		sb.write_string(s)
	} else {
		for b in s {
			match b {
				`"` { sb.write_string('\\"') }
				`\\` { sb.write_string('\\\\') }
				`\n` { sb.write_string('\\n') }
				`\r` { sb.write_string('\\r') }
				`\t` { sb.write_string('\\t') }
				else { sb.write_u8(b) }
			}
		}
	}
	sb.write_u8(`"`)
}
