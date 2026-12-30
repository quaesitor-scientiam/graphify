module graphify

import os
import time
import v.flat
import v.parser
import v.pref

// The extractor. It reads V3's flat AST (v.flat, from v.parser): one node per
// syntax element with a kind, a value, a type written as source text, byte
// offsets and children. Its ids, signatures and lines follow the conventions
// of the V 0.5.2-based extractor it replaced in October 2026; FUTURE_WORK.md
// §6 records the mapping and where it deliberately differs.

pub fn extract_v_file(path string, rel string) ([]Symbol, []Edge) {
	fr := extract_v_file_result(path, rel)
	return fr.symbols, fr.edges
}

pub fn extract_v_file_result(path string, rel string) FileResult {
	src := os.read_file(path) or {
		return FileResult{
			parse_error: 'cannot read the file: ${err}'
		}
	}
	if src.contains('[if ') || src.contains(r'$match @') {
		// see without_if_attrs and with_every_match_branch: parse a rewritten copy
		return extract_v3_rewritten(src, rel, path)
	}
	return extract_v3(path, src, rel, path)
}

pub fn extract_v_text(source string, rel string) ([]Symbol, []Edge) {
	fr := extract_v_text_result(source, rel)
	return fr.symbols, fr.edges
}

// extract_v_text_result parses `source` through a temporary file: V3's parser
// reads only files. The file keeps `rel`'s name, which decides `_test.v`
// handling and platform suffixes.
pub fn extract_v_text_result(source string, rel string) FileResult {
	return extract_v3_rewritten(source, rel, '')
}

// extract_v3_rewritten parses the rewritten copy; `real_path` is the file it
// came from, if any, for resolving its imports.
fn extract_v3_rewritten(source string, rel string, real_path string) FileResult {
	dir := new_text_dir() or {
		return FileResult{
			parse_error: 'cannot make a temporary folder: ${err}'
		}
	}
	path := os.join_path(dir, os.file_name(rel))
	// The folder is new and this function's alone. If a removal fails (another
	// program has the file open), the file or folder stays in the temp folder.
	defer {
		os.rm(path) or {}
		os.rmdir(dir) or {}
	}
	// the extractor reads lines and slices from the `$match` rewrite, which
	// adds text; blanking the `@[if]` guards adds none, and the original
	// attribute lines stay visible to it
	text := with_every_match_branch(source)
	os.write_file(path, without_if_attrs(text)) or {
		return FileResult{
			parse_error: 'cannot write a temporary file: ${err}'
		}
	}
	return extract_v3(path, text, rel, real_path)
}

// text_dir_tries is how many names new_text_dir tries.
const text_dir_tries = 8

// new_text_dir makes a new, empty folder `graphify_text_<pid>_<clock>_<n>` in
// the temp folder and returns its path. The monotonic clock is read once per
// call, so a folder an earlier call could not remove blocks a later call only
// if both read the same value.
fn new_text_dir() !string {
	return make_new_dir(text_dir_names(os.join_path(os.temp_dir(), 'graphify_text_${os.getpid()}_${time.sys_mono_now()}')))
}

// text_dir_names is the text_dir_tries names new_text_dir tries: `<stem>_<n>`.
fn text_dir_names(stem string) []string {
	return []string{len: text_dir_tries, init: '${stem}_${index}'}
}

// make_new_dir makes the first of `names` that is free, and returns it. A name
// that is taken, by a folder, a file or a link (another process's, or a
// left-over), is skipped and never written into or removed. Any other failure
// to make a folder (no temp folder, no right to write in it) is tried the same
// way. When no name is left it fails with the last name's error.
fn make_new_dir(names []string) !string {
	mut last := ''
	for dir in names {
		// os.mkdir fails when the name is taken: by a folder, a file, a link to a
		// folder or a link to nothing (tested on Windows and Linux)
		os.mkdir(dir) or {
			last = err.msg()
			continue
		}
		return dir
	}
	return error('${names.len} names tried; the last: ${last}')
}

// V3File is one parsed file and what the walk needs to read it.
struct V3File {
mut:
	a           &flat.FlatAst
	src         string
	lines       []string
	line_starts []int
	rel         string
	// real_path is the file on disk, for resolve_import; '' for text
	real_path string
	mod_id    string
	// declared is the module name the file states, `main` when it states none
	declared string
	// imports maps each name an import is used by in code (its alias, or the
	// last segment of its path) to the module's resolved path (resolve_import),
	// `geometry` -> `v.tests.geometry`
	imports map[string]string
	// selected maps each name brought in by a selective import, `import util
	// { shared }`, to its module's path
	selected map[string]string
	// anon maps each anonymous struct or union the parser made up for this
	// file, by the name anon_type gives it (`_VAnonStruct1`), to its
	// declaration (see add_type_ref)
	anon map[string]flat.NodeId
	// body_line is the line of the last node the body walk met that has a place (see
	// body_type_refs)
	body_line int
	// field_roles and field_methods are what the walk noted about a selector, by its node,
	// before reaching it: how it is used, and the method called on it (field_uses.v)
	field_roles   map[int]FieldRole
	field_methods map[int]string
	// not_uses holds the nodes that are no use of a constant (record_const_use)
	not_uses map[int]bool
}

fn extract_v3(path string, src string, rel string, real_path string) FileResult {
	mut prefs := pref.new_preferences()
	// Keep every branch of a `$if`, at file scope and in bodies, instead of the
	// one this machine would compile: the graph then no longer depends on the
	// host's OS and architecture (FUTURE_WORK.md §8), and a call inside a
	// `$if debug {}` is still a call.
	prefs.preserve_comptime_conditionals = true
	// Inline assembly for another architecture parses fine; without this the
	// parser still reports it as unsupported by the backend, so which files are
	// flagged would depend on the host's architecture.
	prefs.supports_inline_asm = true
	// Explicit lifetimes, `&'a T`, are an error to the scanner without this define.
	prefs.user_defines << 'ownership'
	mut p := parser.Parser.new(prefs)
	a := p.parse_file(path)
	// errors carry no severity text; warnings and notices say so
	errors := p.diagnostics.filter(it.severity == '' || it.severity.starts_with('error'))
	// the parser emits an empty `file` node first; the real one has children
	mut root := -1
	for i, n in a.nodes {
		if n.kind == .file && n.children_count > 0 {
			root = i
		}
	}
	if root < 0 {
		if errors.len == 0 && only_comments(src) {
			// an empty file, or one all comments (vlib/v/slow_tests/acommentedmodule),
			// declares nothing, and V builds it
			return FileResult{}
		}
		return FileResult{
			parse_error: if errors.len > 0 {
				'${errors[0].line}:${errors[0].column}: ${errors[0].message}'
			} else {
				'no file node'
			}
		}
	}
	mut starts := [0]
	for i, c in src {
		if c == `\n` {
			starts << i + 1
		}
	}
	// V3 declares an anonymous `struct { ... }` or `union { ... }` as a
	// struct_decl outside the file's statements, and lists the names it made up
	mut anon := map[string]flat.NodeId{}
	if a.synthesized_anon_struct_types.len > 0 {
		for i, n in a.nodes {
			if n.kind == .struct_decl && flat.source_type_id(n.value_text()) in a.synthesized_anon_struct_types {
				anon[anon_type(n.value_text())] = flat.NodeId(i)
			}
		}
	}
	mut f := V3File{
		a:           a
		src:         src
		lines:       src.split('\n')
		line_starts: starts
		rel:         rel
		real_path:   real_path
		anon:        anon
	}
	syms, edges := f.extract(flat.NodeId(root))
	mut parse_error := ''
	mut branches := map[string][]DeclBranch{}
	for d in errors {
		if d.message.starts_with('duplicate method `') {
			if branches.len == 0 {
				f.method_branches(f.kids(flat.NodeId(root)), '', mut branches)
			}
			if in_other_branches(branches, d.line) {
				continue
			}
		}
		parse_error = '${d.line}:${d.column}: ${d.message}'
		break
	}
	return FileResult{
		symbols:     syms
		edges:       edges
		parse_error: parse_error
	}
}

// only_comments reports whether `src` holds nothing but whitespace and comments,
// `// ...` and `/* ... */`, which V lets nest.
fn only_comments(src string) bool {
	mut i := 0
	for i < src.len {
		c := src[i]
		if c.is_space() {
			i++
		} else if c == `/` && i + 1 < src.len && src[i + 1] == `/` {
			for i < src.len && src[i] != `\n` {
				i++
			}
		} else if c == `/` && i + 1 < src.len && src[i + 1] == `*` {
			mut depth := 0
			for i < src.len {
				if src[i] == `/` && i + 1 < src.len && src[i + 1] == `*` {
					depth++
					i += 2
				} else if src[i] == `*` && i + 1 < src.len && src[i + 1] == `/` {
					depth--
					i += 2
					if depth == 0 {
						break
					}
				} else {
					i++
				}
			}
			if depth != 0 {
				return false
			}
		} else {
			return false
		}
	}
	return true
}

// DeclBranch is a method declared at file scope, with the branches of the
// file-scope `$if`s it is in, outermost first (see comptime_branch).
struct DeclBranch {
	line   int
	branch string
}

// method_branches finds the file's methods by their parser name (`Type.name`).
// With every branch of a `$if` kept (extract_v3), V3 reports a method declared
// in both branches, `$if darwin { fn (b B) f() } $else { fn (b B) f() }`, or
// under `$if x ?` and `$if !x ?`, as a duplicate method, though only one of them
// is ever compiled and both are read.
fn (f &V3File) method_branches(ids []flat.NodeId, branch string, mut out map[string][]DeclBranch) {
	for id in ids {
		n := f.node(id)
		match n.kind {
			.comptime_if {
				for i, k in f.kids(id) {
					f.method_branches([k], branch + comptime_branch(n.value_text(), i == 0), mut out)
				}
			}
			.block {
				f.method_branches(f.kids(id), branch, mut out)
			}
			.fn_decl {
				if n.value_text().contains('.') {
					out[n.value_text()] << DeclBranch{
						line:   f.line_of(n.pos.offset)
						branch: branch
					}
				}
			}
			else {}
		}
	}
}

// in_other_branches reports whether the method declared on `line` is in a
// different branch of a `$if` from each other declaration of its name, so that
// V3's duplicate method on it is not one V would report.
fn in_other_branches(branches map[string][]DeclBranch, line int) bool {
	for _, decls in branches {
		for d in decls {
			if d.line != line {
				continue
			}
			for o in decls {
				if o.line != line && !exclusive_branches(d.branch, o.branch) {
					return false
				}
			}
			return decls.len > 1
		}
	}
	return false
}

// comptime_branch is one step of a branch path: the condition of a `$if` and
// whether its block (`holds`) or its `$else` is taken, with a leading `!` read as
// the `$else` of the condition it negates, so `$if !x ? {}` is `$if x ? {} $else {}`'s
// `$else`. A step ends in \x1f.
fn comptime_branch(cond string, holds bool) string {
	c := cond.replace(' ', '')
	if c.starts_with('!') && !c.contains('&&') && !c.contains('||') {
		return '${c[1..]}=${!holds}\x1f'
	}
	return '${c}=${holds}\x1f'
}

// exclusive_branches reports whether two branch paths part at a condition, one
// taking its block and the other its `$else`.
fn exclusive_branches(a string, b string) bool {
	sa := a.split('\x1f')
	sb := b.split('\x1f')
	for i in 0 .. sa.len {
		if i >= sb.len || sa[i] == '' || sb[i] == '' {
			return false
		}
		if sa[i] != sb[i] {
			return sa[i].all_before_last('=') == sb[i].all_before_last('=')
		}
	}
	return false
}

// method_tparams reads the type parameters of the method `name` declared on
// `line`, `fn (d Doc) reflect[T]() T` -> [T]; V3's parser doesn't keep them.
fn (f &V3File) method_tparams(line int, name string) []string {
	if line < 1 || line > f.lines.len {
		return []string{}
	}
	text := f.lines[line - 1]
	at := text.index(' ${name}[') or { return []string{} }
	rest := text[at + name.len + 2..]
	end := rest.index(']') or { return []string{} }
	mut out := []string{}
	for p in rest[..end].split(',') {
		word := p.trim_space().all_before(' ')
		if word != '' {
			out << word
		}
	}
	return out
}

// generic_params reads the type parameters of the free function `name`
// declared on `line`, `fn fold[T, R](...)` -> [T, R]. V3's parser doesn't keep
// them, but the header line does; a constraint (`T Number`) is dropped.
fn (f &V3File) generic_params(line int, head string) []string {
	if line < 1 || line > f.lines.len {
		return []string{}
	}
	text := f.lines[line - 1]
	at := text.index('${head}[') or { return []string{} }
	rest := text[at + head.len + 1..]
	end := rest.index(']') or { return []string{} }
	mut out := []string{}
	for p in rest[..end].split(',') {
		word := p.trim_space().all_before(' ')
		if word != '' {
			out << word
		}
	}
	return out
}

// header_end_line is the line of the `{` that opens the body of the function
// declared at `offset`, as V 0.5.2 recorded a function's end_line: the last
// line of its header. It skips brackets and anonymous struct types, so a `{`
// in a parameter's or the return type doesn't count, and a declaration
// without a body ends on its own line.
fn (f &V3File) header_end_line(offset i32) int {
	mut depth := 0
	for i := int(offset); i < f.src.len; i++ {
		match f.src[i] {
			`(`, `[` {
				depth++
			}
			`)`, `]`, `}` {
				depth--
			}
			`{` {
				// an anonymous `struct {` in a parameter or return type
				// opens a type, not the body
				before := f.src[int(offset)..i].trim_right(' \t')
				if depth <= 0 && !before.ends_with('struct') && !before.ends_with('union') {
					return f.line_of(i32(i))
				}
				depth++
			}
			`\n` {
				// a header continues past a line break inside brackets, or
				// when the body's `{` starts the next line
				if depth <= 0 && !f.src[i + 1..].trim_left(' \t\r\n').starts_with('{') {
					// no body: the header ends on the line this newline ends
					return f.line_of(i32(i))
				}
			}
			else {}
		}
	}
	// the file ended inside the header, with no newline after it
	return f.line_of(i32(f.src.len - 1))
}

// subtree_span is the first byte a node and its descendants cover, and the
// byte after their last.
// A statement's own position can't be trusted for this: V3 places an
// expression statement after its expression.
fn (f &V3File) subtree_span(id flat.NodeId) (i32, i32) {
	n := f.node(id)
	mut lo := n.pos.offset
	mut hi := n.pos.end
	for k in f.kids(id) {
		klo, khi := f.subtree_span(k)
		if klo < lo {
			lo = klo
		}
		if khi > hi {
			hi = khi
		}
	}
	return lo, hi
}

// line_of returns the 1-based line of a byte offset.
fn (f &V3File) line_of(offset i32) int {
	mut lo := 0
	mut hi := f.line_starts.len - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if f.line_starts[mid] <= offset {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return lo + 1
}

fn (f &V3File) node(id flat.NodeId) &flat.Node {
	return f.a.node(id)
}

fn (f &V3File) kids(id flat.NodeId) []flat.NodeId {
	return f.a.children_of(f.a.node(id))
}

// line_is_pub reports whether the declaration on `line` is `pub`: V3's AST
// does not record visibility, the source line does.
fn (f &V3File) line_is_pub(line int) bool {
	return line >= 1 && line <= f.lines.len && f.lines[line - 1].trim_space().starts_with('pub ')
}

// is_flag_enum reports whether the declaration at `line` carries @[flag]. Its
// attribute lines sit above it, and the walk up passes over attributes and doc
// comments the way doc_from does.
fn (f &V3File) is_flag_enum(line int) bool {
	mut i := line - 2 // 0-based index of the line above the declaration
	for i >= 0 && i < f.lines.len {
		t := f.lines[i].trim_space()
		if t.starts_with('@[') {
			for attr in t.trim_string_left('@[').trim_string_right(']').split(';') {
				if attr.trim_space() == 'flag' {
					return true
				}
			}
		} else if !t.starts_with('//') {
			break
		}
		i--
	}
	return false
}

// declares_extern reports whether `line` declares a `fn C.` or `fn JS.`
// binding.
fn (f &V3File) declares_extern(line int) bool {
	if line < 1 || line > f.lines.len {
		return false
	}
	t := f.lines[line - 1]
	return t.contains('fn C.') || t.contains('fn JS.')
}

// declares_c_type reports whether `line` declares a C type, `type C.name = ...`.
fn (f &V3File) declares_c_type(line int) bool {
	if line < 1 || line > f.lines.len {
		return false
	}
	return f.lines[line - 1].contains('type C.')
}

// declares_c_extern reports whether `line` declares a C binding, `fn C.name(...)`.
fn (f &V3File) declares_c_extern(line int) bool {
	if line < 1 || line > f.lines.len {
		return false
	}
	return f.lines[line - 1].contains('fn C.')
}

// field_is_pub reports whether a struct field on `field_line` is public: under
// a `pub:` or `pub mut:` label, or, in a C struct, under no label at all, as V
// treats those.
fn (f &V3File) field_is_pub(struct_line int, field_line int, is_c bool) bool {
	for l := field_line - 1; l > struct_line && l >= 1; l-- {
		t := f.lines[l - 1].trim_space()
		if (t.ends_with(':') && !t.contains(' ')) || t == 'pub mut:' {
			return t.starts_with('pub')
		}
	}
	return is_c
}

// anon_type renames V3's anonymous struct and union types, which embed the
// file's absolute path (`AnonStruct__x2f_Users_..._vcs_x2e_v_1`, and
// `AnonStruct_S_x3a__x5c_...` on Windows), to V 0.5.2's host-independent
// `_VAnonStruct1`, keeping V3's per-file counter.
fn anon_type(t string) string {
	if !t.contains('Anon') {
		return t
	}
	mut out := t
	for kind in ['Struct', 'Union'] {
		marker := 'Anon${kind}_'
		mut from := 0
		for {
			start := out.index_after(marker, from) or { break }
			mut end := start
			for end < out.len && (out[end].is_alnum() || out[end] == `_`) {
				end++
			}
			name := out[start..end]
			counter := name.all_after_last('_')
			if name.contains('_x2e_v_') && counter.len > 0 && counter.bytes().all(it.is_digit()) {
				repl := '_VAnon${kind}${counter}'
				out = out[..start] + repl + out[end..]
				from = start + repl.len
			} else {
				from = end
			}
		}
	}
	return out
}

// type_text renders a type as V 0.5.2 did for this file: each module
// qualifier, wherever it sits in the type, written as the module's resolved
// path (`[]flat.NodeId` -> `[]v.flat.NodeId`, `m4.Vec4` -> `gg.m4.Vec4`), a
// type brought in by a selective import qualified the same way, and a
// function type as `fn (...)`.
fn (f &V3File) type_text(t_ string) string {
	t := anon_type(t_)
	mut out := []u8{cap: t.len + 16}
	mut i := 0
	for i < t.len {
		c := t[i]
		if !(c.is_letter() || c == `_`) || (i > 0 && (t[i - 1].is_alnum() || t[i - 1] == `_`)) {
			out << c
			i++
			continue
		}
		// a dotted name, `a`, `flat.NodeId`, `gg.m4.Vec4`
		mut j := i
		for j < t.len {
			if t[j].is_alnum() || t[j] == `_` {
				j++
			} else if t[j] == `.` && j + 1 < t.len && (t[j + 1].is_letter() || t[j + 1] == `_`) {
				j++
			} else if t[j..].starts_with(flat.named_variant_marker) {
				// the struct V3 declares for a named variant, `Expr@variant@Count`, is
				// one name: its `Count` is the variant's, not a type an import selects
				j += flat.named_variant_marker.len
			} else {
				break
			}
		}
		mut word := t[i..j]
		if word == 'fn' && j < t.len && t[j] == `(` {
			word = 'fn '
		} else if word.contains('.') {
			if full := f.imports[word.all_before('.')] {
				word = full + '.' + word.all_after('.')
			}
		} else if word[0].is_capital() {
			// a type from a selective import, `import m { T }`, is `m.T`
			if mod := f.selected[word] {
				word = mod + '.' + word
			}
		}
		out << word.bytes()
		i = j
	}
	return out.bytestr()
}

// base_name keeps a type's final identifier, as V 0.5.2's base_type_name did:
// `[]&ast.Expr` -> `Expr`, `veb.Middleware[Context]` -> `Middleware`. The
// struct of a named variant is one identifier, `Expr@variant@Count`: the sum
// type `type Expr = Count(int) | Void` declares it (see named_sum_type_decl in
// v/parser), and the variant's name alone, `Count`, names no type.
fn base_name(t string) string {
	name := strip_generic_args(anon_type(t))
	mut out := ''
	mut i := 0
	for i < name.len {
		ch := name[i]
		if (ch >= `a` && ch <= `z`) || (ch >= `A` && ch <= `Z`) || (ch >= `0` && ch <= `9`)
			|| ch == `_` {
			out += ch.ascii_str()
		} else if out != '' && name[i..].starts_with(flat.named_variant_marker) {
			out += flat.named_variant_marker
			i += flat.named_variant_marker.len
			continue
		} else {
			out = ''
		}
		i++
	}
	return out
}

// type_ref names a type as an `embeds` or `references` edge records it: its
// bare name, `Base`, or with the path of the module it comes from,
// `veb.Context` -> `veb.Context`, `[]json.Any` -> `x.json2.Any`, and `Image`
// from `import sokol.gfx { Image }` -> `sokol.gfx.Image`, so that
// resolve_type_ref doesn't take a local type of the same name for it. A C or JS
// type keeps its qualifier, `C.Window` and `JS.Number`, since only a C or JS
// declaration is that type.
fn (f &V3File) type_ref(t string) string {
	base := base_name(t)
	name := strip_generic_args(anon_type(t))
	if base != '' && name.ends_with('.' + base) {
		head := name[..name.len - base.len - 1]
		mut i := head.len
		for i > 0 && (head[i - 1].is_alnum() || head[i - 1] == `_` || head[i - 1] == `.`) {
			i--
		}
		// a variadic `...JS.Any` leaves its dots on the qualifier
		qual := head[i..].trim_left('.')
		if qual in ['C', 'JS'] {
			return '${qual}.${base}'
		}
		// as written, `json.Any`, or as type_text renders it, `x.json2.Any`
		if path := f.imports[qual] {
			return '${path}.${base}'
		}
		for _, path in f.imports {
			if path == qual {
				return '${path}.${base}'
			}
		}
		return base
	}
	if path := f.selected[base] {
		return '${path}.${base}'
	}
	return base
}

// add_type_ref records that `from` references the type written `t`, as
// type_ref names it. An anonymous struct or union names no declaration: V3
// names it after the file and a counter that starts again in each file, so
// `_VAnonStruct1` is a different struct in each file that has one. `from`,
// the declaration that writes the `struct { ... }`, references the types of
// its fields instead, and of a nested one's fields.
fn (f &V3File) add_type_ref(from string, t string, mut edges []Edge, mut seen map[string]bool) {
	if f.anon.len > 0 {
		name := base_name(t)
		if id := f.anon[name] {
			if name in seen {
				return
			}
			seen[name] = true
			for k in f.kids(id) {
				fd := f.node(k)
				if fd.kind == .field_decl {
					f.add_type_ref(from, fd.typ_text(), mut edges, mut seen)
				}
			}
			return
		}
	}
	add_ref(from, f.type_ref(t), f.rel, mut edges, mut seen)
	// `Bar[Foo]` names Foo too (a type parameter, `Bar[T]`, is skipped by add_ref)
	for arg in generic_type_args(t) {
		f.add_type_ref(from, arg, mut edges, mut seen)
	}
}

// recv_type renders a receiver type as walk_call stamps it: an unqualified type
// gets this module's id, a qualified one keeps its module.
fn (f &V3File) recv_type(t string) string {
	r := f.type_text(t).trim_left('&')
	return if r.contains('.') { r } else { '${f.mod_id}.${r}' }
}

// decl_name maps a V3 declaration name to V 0.5.2's: the static-method form
// `T@static@f` becomes `T__static__f`, and the `@` escape on a keyword name
// (`@type`) and a `C.`/`JS.` prefix are dropped.
fn decl_name(v string) string {
	return v.replace('@static@', '__static__').all_after_last('.').trim_left('@')
}

// host_qualifier is the `C.` or `JS.` a declaration name starts with, which
// decl_name drops, and '' for a V declaration.
fn host_qualifier(v string) string {
	return if v.starts_with('C.') {
		'C.'
	} else if v.starts_with('JS.') {
		'JS.'
	} else {
		''
	}
}

// source_name is a function's name as its declaration writes it: `Box.new` for the
// static method `Box__static__new` that decl_name gives, which its `fn Box.new[T]`
// header is found by.
fn source_name(name string) string {
	return name.replace('__static__', '.')
}

// literal_captures are the names in a function literal's capture list, `a` and `b` of
// `fn [a, mut b] () {}`, read from its source, as the flat AST keeps no node for them; comments and
// line breaks may stand anywhere in it. none for a literal with no source of its own there: the
// parser lowers a `$tmpl` in an expression to one that it writes itself, capturing what the
// template names, whose position is in the text it generated, not in this file. It is told by what
// the file holds there: a literal starts `fn`, then a list or its parameters, and ends in `}`. A
// file that happens to hold all that at the position reads as one, which the docs disclose.
fn (f &V3File) literal_captures(n flat.Node) ?[]string {
	end := int_min(int(n.pos.end), f.src.len)
	if n.pos.offset < 0 || n.pos.offset >= end {
		return none
	}
	head := f.src[n.pos.offset..end]
	if !head.starts_with('fn') || !head.ends_with('}') {
		return none
	}
	mut i := 2
	for i < head.len {
		next := past_comment(head, i)
		if next != i {
			i = next
		} else if head[i].is_space() {
			i++
		} else {
			break
		}
	}
	if i >= head.len || (head[i] != `[` && head[i] != `(`) {
		return none
	}
	if head[i] == `(` {
		return []string{}
	}
	i++
	mut list := []u8{}
	for i < head.len && head[i] != `]` {
		next := past_comment(head, i)
		if next != i {
			i = next
			continue
		}
		list << head[i]
		i++
	}
	mut names := []string{}
	for part in list.bytestr().split(',') {
		// `mut b`: the name comes last
		words := part.fields()
		if words.len > 0 {
			names << words.last()
		}
	}
	return names
}

// past_comment is the offset after the `//` or `/* */` comment at `i` in `s`, which V lets nest, or
// `i` when none starts there.
fn past_comment(s string, i int) int {
	if i + 1 >= s.len || s[i] != `/` {
		return i
	}
	if s[i + 1] == `/` {
		return s.index_after('\n', i) or { s.len }
	}
	if s[i + 1] != `*` {
		return i
	}
	mut depth := 0
	mut at := i
	for at + 1 < s.len {
		if s[at] == `/` && s[at + 1] == `*` {
			depth++
			at += 2
		} else if s[at] == `*` && s[at + 1] == `/` {
			depth--
			at += 2
			if depth == 0 {
				return at
			}
		} else {
			at++
		}
	}
	return s.len
}

// visible_in_literal keeps the entries of a variable map that a function literal sees: a variable
// it captures (`names`), with any path off it (`x.inner`), and a `$for` loop's variable, typed as
// builtin's comptime_for_types, which V lets it read without a capture.
fn visible_in_literal(vars map[string]string, names []string) map[string]string {
	mut kept := map[string]string{}
	for name, value in vars {
		if name.all_before('.') in names || value.starts_with('t:builtin.') {
			kept[name] = value
		}
	}
	return kept
}

fn (mut f V3File) extract(root flat.NodeId) ([]Symbol, []Edge) {
	mut syms := []Symbol{}
	mut edges := []Edge{}
	top := f.kids(root)
	mut declared := 'main'
	mut mod_line := 1
	mut module_written := false
	for id in top {
		n := f.node(id)
		if n.kind == .module_decl {
			declared = n.value_text()
			mod_line = f.line_of(n.pos.offset)
			module_written = true
		}
	}
	f.mod_id = module_id(f.rel, declared)
	f.declared = declared
	mod_id := f.mod_id
	syms << Symbol{
		id:        mod_id
		name:      mod_id
		kind:      .mod_
		signature: 'module ${declared}'
		file:      f.rel
		line:      mod_line
		recipe:    if module_written { '' } else { module_unwritten }
	}
	// an import inside `$if mysql ? { import db.mysql }` counts too, as every
	// branch of a `$if` does (extract_v3)
	for id in f.top_level_decls(top) {
		n := f.node(id)
		if n.kind != .import_decl {
			continue
		}
		written := n.value_text()
		path := resolve_import(written, f.real_path, f.rel)
		alias := if n.typ_text() != '' { n.typ_text() } else { written.all_after_last('.') }
		f.imports[alias] = path
		if n.typ_text() == '' && written != path {
			// an unaliased path that redirects (an alias directory, `x.json2`) is
			// still written as it was
			f.imports[written] = path
		}
		for k in f.kids(id) {
			sel := f.node(k)
			if sel.kind == .ident {
				f.selected[sel.value_text()] = path
			}
		}
		syms << Symbol{
			id:        import_id(mod_id, path)
			name:      path
			kind:      .import_
			signature: 'import ${path}' + if alias != path { ' as ${alias}' } else { '' } +
				if n.typ_text() == '' && written != path { ' from ${written}' } else { '' }
			file:      f.rel
			line:      f.line_of(n.pos.offset)
			parent:    mod_id
		}
		edges << Edge{
			from: mod_id
			to:   path
			kind: .imports
		}
	}
	f.extract_implied_imports(declared, mut syms, mut edges)
	if declared == 'main' {
		f.extract_script_main(top, mut syms, mut edges)
	}
	in_file := file_build(f.rel)
	mut branch_of := map[flat.NodeId]string{}
	f.top_level_builds(top, '', mut branch_of)
	for id in f.top_level_decls(top) {
		n := f.node(id)
		before := syms.len
		match n.kind {
			.fn_decl, .c_fn_decl { f.extract_fn(id, mut syms, mut edges) }
			.struct_decl { f.extract_struct(id, mut syms, mut edges) }
			.enum_decl { f.extract_enum(id, mut syms, mut edges) }
			.interface_decl { f.extract_interface(id, mut syms, mut edges) }
			.const_decl { f.extract_consts(id, mut syms, mut edges) }
			.global_decl { f.extract_globals(id, mut syms, mut edges) }
			.type_decl { f.extract_type(id, mut syms, mut edges) }
			else {}
		}
		build := join_build(in_file, branch_of[id] or { '' })
		if build != '' {
			for i in before .. syms.len {
				syms[i].build = build
			}
		}
	}
	return syms, edges
}

// extract_implied_imports records the modules V's parser imports by itself
// when a file uses certain syntax, as V 0.5.2's register_auto_import did:
// `builtin.closure` for an anonymous function, `sync.threads` for `spawn` or
// a `thread` type, `sync` for channels, `<-`, `shared`, `lock` and `select`,
// `math` for `**`, `v.preludes.embed_file` for `$embed_file` and `v.debug`
// for `$dbg`. Each is an import symbol whose signature ends in `(implied)`,
// on the line of its first use, so it serves dependency questions without
// passing for an import the file writes. A module doesn't imply itself, and
// an explicit import of the module comes first. Unlike V 0.5.2, it doesn't
// count an `it` expression (`a.map(it * 2)`) as a closure, since it compiles
// inline, nor a variable named `shared`.
fn (mut f V3File) extract_implied_imports(declared string, mut syms []Symbol, mut edges []Edge) {
	mut first := map[string]i32{}
	is_js := f.rel.ends_with('.js.v')
	for i, n in f.a.nodes {
		if i == 0 || n.pos.offset < 0 {
			continue
		}
		mut found := []string{}
		match n.kind {
			.fn_literal {
				// V 0.5.2 skipped it for the JS backend
				if !is_js {
					found << 'builtin.closure'
				}
			}
			.spawn_expr {
				found << 'sync.threads'
			}
			.lock_expr, .select_stmt {
				found << 'sync'
			}
			.debugger_stmt {
				found << 'v.debug'
			}
			.struct_init {
				if n.value_text() == 'embed_file.EmbedFileData' {
					found << 'v.preludes.embed_file'
					end := int_min(int(n.pos.end), f.src.len)
					if n.pos.offset < end && f.src[n.pos.offset..end].contains('.zlib') {
						found << 'v.preludes.embed_file.zlib'
					}
				} else if 'chan' in type_words(n.value_text()) {
					// a channel literal, `chan int{cap: 5}`
					found << 'sync'
				}
			}
			else {}
		}
		// `op` means an operator only on these; declarations reuse the field
		if n.kind in [.prefix, .infix, .assign, .selector_assign, .index_assign] {
			if n.op == .arrow {
				found << 'sync'
			} else if n.op in [.power, .power_assign] {
				found << 'math'
			}
		}
		if n.kind == .decl_assign && n.value_text() == 'shared' {
			found << 'sync'
		}
		if n.typ_text() != '' && n.kind != .struct_init {
			words := type_words(n.typ_text())
			if 'chan' in words || 'shared' in words {
				found << 'sync'
			}
			if 'thread' in words {
				found << 'sync.threads'
			}
		}
		for m in found {
			if m !in first || n.pos.offset < first[m] {
				first[m] = n.pos.offset
			}
		}
	}
	if first.len == 0 {
		return
	}
	mut written := map[string]bool{}
	for _, path in f.imports {
		written[path] = true
	}
	// a `module main` file, such as a test beside vlib/sync, imports `sync`
	own := if declared == 'main' { '' } else { own_module_name(f.rel) }
	mut mods := first.keys()
	mods.sort()
	for m in mods {
		if m == own || m in written {
			continue
		}
		syms << Symbol{
			id:        import_id(f.mod_id, m)
			name:      m
			kind:      .import_
			signature: 'import ${m} (implied)'
			file:      f.rel
			line:      f.line_of(first[m])
			parent:    f.mod_id
		}
		edges << Edge{
			from: f.mod_id
			to:   m
			kind: .imports
		}
	}
}

// type_words splits a type's text into its identifiers: `[]chan int` ->
// [chan, int].
fn type_words(t string) []string {
	mut words := []string{}
	mut start := -1
	for i := 0; i <= t.len; i++ {
		ident := i < t.len && (t[i].is_alnum() || t[i] == `_`)
		if ident && start < 0 {
			start = i
		} else if !ident && start >= 0 {
			words << t[start..i]
			start = -1
		}
	}
	return words
}

// own_module_name is the module a file in V's own `vlib` belongs to, as V
// names it (`vlib/sync/threads/x.v` -> `sync.threads`); '' elsewhere.
fn own_module_name(rel string) string {
	r := rel.replace('\\', '/')
	if !r.starts_with('vlib/') || !r[5..].contains('/') {
		return ''
	}
	return r[5..].all_before_last('/').replace('/', '.')
}

// script_stmt_kinds are the statements a V script may have at file scope.
const script_stmt_kinds = [flat.NodeKind.expr_stmt, .decl_assign, .assign, .selector_assign,
	.index_assign, .for_stmt, .for_in_stmt, .if_expr, .match_stmt, .defer_stmt, .return_stmt,
	.assert_stmt, .lock_expr, .select_stmt]

// extract_script_main gives a script, a `main` file with statements at file
// scope and no `fn main`, the `main` function V runs those statements as: V3
// leaves them at file scope, where V 0.5.2's script mode wrapped them.
fn (mut f V3File) extract_script_main(top []flat.NodeId, mut syms []Symbol, mut edges []Edge) {
	mut stmts := []flat.NodeId{}
	for id in top {
		n := f.node(id)
		if n.kind == .fn_decl && n.value_text() == 'main' {
			return
		}
		if n.kind in script_stmt_kinds {
			stmts << id
		}
	}
	if stmts.len == 0 {
		return
	}
	fid := '${f.mod_id}.main'
	first, _ := f.subtree_span(stmts[0])
	_, last := f.subtree_span(stmts.last())
	line := f.line_of(first)
	f.add_symbol(mut syms, mut edges, Symbol{
		id:        fid
		name:      'main'
		kind:      .function
		signature: 'fn main()'
		file:      f.rel
		line:      line
		// from the first statement to the end of the last, which V 0.5.2
		// recorded as line 1 to line 1
		end_line: f.line_of(if last > first { last - 1 } else { last })
		parent:    f.mod_id
	})
	mut seen := map[string]bool{}
	f.walk_list(stmts, V3CallCtx{
		from: fid
		file: f.rel
	}, mut edges, mut seen)
}

// top_level_decls flattens the `block` a file-scope `$if` leaves for the
// branch the parser kept (and, with every branch kept, the `comptime_if` that
// holds one block per branch) into the statements around it.
fn (f &V3File) top_level_decls(ids []flat.NodeId) []flat.NodeId {
	mut out := []flat.NodeId{cap: ids.len}
	for id in ids {
		n := f.node(id)
		if n.kind in [.block, .comptime_if] {
			out << f.top_level_decls(f.kids(id))
			continue
		}
		out << id
	}
	return out
}

// top_level_builds maps each declaration that top_level_decls flattens out of a
// file-scope `$if` to the condition of the branch it is in, `use_openssl ?` or
// `!windows`, nested ones joined by `&&` (see Symbol.build).
fn (f &V3File) top_level_builds(ids []flat.NodeId, cond string, mut out map[flat.NodeId]string) {
	for id in ids {
		n := f.node(id)
		match n.kind {
			.comptime_if {
				for i, k in f.kids(id) {
					// the block of `$if c`, then its `$else` (an `$else $if` is a
					// `$if` nested in the `$else`), as in method_branches
					c := f.build_cond(n)
					here := if i == 0 { c } else { negate_build(c) }
					f.top_level_builds([k], join_build(cond, here), mut out)
				}
			}
			.block {
				f.top_level_builds(f.kids(id), cond, mut out)
			}
			else {
				if cond != '' {
					out[id] = cond
				}
			}
		}
	}
}

// build_cond is the condition of the `$if` node `n` as its source writes it:
// `@OS == 'linux'`, `use_openssl ?`. The parser's own text for it has `@OS`
// replaced by the host's OS, `'macos'=='linux'`, which would make the graph differ
// by the OS that extracts it.
fn (f &V3File) build_cond(n flat.Node) string {
	at := int(n.pos.offset)
	if at >= 0 && at < f.src.len && f.src[at..].starts_with('\$if') {
		if end := f.src[at..].index('{') {
			return spaced_build(f.src[at + 3..at + end])
		}
	}
	// an arm of a file-scope `$match @OS` is a `$if` the parser makes, with no
	// source of its own and the host's OS for its subject
	c := spaced_build(n.value_text())
	host := "'${os.user_os()}' == "
	return if c.starts_with(host) { '@OS == ' + c[host.len..] } else { c }
}

// spaced_build is a `$if` condition, as the parser keeps it, `a?|| b?`, or as a
// file writes it, `a ?|| b ?`, spaced one way: `a ? || b ?`, `@OS == 'linux'`.
fn spaced_build(cond string) string {
	c := cond.replace(' ', '').replace('\t', '').replace('\n', '').replace('\r', '')
	return c.replace('?', ' ?').replace('&&', ' && ').replace('||', ' || ').replace('!=',
		'\x01').replace('==', ' == ').replace('\x01', ' != ')
}

// join_build is the condition that both `a` and `b` hold, either of which may be
// empty for every build.
fn join_build(a string, b string) string {
	if a == '' {
		return b
	}
	if b == '' {
		return a
	}
	return '${grouped_build(a)} && ${grouped_build(b)}'
}

// either_build is the condition that `a` or `b` holds, for two call sites of one
// edge: empty, every build, when either is, or when they have a condition and its
// opposite between them (`windows` and `!windows`, `windows || linux` and `!windows`,
// or `windows || linux` and `!(windows || linux)`).
fn either_build(a string, b string) string {
	if a == '' || b == '' {
		return ''
	}
	if a == b {
		return a
	}
	// each one's alternatives, and each as a whole
	mut alternatives := split_build(a, `|`)
	alternatives << split_build(b, `|`)
	alternatives << unbracketed(a)
	alternatives << unbracketed(b)
	for alt in alternatives {
		if opposite_term(alt) in alternatives {
			return ''
		}
	}
	if rest := absorbed_build(a, b) {
		return rest
	}
	return '${grouped_build(a)} || ${grouped_build(b)}'
}

// absorbed_build is the condition `(x && p) || (x && !p)` holds under, which is `x`: the
// terms of `a` other than `p`, when `b` has the opposite of `p` and the same other
// terms. none when no term of `a` is absorbed this way, so either_build joins them.
fn absorbed_build(a string, b string) ?string {
	at := split_build(a, `&`)
	bt := split_build(b, `&`)
	for p in at {
		q := opposite_term(p)
		if q !in bt {
			continue
		}
		rest := at.filter(it != p)
		others := bt.filter(it != q)
		mut sorted_rest := rest.clone()
		mut sorted_others := others.clone()
		sorted_rest.sort()
		sorted_others.sort()
		if sorted_rest == sorted_others {
			return rest.map(grouped_build(it)).join(' && ')
		}
	}
	return none
}

// grouped_build is `cond` in brackets when it has a `||` outside any brackets of its
// own, so that it keeps its meaning beside an `&&`.
fn grouped_build(cond string) string {
	mut depth := 0
	for i := 0; i < cond.len; i++ {
		match cond[i] {
			`(` {
				depth++
			}
			`)` {
				depth--
			}
			`|` {
				if depth == 0 && i + 1 < cond.len && cond[i + 1] == `|` {
					return '(${cond})'
				}
			}
			else {}
		}
	}
	return cond
}

// is_build_cond reports whether a `$if` condition, as the parser keeps it, picks
// builds: a flag, an OS, `@OS == 'linux'`, joined by `&&`, `||` and `!`. One that
// tests a type, `T is X` or `x in [A, B]`, or a member of a value, `field.is_option`
// in a `$for`, picks no build: every build compiles one branch or another of it.
fn is_build_cond(cond string) bool {
	mut c := cond
	// a string literal is no name: `@OS == 'macos'`
	for q in ['\'', '"'] {
		for {
			start := c.index(q) or { break }
			end := c.index_after(q, start + 1) or { break }
			c = c[..start] + c[end + 1..]
		}
	}
	if c.contains('.') {
		return false
	}
	for word in c.replace('(', ' ').replace(')', ' ').replace('!', ' ').fields() {
		if word in ['is', 'in'] {
			return false
		}
	}
	return true
}

// negate_build is the condition under which `cond` doesn't hold: `!x ?` for
// `x ?`, `windows` for `!windows`, `!(a || b)` for `a || b` and
// `!(@OS == 'linux')` for `@OS == 'linux'`.
fn negate_build(cond string) string {
	c := cond.trim_space()
	name := c.trim_left('!').trim_string_right(' ?')
	if name.len > 0 && name.bytes().all(it.is_letter() || it.is_digit() || it == `_`) {
		return if c.starts_with('!') { c[1..] } else { '!' + c }
	}
	return '!(${c})'
}

// os_file_builds are the OS a file-name suffix is for, as V decides which files
// to compile (pref.file_has_incompatible_os_only_suffix), as a `$if` condition.
// `_default` is left out: V compiles it on an OS without a file of its own, which
// no one condition says.
const os_file_builds = {
	'nix':                     '!windows'
	'windows':                 'windows'
	'linux':                   'linux'
	'macos':                   'macos'
	'darwin':                  'macos'
	'bsd':                     'bsd'
	'android_outside_termux':  'android && !termux'
	'termux':                  'termux'
	'android':                 'android'
	'ios':                     'ios'
	'freebsd':                 'freebsd'
	'openbsd':                 'openbsd'
	'netbsd':                  'netbsd'
	'dragonfly':               'dragonfly'
	'solaris':                 'solaris'
	'qnx':                     'qnx'
	'haiku':                   'haiku'
	'serenity':                'serenity'
	'vinix':                   'vinix'
	'wasm32_emscripten':       'wasm32_emscripten'
}

// arch_file_builds are the architectures a file-name suffix is for, as in
// pref.file_has_incompatible_target_suffix.
const arch_file_builds = ['amd64', 'x64', 'x86_64', 'arm64', 'aarch64', 'x86', 'i386', 'i486',
	'i586', 'i686', 'x32', 'x86_32', 'ia32', 'arm32', 'rv32', 'riscv32', 'rv64', 'riscv64', 'ppc',
	'ppc64', 'ppc64le', 's390x', 'loongarch64', 'sparc64', 'wasm32']

// file_build is the condition under which V compiles a file, from its name: a
// `_d_flag` or `_notd_flag` suffix (`flag ?`, `!flag ?`), an OS or architecture
// suffix (`_nix` is `!windows`), and the `.js.v` of the JavaScript backend (`js`).
// Empty for a file every build compiles.
fn file_build(rel string) string {
	name := rel.all_after_last('/')
	mut stem := name.all_before('.')
	mut conds := []string{}
	if name.ends_with('.js.v') {
		conds << 'js'
	}
	// a test is named as the file it tests, then `_test`
	stem = stem.trim_string_right('_test')
	for marker in ['_notd_', '_d_'] {
		if at := stem.last_index(marker) {
			flag := stem[at + marker.len..]
			if flag != '' {
				conds << if marker == '_d_' { '${flag} ?' } else { '!${flag} ?' }
				stem = stem[..at]
			}
			break
		}
	}
	mut os_cond := ''
	mut best := 0
	for suffix, cond in os_file_builds {
		// the longest suffix: `_android_outside_termux` before `_termux`
		if suffix.len > best && stem.ends_with('_' + suffix) {
			os_cond, best = cond, suffix.len
		}
	}
	if os_cond != '' {
		conds << os_cond
		stem = stem[..stem.len - best - 1]
	}
	for arch in arch_file_builds {
		if stem.ends_with('_' + arch) {
			conds << arch
			break
		}
	}
	// the conditions read from the end of the name; written from its start
	conds.reverse_in_place()
	return conds.join(' && ')
}

fn (mut f V3File) add_symbol(mut syms []Symbol, mut edges []Edge, s Symbol) {
	syms << s
	edges << Edge{
		from: s.parent
		to:   s.id
		kind: .defines
	}
}

fn (mut f V3File) extract_fn(id flat.NodeId, mut syms []Symbol, mut edges []Edge) {
	n := f.node(id)
	kids := f.kids(id)
	v := n.value_text()
	if (v.starts_with('C.') || v.starts_with('JS.')) && v.count('.') == 1 {
		// an extern binding; a method on a C type, `C.SSL.str`, is real V
		return
	}
	// V3 parses both `fn C.puts(...)` and a body-less V declaration (`fn slopediv(num u32)
	// int` in a .c.v file) as c_fn_decl, with the `C.` dropped from the name; only the
	// source line tells them apart. A C binding is a function of the C namespace, with id
	// `C.name`, so it cannot collide with a V function of the same name in its file.
	c_extern := n.kind == .c_fn_decl && f.declares_c_extern(f.line_of(n.pos.offset))
	if n.kind == .c_fn_decl && f.declares_extern(f.line_of(n.pos.offset)) && !c_extern {
		// a `fn JS.name` binding: call resolution to it is not modelled
		return
	}
	if v.starts_with('__v_') {
		// a function V3 synthesizes, such as one per file-scope $compile_error
		return
	}
	is_static := v.contains('@static@')
	mut params := []flat.NodeId{}
	for k in kids {
		if f.node(k).kind == .param {
			params << k
		}
	}
	is_method := !is_static && v.contains('.') && params.len > 0
	name := decl_name(v)
	if name == '' {
		return
	}
	line := f.line_of(n.pos.offset)
	mut recv_name := ''
	mut recv_typ := ''
	mut fid := '${f.mod_id}.${name}'
	if is_method {
		r := f.node(params[0])
		recv_name = r.value_text()
		recv_typ = f.type_text(r.typ_text())
		fid = '${f.mod_id}.${recv_typ.trim_left('&')}.${name}'
	}
	if c_extern {
		fid = 'C.${name}'
	}
	mut sig := if c_extern {
		'fn C.'
	} else if f.line_is_pub(line) {
		'pub fn '
	} else {
		'fn '
	}
	if is_method {
		sig += '(${f.receiver_text(recv_name, recv_typ, f.node(params[0]).is_mut, line)}) '
	}
	start := if is_method { 1 } else { 0 }
	mut parts := []string{}
	for i := start; i < params.len; i++ {
		pn := f.node(params[i])
		parts << f.param_text(pn, f.type_text(pn.typ_text()))
	}
	sig += '${name}(${parts.join(', ')})'
	if n.typ_text() != '' && n.typ_text() != 'void' {
		sig += ' ${f.type_text(n.typ_text())}'
	}
	// a method's own type parameters, `T` in `fn (d Doc) reflect[T]() T`
	own_tparams := if is_method { f.method_tparams(line, name) } else { []string{} }
	f.add_symbol(mut syms, mut edges, Symbol{
		id:        fid
		name:      name
		kind:      if is_method { SymbolKind.method } else { SymbolKind.function }
		signature: sig
		file:      f.rel
		line:      line
		end_line:  f.header_end_line(n.pos.offset)
		is_pub:    f.line_is_pub(line)
		parent:    f.mod_id
		doc:       doc_from(f.lines, line)
		recipe:    if is_method { split_type_args(recv_typ).join(',') } else { f.generic_params(line, 'fn ${source_name(name)}').join(',') }
		tparams:   own_tparams.join(',')
	})
	mut rseen := map[string]bool{}
	if is_method {
		f.add_type_ref(fid, recv_typ, mut edges, mut rseen)
		f.add_size_uses(fid, f.node(params[0]).typ_text(), line, mut edges)
	}
	for i := start; i < params.len; i++ {
		pn := f.node(params[i])
		f.add_type_ref(fid, pn.typ_text(), mut edges, mut rseen)
		f.add_size_uses(fid, pn.typ_text(), f.line_of(pn.pos.offset), mut edges)
	}
	if n.typ_text() != '' && n.typ_text() != 'void' {
		f.add_type_ref(fid, n.typ_text(), mut edges, mut rseen)
		f.add_size_uses(fid, n.typ_text(), line, mut edges)
	}
	mut locals := map[string]string{}
	mut vars := map[string]string{}
	mut mut_vars := []string{}
	for pid in params {
		pn := f.node(pid)
		if pn.value_text() != '' && pn.value_text() != '_' {
			vars[pn.value_text()] = if pn.typ_text() != '' { 't:' + f.type_text(pn.typ_text()) } else { '' }
			if pn.is_mut {
				mut_vars << pn.value_text()
			}
		}
	}
	// the `ctx` a veb route method uses without declaring it, which V declares for it
	if is_method && 'ctx' !in vars {
		context := f.implicit_veb_ctx(n, recv_typ, params)
		if context != '' {
			vars['ctx'] = context
		}
	}
	for i := start; i < params.len; i++ {
		pn := f.node(params[i])
		if t := f.param_type(pn) {
			locals[pn.value_text()] = t
		}
	}
	ctx := V3CallCtx{
		from:      fid
		recv_name: recv_name
		recv_type: if is_method { '${f.mod_id}.${recv_typ.trim_left('&')}' } else { '' }
		file:      f.rel
		// a method's body can name its receiver's type parameters and its own
		tparams:   if is_method {
			mut tps := split_type_args(recv_typ)
			tps << own_tparams
			tps
		} else {
			f.generic_params(line, 'fn ${source_name(name)}')
		}
		mut_vars:  mut_vars
		locals:    locals
		vars:      vars
	}
	// the body's calls and type references share the signature's map, so a type both name
	// is one edge, the signature's (a call's key has a \x00 in it, which no type name has)
	mut body := []flat.NodeId{}
	for k in kids {
		if f.node(k).kind != .param {
			body << k
		}
	}
	f.walk_list(body, ctx, mut edges, mut rseen)
}

// param_text renders a parameter as its declaration writes it, `mut buf []u8` and
// `shared s T`: V3 gives a `mut` parameter its type with a `&` for the reference it
// passes, `&[]u8`, and the source after its name says whether the `&` is written
// (`mut p &T`) or V's (`mut p T`); `shared` comes as part of its type.
fn (f &V3File) param_text(pn &flat.Node, typ string) string {
	if typ.starts_with('shared ') {
		return 'shared ${pn.value_text()} ${typ[7..]}'
	}
	if !pn.is_mut {
		return '${pn.value_text()} ${typ}'
	}
	after := f.src[int(pn.pos.end)..].trim_left(' \t')
	written := if typ.starts_with('&') && !after.starts_with('&') { typ[1..] } else { typ }
	return 'mut ${pn.value_text()} ${written}'
}

// receiver_text renders a method's receiver as its declaration writes it, `mut c T`,
// `c &T` or `mut c &T`, from the declaration's line: V3 gives a `mut` receiver the
// type `&T` and doesn't place the receiver's own span on it.
fn (f &V3File) receiver_text(name string, typ string, is_mut bool, line int) string {
	if !is_mut {
		return '${name} ${typ}'
	}
	mut written := typ
	if typ.starts_with('&') && line > 0 && line <= f.lines.len {
		decl := f.lines[line - 1]
		open := decl.index('fn (') or { decl.index('fn(') or { -1 } }
		recv := if open >= 0 { decl[open..].all_after('(').all_before(')') } else { '' }
		// `mut c &T` keeps its `&`; `mut c T` is V's
		if !recv.all_after(name).trim_space().starts_with('&') {
			written = typ[1..]
		}
	}
	return 'mut ${name} ${written}'
}

fn (mut f V3File) extract_struct(id flat.NodeId, mut syms []Symbol, mut edges []Edge) {
	n := f.node(id)
	short := decl_name(n.value_text())
	if short == '' {
		return
	}
	line := f.line_of(n.pos.offset)
	is_pub := f.line_is_pub(line)
	// a C struct, `struct C.name`, keeps its `C.` on the signature, which tells it from
	// a V struct of the same name (see field_of), and a JS one its `JS.` (see
	// resolve_type_ref)
	host_prefix := host_qualifier(n.value_text())
	// and on its id, `<module>.C.name`: it is a type of its own, not the V type `name`
	// of its module, such as the alias `type name = C.name` beside it, which would
	// otherwise share the id. Its methods are `<module>.C.name.method` already.
	sid := if host_prefix == 'C.' { '${f.mod_id}.C.${short}' } else { '${f.mod_id}.${short}' }
	f.add_symbol(mut syms, mut edges, Symbol{
		id:        sid
		name:      short
		kind:      .struct_
		signature: (if is_pub { 'pub ' } else { '' }) + 'struct ${host_prefix}${short}'
		file:      f.rel
		line:      line
		end_line:  f.line_of(n.pos.end)
		is_pub:    is_pub
		parent:    f.mod_id
		doc:       doc_from(f.lines, line)
		recipe:    f.generic_params(line, 'struct ${short}').join(',')
	})
	mut rseen := map[string]bool{}
	for k in f.kids(id) {
		fd := f.node(k)
		if fd.kind != .field_decl {
			continue
		}
		base := base_name(fd.typ_text())
		// an embedded struct with a default, `Base = value`, has no type of its own: V3
		// lists it as a field named by its type, with the default as its initializer
		embedded := if fd.value_text() == fd.typ_text() && base.len > 0 && base[0].is_capital() {
			fd.typ_text()
		} else if fd.typ_text() == '' && fd.value_text().len > 0 && fd.value_text()[0].is_capital() {
			fd.value_text()
		} else {
			''
		}
		if embedded != '' {
			// an embedded struct: V3 lists it as a field named by its type as
			// written, `Base`, `veb.Middleware[Context]`
			edges << Edge{
				from: sid
				to:   f.type_ref(embedded)
				kind: .embeds
				file: f.rel
			}
			add_ref(sid, f.type_ref(embedded), f.rel, mut edges, mut rseen)
			// `Base[[size]int]` sizes an array in its type argument
			f.add_size_uses(sid, embedded, f.line_of(fd.pos.offset), mut edges)
			// a default `Base = value` is also the field its calls are made from, so it
			// continues below as before; only a written type, `Base Type`, ends here
			if fd.typ_text() != '' {
				continue
			}
		}
		fline := f.line_of(fd.pos.offset)
		tname := f.type_text(fd.typ_text())
		fname := fd.value_text().trim_left('@')
		f.add_symbol(mut syms, mut edges, Symbol{
			id:        '${sid}.${fname}'
			name:      fname
			kind:      .field
			signature: '${fname} ${tname}'
			file:      f.rel
			line:      fline
			end_line:  f.line_of(fd.pos.end)
			is_pub:    f.field_is_pub(line, fline, n.value_text().starts_with('C.'))
			parent:    sid
		})
		// the default value is the field's own, apart from the struct's reference to its type
		mut fseen := map[string]bool{}
		f.walk_initializer(.field, fname, fline, f.kids(k), mut edges, mut fseen)
		f.add_type_ref(sid, fd.typ_text(), mut edges, mut rseen)
		f.add_size_uses(sid, fd.typ_text(), fline, mut edges)
	}
}

fn (mut f V3File) extract_enum(id flat.NodeId, mut syms []Symbol, mut edges []Edge) {
	n := f.node(id)
	short := decl_name(n.value_text())
	if short == '' {
		return
	}
	line := f.line_of(n.pos.offset)
	is_pub := f.line_is_pub(line)
	// `zero()` is V's own only on a @[flag] enum, so the flag goes in the signature
	is_flag := f.is_flag_enum(line)
	// V3's enum_decl spans only its name: the enum ends at the `}` after its
	// last field
	mut after := int(n.pos.end)
	for k in f.kids(id) {
		e := int(f.node(k).pos.end)
		if e > after {
			after = e
		}
	}
	close := f.src.index_after('}', after) or { after }
	f.add_symbol(mut syms, mut edges, Symbol{
		id:        '${f.mod_id}.${short}'
		name:      short
		kind:      .enum_
		signature: (if is_flag { '@[flag] ' } else { '' }) + (if is_pub { 'pub ' } else { '' }) + 'enum ${short}'
		file:      f.rel
		line:      line
		end_line:  f.line_of(i32(close))
		is_pub:    is_pub
		parent:    f.mod_id
		doc:       doc_from(f.lines, line)
	})
	// an enum's edges are only the constants its values name, `a = size`
	ctx := V3CallCtx{
		from: '${f.mod_id}.${short}'
	}
	for k in f.kids(id) {
		mut used := []Edge{}
		mut seen := map[string]bool{}
		f.walk_list(f.kids(k), ctx, mut used, mut seen)
		edges << used.filter(it.to.starts_with(const_use))
	}
}

fn (mut f V3File) extract_interface(id flat.NodeId, mut syms []Symbol, mut edges []Edge) {
	n := f.node(id)
	short := decl_name(n.value_text())
	if short == '' {
		return
	}
	iid := '${f.mod_id}.${short}'
	line := f.line_of(n.pos.offset)
	is_pub := f.line_is_pub(line)
	f.add_symbol(mut syms, mut edges, Symbol{
		id:        iid
		name:      short
		kind:      .interface_
		signature: (if is_pub { 'pub ' } else { '' }) + 'interface ${host_qualifier(n.value_text())}${short}'
		file:      f.rel
		line:      line
		end_line:  f.line_of(n.pos.end)
		is_pub:    is_pub
		parent:    f.mod_id
		doc:       doc_from(f.lines, line)
	})
	mut rseen := map[string]bool{}
	for k in f.kids(id) {
		m := f.node(k)
		if m.kind != .interface_field {
			continue
		}
		mline := f.line_of(m.pos.offset)
		if m.op == .dot {
			// a method; V3 marks it with `op`, its parameters are its children
			mut parts := []string{}
			mut mseen := map[string]bool{}
			mid := '${iid}.${m.value_text()}'
			for pk in f.kids(k) {
				pn := f.node(pk)
				if pn.kind == .param {
					parts << f.param_text(pn, f.type_text(pn.typ_text()))
					f.add_type_ref(mid, pn.typ_text(), mut edges, mut mseen)
					f.add_size_uses(mid, pn.typ_text(), mline, mut edges)
				}
			}
			mut sig := 'fn (${short}) ${m.value_text()}(${parts.join(', ')})'
			if m.typ_text() != '' && m.typ_text() != 'void' {
				sig += ' ${f.type_text(m.typ_text())}'
				f.add_type_ref(mid, m.typ_text(), mut edges, mut mseen)
				f.add_size_uses(mid, m.typ_text(), mline, mut edges)
			}
			f.add_symbol(mut syms, mut edges, Symbol{
				id:        mid
				name:      m.value_text()
				kind:      .method
				signature: sig
				file:      f.rel
				line:      mline
				end_line:  mline
				is_pub:    is_pub
				parent:    f.mod_id
				doc:       doc_from(f.lines, mline)
			})
			continue
		}
		// an embedded interface is a member with no type and a capitalized
		// name; fields are lower case
		base := base_name(m.value_text())
		if m.typ_text() == '' && base.len > 0 && base[0].is_capital() {
			edges << Edge{
				from: iid
				to:   f.type_ref(m.value_text())
				kind: .embeds
				file: f.rel
			}
			add_ref(iid, f.type_ref(m.value_text()), f.rel, mut edges, mut rseen)
			continue
		}
		if m.typ_text() != '' {
			f.add_symbol(mut syms, mut edges, Symbol{
				id:        '${iid}.${m.value_text()}'
				name:      m.value_text()
				kind:      .field
				signature: '${m.value_text()} ${f.type_text(m.typ_text())}'
				file:      f.rel
				line:      mline
				end_line:  mline
				is_pub:    is_pub
				parent:    iid
			})
			f.add_type_ref(iid, m.typ_text(), mut edges, mut rseen)
			f.add_size_uses(iid, m.typ_text(), mline, mut edges)
			// the parser leaves a size named by a constant on the field's name, `held[size]`
			if at := m.value_text().index('[') {
				f.add_size_uses(iid, m.value_text()[at..], mline, mut edges)
			}
		}
	}
}

fn (mut f V3File) extract_consts(id flat.NodeId, mut syms []Symbol, mut edges []Edge) {
	n := f.node(id)
	decl_line := f.line_of(n.pos.offset)
	is_pub := f.line_is_pub(decl_line)
	for k in f.kids(id) {
		cf := f.node(k)
		if cf.kind != .const_field {
			continue
		}
		name := decl_name(cf.value_text())
		value := f.kids(k)
		f.add_symbol(mut syms, mut edges, Symbol{
			id:        '${f.mod_id}.${name}'
			name:      name
			kind:      .constant
			signature: (if is_pub { 'pub ' } else { '' }) + 'const ${name}'
			file:      f.rel
			line:      f.line_of(cf.pos.offset)
			end_line:  f.line_of(cf.pos.end)
			is_pub:    is_pub
			parent:    f.mod_id
			doc:       doc_from(f.lines, decl_line)
			// the type follows from the value, `const names = ['a']`
			recipe: if value.len > 0 { f.recipe(value[0], V3CallCtx{}) } else { '' }
		})
		mut cseen := map[string]bool{}
		f.walk_initializer(.constant, name, f.line_of(cf.pos.offset), value, mut edges, mut cseen)
	}
}

// extract_globals records each `__global` variable, with its type when the
// declaration writes one and the recipe of its value otherwise.
fn (mut f V3File) extract_globals(id flat.NodeId, mut syms []Symbol, mut edges []Edge) {
	for k in f.kids(id) {
		g := f.node(k)
		if g.kind != .field_decl || g.value_text() == '' {
			continue
		}
		value := f.kids(k)
		typ := if g.typ_text() != '' { f.type_text(g.typ_text()) } else { '' }
		line := f.line_of(g.pos.offset)
		f.add_symbol(mut syms, mut edges, Symbol{
			id:        '${f.mod_id}.${g.value_text()}'
			name:      g.value_text()
			kind:      .global
			signature: '__global ${g.value_text()}' + if typ != '' { ' ${typ}' } else { '' }
			file:      f.rel
			line:      line
			end_line:  f.line_of(g.pos.end)
			parent:    f.mod_id
			doc:       doc_from(f.lines, line)
			recipe:    if typ != '' {
				't:' + typ
			} else if value.len > 0 {
				f.recipe(value[0], V3CallCtx{})
			} else {
				''
			}
		})
		// the type comes first and its value shares its map, so a type both name is one edge,
		// the type's, as a function's signature and body are (extract_fn)
		mut rseen := map[string]bool{}
		if typ != '' {
			// named as its calls are, since separate_member_ids may give it another id
			from := initializer_from(.global, f.rel, line, g.value_text())
			f.add_type_ref(from, g.typ_text(), mut edges, mut rseen)
			f.add_size_uses(from, g.typ_text(), line, mut edges)
		}
		f.walk_initializer(.global, g.value_text(), line, value, mut edges, mut rseen)
	}
}

fn (mut f V3File) extract_type(id flat.NodeId, mut syms []Symbol, mut edges []Edge) {
	n := f.node(id)
	short := decl_name(n.value_text())
	if short == '' {
		return
	}
	line := f.line_of(n.pos.offset)
	// `type C.DWORD = u32` names a C type, one name for the program, as `fn C.name` names
	// a C function, so its id is C.DWORD and a `C.DWORD(x)` conversion reaches it
	c_type := f.declares_c_type(line)
	tid := if c_type { 'C.${short}' } else { '${f.mod_id}.${short}' }
	is_pub := f.line_is_pub(line)
	mut parts := []string{}
	mut rhs := ''
	variants := f.kids(id)
	if variants.len > 0 {
		for k in variants {
			parts << f.type_text(f.node(k).value_text())
		}
		rhs = parts.join(' | ')
	} else {
		rhs = f.type_text(n.typ_text())
		if rhs.starts_with('fn') {
			parts << fn_type_parts(rhs)
		} else {
			parts << rhs
		}
	}
	f.add_symbol(mut syms, mut edges, Symbol{
		id:        tid
		name:      short
		kind:      .type_alias
		signature: (if is_pub { 'pub ' } else { '' }) + 'type ${if c_type { 'C.' } else { '' }}${short} = ${rhs}'
		file:      f.rel
		line:      line
		end_line:  line
		is_pub:    is_pub
		parent:    f.mod_id
		doc:       doc_from(f.lines, line)
	})
	mut rseen := map[string]bool{}
	for t in parts {
		f.add_type_ref(tid, t, mut edges, mut rseen)
	}
	// sizes are read from the types as written: fn_type_parts splits `[n + 1]int` on its spaces
	written := if variants.len > 0 { variants.map(f.node(it).value_text()) } else { [n.typ_text()] }
	for t in written {
		f.add_size_uses(tid, t, line, mut edges)
	}
}

// param_type is the type id of a parameter whose type is a plain name, for
// V3CallCtx.locals.
fn (f &V3File) param_type(pn &flat.Node) ?string {
	// a function value keeps its written type, whose return type a call of it has
	if pn.value_text() != '' && pn.value_text() != '_' && pn.typ_text().starts_with('fn') {
		return pn.typ_text()
	}
	t := f.recv_type(pn.typ_text())
	if pn.value_text() != '' && pn.value_text() != '_' && t.bytes().all(it.is_alnum() || it == `_` || it == `.`)
		&& !is_generic_param(t.all_after_last('.')) {
		return t
	}
	return none
}

// fn_type_parts returns the parameter and return types of a function type
// written as text, `fn(id NodeId) bool` -> [NodeId, bool].
fn fn_type_parts(t string) []string {
	open := t.index('(') or { return [] }
	close := t.last_index(')') or { return [] }
	mut out := []string{}
	if close > open + 1 {
		for p in t[open + 1..close].split(',') {
			words := p.trim_space().split(' ')
			out << words.last()
		}
	}
	ret := t[close + 1..].trim_space()
	if ret != '' {
		out << ret
	}
	return out
}

// V3CallCtx is what the call walk knows at one point in a body: the enclosing
// declaration, its receiver, the locals whose type is written in the code, and
// a type recipe (see recipe) for each variable whose type can be worked out.
struct V3CallCtx {
	from      string
	recv_name string
	recv_type string
	file      string
	// tparams are the type parameters of the enclosing function, or of its
	// receiver's generic type and its own, `T` in `fn encode[T](v T)`
	tparams []string
	// guards are the comptime conditions on a type parameter that the block being walked
	// is compiled under, each `+cond` or `-cond` (see guarded)
	guards []string
	// builds are the conditions of the `$if` branches around the block being walked,
	// outermost first, under which V compiles its calls (see built, Edge.build)
	builds []string
	// mut_vars are the `mut` parameters of the function being walked. A recipe can't tell `mut x T`
	// from `x &T`, both `t:&T` (see holds_is_check)
	mut_vars []string
mut:
	locals map[string]string
	vars   map[string]string
	// fallbacks is the declared type of each variable narrowed by a type
	// check (see narrowed), where its narrowed type lacks a method
	fallbacks map[string]string
	// pins is the type recipe that a `$if` on a `$for` loop variable fixes
	// its selector to, keyed as comptime_pin keys it (see comptime_pin); under
	// `kind:<variable>` what the `$if`s around the block narrow a field loop's
	// variable to (see comptime_kind_pin, field_any_step); and under
	// `loop:<variable>` the type a field loop walks the fields of
	pins map[string]string
	// aggregates is what each variable matched by a branch of several types, `A, B { ... }`,
	// may be, in the branch: those types (see aggregate_field_recipe)
	aggregates map[string][]string
}

// TypeCheck is a variable, or a field of one (`x.base_type`), narrowed to a type by
// `name is typ`, as written.
struct TypeCheck {
	name string
	typ  string
}

// narrowed_by is `ctx` with each variable in `checks` narrowed to its type. `x is v` on a
// variable `v`, as in `$for v in T.variants`, is each variant in turn, which names no one type.
fn (ctx V3CallCtx) narrowed_by(checks []TypeCheck) V3CallCtx {
	mut out := ctx
	for c in checks {
		if ctx.is_variant_var(c.typ) {
			continue
		}
		out = out.narrowed(c.name, 't:' + c.typ)
	}
	return out
}

// is_variant_var reports whether `name` is the variable of a `$for v in T.variants` loop, which a
// type check names as `x is v`.
fn (ctx V3CallCtx) is_variant_var(name string) bool {
	return (ctx.vars[name] or { '' }) == 't:builtin.VariantData'
}

// narrowed is `ctx` with the variable `name` taken to have the type `recipe`
// (see recipe). A narrowed receiver is no longer the receiver's own type, so a
// call on it goes by its recipe.
fn (ctx V3CallCtx) narrowed(name string, recipe string) V3CallCtx {
	// the declared type, which a method the narrowed type lacks is looked up on
	// (`x is Prim && x.name()` where `name` is on the sum type)
	declared := if name in ctx.fallbacks {
		ctx.fallbacks[name]
	} else if name in ctx.vars {
		ctx.vars[name]
	} else if name in ctx.locals {
		't:' + ctx.locals[name]
	} else if name == ctx.recv_name && ctx.recv_type != '' {
		't:' + ctx.recv_type
	} else {
		''
	}
	mut fallbacks := ctx.fallbacks.clone()
	fallbacks[name] = declared
	mut out := V3CallCtx{
		...ctx.with_vars([name], [recipe])
		fallbacks: fallbacks
	}
	if name == ctx.recv_name {
		out = V3CallCtx{
			...out
			recv_name: ''
			recv_type: ''
		}
	}
	return out
}

// comptime_for_types are the builtin types of a `$for` loop's variable, by what it walks. The
// parser names a loop over a call `strings` (`$for part in 'a/b'.split('/')`), whose parts V
// requires to be strings.
const comptime_for_types = {
	'strings':    'string'
	'params':     'FunctionParam'
	'fields':     'FieldData'
	'attributes': 'VAttribute'
	'methods':    'FunctionData'
	'values':     'EnumData'
	'variants':   'VariantData'
}

// with_fallback is `ctx` with the type a method the variable `name`'s own type lacks is looked up
// on (see fallback_receiver), which keeps the type it has.
fn (ctx V3CallCtx) with_fallback(name string, recipe string) V3CallCtx {
	mut fallbacks := ctx.fallbacks.clone()
	fallbacks[name] = recipe
	return V3CallCtx{
		...ctx
		fallbacks: fallbacks
	}
}

// comptime_kind_var reads a `$if` condition that tests a variable for a kind of one builtin
// type, `v is $map`, as the variable and that type. none for any other condition.
fn comptime_kind_var(cond string) ?(string, string) {
	parts := cond.trim_space().split(' ')
	if parts.len != 3 || parts[1] != 'is' {
		return none
	}
	return match parts[2] {
		'$map' { parts[0], 'map' }
		'$array' { parts[0], 'array' }
		else { none }
	}
}

// comptime_type_is reads a `$if` condition that tests one type, `T is Empty`,
// as the name and the type: `T` and `Empty`. It is empty for any other
// condition, such as `T is $int`, which names a kind of types, not one type.
fn comptime_type_is(cond string) (string, string) {
	parts := cond.trim_space().split(' ')
	if parts.len != 3 || parts[1] != 'is' {
		return '', ''
	}
	typ := parts[2]
	if typ == '' || !(typ[0].is_letter() || typ[0] == `_`) {
		return '', ''
	}
	for c in typ {
		if !(c.is_alnum() || c == `_` || c == `.`) {
			return '', ''
		}
	}
	return parts[0], typ
}

// is_tparam_recipe reports whether a recipe is exactly a type parameter, `t:T`, or a `mut` parameter
// of that type, which the parser writes `t:&T`.
fn is_tparam_recipe(recipe string, tparams []string) bool {
	return recipe.starts_with('t:') && recipe[2..].trim_left('&') in tparams
}

// holds_is_check reports whether V's `$if name is X` can hold for the variable `name` typed by a type
// parameter, so that the block sees it as X: for `x T`, `mut x T` and `mut x &T`, but never for a
// concrete X on `x &T`, whose test is of the pointer.
fn (ctx V3CallCtx) holds_is_check(name string) bool {
	recipe := ctx.vars[name] or { return false }
	return is_tparam_recipe(recipe, ctx.tparams)
		&& (!recipe.starts_with('t:&') || name in ctx.mut_vars)
}

// guarded is `ctx` with the comptime condition `cond` known to hold (`+`) or to fail
// (`-`) in the block it walks: a `$if` block holds its condition, and the `$else`
// blocks after it fail it.
// built is `ctx` in the branch of a `$if` whose condition is `cond`, `linux` or
// `!use_openssl ?` (see Edge.build).
fn (ctx V3CallCtx) built(cond string) V3CallCtx {
	mut builds := ctx.builds.clone()
	builds << cond
	return V3CallCtx{
		...ctx
		builds: builds
	}
}

fn (ctx V3CallCtx) guarded(sign string, cond string) V3CallCtx {
	mut guards := ctx.guards.clone()
	guards << sign + cond
	return V3CallCtx{
		...ctx
		guards: guards
	}
}

// comptime_guard_tparam reports whether a `$if` condition tests a type parameter, `T is X`
// or `T.unaliased_typ is X`, so that its blocks are compiled only for some instances of T.
fn comptime_guard_tparam(cond string, tparams []string) bool {
	parts := cond.trim_space().split(' ')
	if parts.len != 3 || parts[1] != 'is' {
		return false
	}
	lhs := parts[0]
	name := if lhs.ends_with('.unaliased_typ') { lhs[..lhs.len - '.unaliased_typ'.len] } else { lhs }
	return name in tparams
}

// comptime_kind_union reads a `$if` condition that tests one type parameter for any of several
// kinds, `T.unaliased_typ is $array_dynamic || T.unaliased_typ is $map`, as one guard with the
// kinds joined by `|`: `T.unaliased_typ is $array_dynamic|$map` (see guarded_instances). '' for
// any other condition.
fn comptime_kind_union(cond string, tparams []string) string {
	parts := cond.trim_space().split(' || ')
	if parts.len < 2 {
		return ''
	}
	mut lhs := ''
	mut kinds := []string{}
	for p in parts {
		if !comptime_guard_tparam(p, tparams) {
			return ''
		}
		words := p.trim_space().split(' ')
		if !words[2].starts_with('$') || (lhs != '' && words[0] != lhs) {
			return ''
		}
		lhs = words[0]
		kinds << words[2]
	}
	return '${lhs} is ${kinds.join('|')}'
}

// retyped is `ctx` with the type parameter `name` taken to be `typ`, in each
// variable, local and receiver whose type names it (`value T` becomes `value Empty`).
fn (ctx V3CallCtx) retyped(name string, typ string) V3CallCtx {
	mut vars := map[string]string{}
	for k, r in ctx.vars {
		vars[k] = retype_recipe(r, name, typ)
	}
	mut fallbacks := map[string]string{}
	for k, r in ctx.fallbacks {
		fallbacks[k] = retype_recipe(r, name, typ)
	}
	mut locals := map[string]string{}
	for k, t in ctx.locals {
		locals[k] = subst_word(t, name, typ)
	}
	return V3CallCtx{
		...ctx
		recv_type: subst_word(ctx.recv_type, name, typ)
		locals:    locals
		vars:      vars
		fallbacks: fallbacks
	}
}

// retype_recipe is `recipe` with the type parameter `name` replaced by `typ` in
// each step that names a type: the start `t:T`, and a generic call's type
// argument `p:T`.
fn retype_recipe(recipe string, name string, typ string) string {
	if !recipe.contains(name) {
		return recipe
	}
	mut alts := []string{}
	for alt in recipe.split(recipe_alt) {
		mut steps := []string{}
		for step in alt.split(recipe_sep) {
			if step.starts_with('t:') && subst_word(step[2..], name, typ) != step[2..] {
				// a type that names the parameter, narrowed to `typ`: both are kept, since whether
				// `typ` is an interface, which keeps the parameter, is known only to resolve_edges
				steps << 'ctp:' + step[2..] + ':' + subst_word(step[2..], name, typ)
			} else if step.starts_with('p:') {
				steps << 'p:' + subst_word(step[2..], name, typ)
			} else {
				steps << step
			}
		}
		alts << steps.join(recipe_sep)
	}
	return alts.join(recipe_alt)
}

// js_constructor ends the name of a call that builds a JS binding's type.
const js_constructor = '.prototype.constructor'

// recipe_sep separates the steps of a type recipe. It is a control character
// that never occurs in V source and that the batch protocol passes through.
const recipe_sep = '\x05'

// recipe_alt separates a receiver's narrowed type recipe from the declared
// type recipe to fall back on, for a method the narrowed type doesn't have.
const recipe_alt = '\x06'

// methods_with_it are the array methods whose argument is an expression over
// each element, named `it`.
const methods_with_it = ['filter', 'map', 'any', 'all', 'count']

// with_vars returns `ctx` with `names` declared, each with its recipe ('' when
// its type is unknown); the new variable shadows any outer one.
fn (ctx V3CallCtx) with_vars(names []string, recipes []string) V3CallCtx {
	mut vars := ctx.vars.clone()
	mut locals := ctx.locals.clone()
	mut fallbacks := ctx.fallbacks.clone()
	// pins are rare (a `$if` on a loop variable), so they are copied only when some
	// are set, and a name declared here loses any pin it had
	mut pins := ctx.pins
	if pins.len > 0 {
		pins = pins.clone()
		for name in names {
			pins.delete('field:' + name)
			pins.delete('ret:' + name)
		}
	}
	// so are aggregates, and a name declared or narrowed here is no longer one, nor is a path off
	// it: `x.inner` of an `x` declared here is another variable's
	mut aggregates := ctx.aggregates
	if aggregates.len > 0 {
		aggregates = aggregates.clone()
		for name in names {
			for path in aggregates.keys() {
				if path == name || path.starts_with(name + '.') {
					aggregates.delete(path)
				}
			}
		}
	}
	for i, name in names {
		locals.delete(name)
		fallbacks.delete(name)
		vars[name] = recipes[i]
	}
	return V3CallCtx{
		...ctx
		locals:     locals
		vars:       vars
		fallbacks:  fallbacks
		pins:       pins
		aggregates: aggregates
	}
}

// comptime_kind_pin reads the condition of a `$if` as the kind of type it narrows a field
// loop's variable to, keyed `kind:<variable>`. `field.typ is $map` gives `$map`, a test
// of the field's type as declared; `field.unaliased_typ is $map` and V's flags
// (`field.is_map`, is_struct, is_array, is_enum), which V computes on the unaliased type,
// give `~$map`; `field.is_option` gives `$option`. A leading `!` negates it (`!$map`). It
// returns none for a test that names one type (see comptime_pin), no kind
// (`field.is_mut`), or a compound condition.
fn comptime_kind_pin(cond string) ?(string, string) {
	mut c := cond.trim_space()
	negated := c.starts_with('!')
	if negated {
		c = c[1..].trim_space()
	}
	if c.contains('&&') || c.contains('||') || c.contains('(') {
		return none
	}
	mut v := ''
	mut kind := ''
	if idx := c.index(' is ') {
		lhs := c[..idx].trim_space()
		rhs := c[idx + 4..].trim_space()
		if !rhs.starts_with('$') || rhs.contains(' ') {
			return none
		}
		if lhs.ends_with('.unaliased_typ') {
			v = lhs[..lhs.len - '.unaliased_typ'.len]
			kind = '~' + rhs
		} else if lhs.ends_with('.typ') {
			v = lhs[..lhs.len - 4]
			kind = rhs
		} else {
			return none
		}
	} else {
		dot := c.last_index('.') or { return none }
		v = c[..dot]
		kind = match c[dot + 1..] {
			'is_struct' { '~$struct' }
			'is_array' { '~$array' }
			'is_map' { '~$map' }
			'is_enum' { '~$enum' }
			'is_option' { '$option' }
			else { return none }
		}
	}
	if v == '' || !v.bytes().all(it.is_alnum() || it == `_`) {
		return none
	}
	return 'kind:' + v, if negated { '!' + kind } else { kind }
}

// negate_kind is the kind of a field narrowing (comptime_kind_pin) the other way round:
// `!$map` for `$map` and `$map` for `!$map`.
fn negate_kind(kind string) string {
	return if kind.starts_with('!') { kind[1..] } else { '!' + kind }
}

// add_kind is the kinds `old` (`;`-separated, see field_any_step) with `kind` added.
fn add_kind(old string, kind string) string {
	return if old == '' { kind } else { old + ';' + kind }
}

// comptime_pin reads the condition of a `$if` as the type it fixes a `$for`
// loop variable's selector to. `field.typ is int` fixes `x.$(field.name)` to
// an int in its block, and `method.return_type is string` fixes `x.$method()`
// to a string. It returns the key that the selector looks up (see
// comptime_field_pin and comptime_ret_pin) and the recipe of the type. A test
// that names no one type (`$map`, `!is`, a compound condition) fixes nothing.
fn comptime_pin(cond string) ?(string, string) {
	if key, step := comptime_name_pin(cond) {
		return key, step
	}
	idx := cond.index(' is ') or { return none }
	lhs := cond[..idx].trim_space()
	rhs := cond[idx + 4..].trim_space()
	if rhs == '' || rhs.starts_with('$') || rhs.contains(' ') || is_generic_param(rhs) {
		return none
	}
	mut key := ''
	if lhs.ends_with('.typ') {
		key = 'field:' + lhs[..lhs.len - 4]
	} else if lhs.ends_with('.return_type') {
		key = 'ret:' + lhs[..lhs.len - 12]
	} else {
		return none
	}
	name := key.all_after(':')
	if name == '' || !name.bytes().all(it.is_alnum() || it == `_`) {
		return none
	}
	return key, 't:' + rhs
}

// comptime_name_pin is the pin a `$if field.name == 'x'` makes in a field loop: the loop's
// `y.$(field.name)` in its block is the field `x` of `y`, so the pin is that step
fn comptime_name_pin(cond string) ?(string, string) {
	idx := cond.index(' == ') or { return none }
	lhs := cond[..idx].trim_space()
	rhs := cond[idx + 4..].trim_space()
	if !lhs.ends_with('.name') || rhs.len < 3 || !rhs.starts_with("'") || !rhs.ends_with("'") {
		return none
	}
	name := rhs[1..rhs.len - 1]
	if !name.bytes().all(it.is_alnum() || it == `_`) {
		return none
	}
	return 'name:' + lhs[..lhs.len - 5], 'f:' + name
}

// comptime_name_step is the field step of `x.$(field.name)`, the selector `sel`, when a
// `$if field.name == 'x'` around it names the field: `f:x`, or '' when none does.
fn (f &V3File) comptime_name_step(sel flat.NodeId, ctx V3CallCtx) string {
	ks := f.kids(sel)
	if ks.len != 2 {
		return ''
	}
	inner := f.node(ks[1])
	ik := f.kids(ks[1])
	if inner.kind != .selector || inner.value_text() != 'name' || ik.len != 1 {
		return ''
	}
	if f.node(ik[0]).kind != .ident {
		return ''
	}
	return ctx.pins['name:' + f.node(ik[0]).value_text()] or { '' }
}

// comptime_field_pin is the recipe of `x.$(field.name)`, the selector `sel`
// whose inner name is `field.name`, when a `$if field.typ is T` around it
// fixes that field to T. The field is the one the loop walks, so its type is T
// wherever the `$if` holds.
fn (f &V3File) comptime_field_pin(sel flat.NodeId, ctx V3CallCtx) string {
	ks := f.kids(sel)
	if ks.len != 2 {
		return ''
	}
	inner := f.node(ks[1])
	ik := f.kids(ks[1])
	if inner.kind != .selector || inner.value_text() != 'name' || ik.len != 1 {
		return ''
	}
	if f.node(ik[0]).kind != .ident {
		return ''
	}
	return ctx.pins['field:' + f.node(ik[0]).value_text()] or { '' }
}

// field_any_step reads `x.$(field.name)`, the selector `sel`, in a `$for field in
// X.fields` loop that no `$if` fixes to one field or type: the `;`-separated narrowings
// of the enclosing `$if`s, each a kind (`~$struct;!$map`, see comptime_kind_pin) or a
// field or type an earlier branch took (`!n:name`, `!t:int`), and X as the loop writes
// it. Each iteration is another field, so a call on the selector reaches every field of X
// that the narrowings keep (the `fa:` step, see recipe). ('', '') when the inner name is
// not a field loop's variable.
fn (f &V3File) field_any_step(sel flat.NodeId, ctx V3CallCtx) (string, string) {
	ks := f.kids(sel)
	if ks.len != 2 {
		return '', ''
	}
	inner := f.node(ks[1])
	ik := f.kids(ks[1])
	if inner.kind != .selector || inner.value_text() != 'name' || ik.len != 1 {
		return '', ''
	}
	if f.node(ik[0]).kind != .ident {
		return '', ''
	}
	v := f.node(ik[0]).value_text()
	if (ctx.vars[v] or { '' }) != 't:builtin.FieldData' {
		return '', ''
	}
	return ctx.pins['kind:' + v] or { '' }, ctx.pins['loop:' + v] or { '' }
}

// is_dollar_selector reports whether `id` is a comptime selector, `x.$(...)` or
// `x.$method`, which the parser writes as a selector named `$` on `x`.
fn (f &V3File) is_dollar_selector(id flat.NodeId) bool {
	return f.node(id).kind == .selector && f.node(id).value_text() == '$' && f.kids(id).len == 2
}

// comptime_ret_pin is the recipe of `x.$method()`, the selector `sel` whose
// inner name is the method loop's variable, when a `$if method.return_type is T`
// around it fixes that method's return type to T.
fn (f &V3File) comptime_ret_pin(sel flat.NodeId, ctx V3CallCtx) string {
	ks := f.kids(sel)
	if ks.len != 2 || f.node(ks[1]).kind != .ident {
		return ''
	}
	return ctx.pins['ret:' + f.node(ks[1]).value_text()] or { '' }
}

// walk_initializer records the calls in a declaration's initializer as calls
// from the declaration itself: a constant, a global or a struct field's
// default value has no body to walk. The declaration is named by initializer_from
// because its final id isn't known yet (see resolve_initializer_callers).
// `seen` is the declaration's own map, which a global's type has already written to.
fn (mut f V3File) walk_initializer(kind SymbolKind, name string, line int, ids []flat.NodeId, mut edges []Edge, mut seen map[string]bool) {
	f.walk_list(ids, V3CallCtx{
		from: initializer_from(kind, f.rel, line, name)
		file: f.rel
	}, mut edges, mut seen)
}

// initializer_from is the caller of a call in a constant's, global's or struct
// field's initializer, until resolve_initializer_callers gives it the
// declaration's final id. The file, line, kind and name are what the symbol
// keeps through the renames that set that id.
fn initializer_from(kind SymbolKind, file string, line int, name string) string {
	return 'init\x00${int(kind)}\x00${file}\x00${line}\x00${name}'
}

// walk_list walks sibling nodes in order. A `:=` types its variables for the
// siblings after it and nothing outside this list, which is ordinary lexical
// scoping.
fn (mut f V3File) walk_list(ids []flat.NodeId, ctx V3CallCtx, mut edges []Edge, mut seen map[string]bool) {
	mut cur := ctx
	for id in ids {
		cur = f.walk(id, cur, mut edges, mut seen)
	}
}

// walk_args walks the arguments `args` of a call on `callee` as walk_list does, in `ctx`, and each
// lambda among them in `outer`, the call's own context, with its parameters typed as the call types
// them (lambda_recipes): `ctx` has `it`, `a` and `b` for `xs.filter(it.ok())`, which neither a
// lambda's body nor the call's receiver, read in `outer`, sees.
fn (mut f V3File) walk_args(callee flat.NodeId, args []flat.NodeId, ctx V3CallCtx, outer V3CallCtx, mut edges []Edge, mut seen map[string]bool) {
	mut cur := ctx
	for j, id in args {
		if f.node(id).kind == .lambda_expr {
			f.walk_lambda(id, outer, f.lambda_recipes(callee, j, id, outer), mut edges, mut seen)
			continue
		}
		cur = f.walk(id, cur, mut edges, mut seen)
	}
}

// walk_lambda walks the body of the lambda `id`, `|a, b| expr`, whose children are its parameters
// and then its body. Each parameter is a new variable, with the recipe of the same place in
// `recipes` ('' past its end), which shadows any outer one of its name.
fn (mut f V3File) walk_lambda(id flat.NodeId, ctx V3CallCtx, recipes []string, mut edges []Edge, mut seen map[string]bool) {
	kids := f.kids(id)
	if kids.len == 0 {
		return
	}
	mut names := []string{}
	mut rs := []string{}
	for i, k in kids[..kids.len - 1] {
		names << f.node(k).value_text()
		rs << if i < recipes.len { recipes[i] } else { '' }
	}
	f.walk(kids.last(), ctx.with_vars(names, rs), mut edges, mut seen)
}

// lambda_elem_methods are builtin's array methods whose lambda takes the array's elements, as
// V's checker types them: `xs.map(|x| x.name)`, `xs.sort(|a, b| a.n < b.n)`.
const lambda_elem_methods = ['filter', 'map', 'any', 'all', 'count', 'sort', 'sorted',
	'sort_with_compare', 'sorted_with_compare']

// lambda_recipes are the recipes of the parameters of the lambda `lam`, argument `j` of a call on
// `callee`, which V types from the function type the call expects there: parameter k of the
// function-typed parameter j of the method (`lm:name:j:k` step after the receiver's recipe, which
// an array's lambda_elem_methods read as its element, see Infer.method_lambda_param) or the function
// (`lc:` start, see Infer.lambda_param), or the type its declared type gives a function value
// the caller holds. Empty when the receiver has no recipe; '' for a parameter of a function value
// that has no declared function type, or whose type names a type parameter.
fn (f &V3File) lambda_recipes(callee flat.NodeId, j int, lam flat.NodeId, ctx V3CallCtx) []string {
	count := f.kids(lam).len - 1
	if count <= 0 {
		return []string{}
	}
	name, is_method, target := f.callee(callee, ctx)
	if name == '' {
		return []string{}
	}
	mut out := []string{}
	if is_method {
		r := f.recipe(target, ctx)
		if r == '' {
			return []string{}
		}
		// which method it is, and whether an array's, is known only once the receiver is followed
		for k in 0 .. count {
			out << r + recipe_sep + 'lm:${name}:${j}:${k}'
		}
		return out
	}
	if name in ctx.vars || name in ctx.locals {
		// a function value, `h(|x| x.f())` with `h fn (fn (Foo) string) string`: its declared type,
		// when it is one; a type parameter in it is not followed
		held := ctx.locals[name] or { '' }
		for k in 0 .. count {
			pt := lambda_param_text(held, j, k) or { '' }
			out << if pt == '' || is_generic_param(pt) || split_type_args(pt).any(is_generic_param(it)) {
				''
			} else {
				't:' + f.type_text(pt)
			}
		}
		return out
	}
	// the call site, as record_call keys its arguments, and the type arguments written, `f[int]`
	mut base := 'lc:' + name + recipe_sep + 'at:' + f.node(callee).pos.offset.str()
	if f.node(callee).kind == .index {
		ik := f.kids(callee)
		if ik.len > 1 {
			for ta in ik[1..] {
				base += recipe_sep + 'p:' + (f.type_arg(ta) or { '' })
			}
		}
	}
	for k in 0 .. count {
		out << base + recipe_sep + 'lp:${j}:${k}'
	}
	return out
}

fn (mut f V3File) walk(id flat.NodeId, ctx V3CallCtx, mut edges []Edge, mut seen map[string]bool) V3CallCtx {
	if int(id) < 0 {
		return ctx
	}
	n := f.node(id)
	kids := f.kids(id)
	f.body_type_refs(n, kids, ctx, mut edges, mut seen)
	f.record_field_uses(id, n, kids, ctx, mut edges, mut seen)
	f.record_const_use(id, n, kids, ctx, mut edges)
	match n.kind {
		.call {
			if kids.len > 0 {
				f.record_call(kids[0], kids[1..], ctx, mut edges, mut seen)
				callee := f.node(kids[0])
				ck := f.kids(kids[0])
				if callee.kind == .selector && ck.len > 0
					&& (callee.value_text() in methods_with_it || callee.value_text() in ['sort', 'sorted']) {
					// `xs.filter(it.ok())`: `it` is one element of `xs`, and so
					// are `a` and `b` in `xs.sort(a.x < b.x)`
					r := f.recipe(ck[0], ctx)
					f.walk(kids[0], ctx, mut edges, mut seen)
					elem := if r == '' { '' } else { r + recipe_sep + '[]' }
					it_ctx := if callee.value_text() in methods_with_it {
						ctx.with_vars(['it'], [elem])
					} else {
						ctx.with_vars(['a', 'b'], [elem, elem])
					}
					f.walk_args(kids[0], kids[1..], it_ctx, ctx, mut edges, mut seen)
					return ctx
				}
				if kids[1..].any(f.node(it).kind == .lambda_expr) {
					f.walk(kids[0], ctx, mut edges, mut seen)
					f.walk_args(kids[0], kids[1..], ctx, ctx, mut edges, mut seen)
					return ctx
				}
			}
		}
		.lambda_expr {
			// a lambda no call types, `|x| x.f()` as a value: its parameters are still its own
			f.walk_lambda(id, ctx, []string{}, mut edges, mut seen)
			return ctx
		}
		.comptime_if {
			// `$if T is Empty { ... }` in a generic function: V compiles the block
			// only when T is Empty, so a variable typed T is an Empty in it; the
			// other branches keep T
			if kids.len >= 1 {
				// `$if v is $map { v.clone() }`: a method the variable's type doesn't answer (a type
				// parameter's, in `for v in m`) is builtin's for that kind. Its own type stays first:
				// an alias of a map has its own methods, and a `[]Foo` its elements. A variable typed
				// T keeps T alone, whose instances answer. One written `&T`, `mut` or not, doesn't: V
				// calls builtin's `clone` on `mut x T` even for an alias that declares its own
				if kid, kind_type := comptime_kind_var(n.value_text()) {
					if kid in ctx.vars && (ctx.vars[kid].starts_with('t:&')
						|| !is_tparam_recipe(ctx.vars[kid], ctx.tparams)) {
						f.walk(kids[0], ctx.with_fallback(kid, 't:' + kind_type), mut edges, mut seen)
						f.walk_list(kids[1..], ctx, mut edges, mut seen)
						return ctx
					}
				}
				mut name, typ := comptime_type_is(n.value_text())
				// `$if x is v` on the variable of a variants loop is each variant in turn
				if ctx.is_variant_var(typ) {
					name = ''
				}
				if name != '' && name in ctx.tparams {
					// the guard is for an interface, which keeps T (see guarded_instances), and names
					// it as comptime_recipe reads it: `Picked` of `import m { Picked }` is `m.Picked`
					checked := '${name} is ${f.type_text(typ)}'
					f.walk(kids[0], ctx.retyped(name, f.type_text(typ)).guarded('+', checked), mut edges, mut
						seen)
					f.walk_list(kids[1..], ctx.guarded('-', checked), mut edges, mut seen)
					return ctx
				}
				// `$if data is bool` on a variable of type T: `data` is a bool in the block
				// and `$if attr is Custom` on an attribute in `$for attr in T.attributes` is a Custom
				// (a variable typed T keeps T for an interface, as `$if T is Custom` does)
				if name != '' && ctx.holds_is_check(name) {
					typed := ctx.vars[name][2..]
					held := ctx.with_vars([name], ['ctp:' + typed + ':' + f.type_text(typ)]).guarded('+',
						'${typed.trim_left('&')} is ${f.type_text(typ)}')
					f.walk(kids[0], held, mut edges, mut seen)
					f.walk_list(kids[1..], ctx, mut edges, mut seen)
					return ctx
				}
				if name != '' && (ctx.vars[name] or { '' }) == 't:builtin.VAttribute' {
					f.walk(kids[0], ctx.with_vars([name], ['ct:' + f.type_text(typ)]), mut edges, mut seen)
					f.walk_list(kids[1..], ctx, mut edges, mut seen)
					return ctx
				}
			}
			// `$if T.unaliased_typ is string { ... }` in a generic function: the block is
			// compiled only for the instances of T that meet the condition, so its calls
			// carry it as a guard, and the blocks after it carry the negation
			guard := if comptime_guard_tparam(n.value_text(), ctx.tparams) {
				// a type named as the walk names one for `$if T is X` (see type_text), which is the
				// same type: `z.Iface` after `import lib.sub as z`, `Picked` of `import m { Picked }`
				subject, named := comptime_type_is(n.value_text())
				if named != '' { '${subject} is ${f.type_text(named)}' } else { n.value_text() }
			} else {
				comptime_kind_union(n.value_text(), ctx.tparams)
			}
			if kids.len >= 1 && guard != '' {
				f.walk(kids[0], ctx.guarded('+', guard), mut edges, mut seen)
				f.walk_list(kids[1..], ctx.guarded('-', guard), mut edges, mut seen)
				return ctx
			}
			// `$if field.typ is int { x.$(field.name) }` in a field loop: the
			// block's selector is an int (see comptime_pin). The branches after
			// it keep the context they had.
			if kids.len > 0 {
				if key, recipe := comptime_pin(n.value_text()) {
					mut pins := ctx.pins.clone()
					pins[key] = recipe
					f.walk(kids[0], V3CallCtx{ ...ctx, pins: pins }, mut edges, mut seen)
					// the branches after it are the loop's other fields: not the field it
					// names, `!n:x`, or not of the type it names, `!t:int` (see field_any_step)
					mut rest := ctx
					if key.starts_with('name:') || key.starts_with('field:') {
						v := key.all_after(':')
						neg := if key.starts_with('name:') { '!n:' } else { '!t:' }
						mut rest_pins := ctx.pins.clone()
						// a type as the file names it: `Foo` of `import c { Foo }` is `c.Foo`
						named := if key.starts_with('field:') {
							f.type_text(recipe[2..])
						} else {
							recipe[2..]
						}
						rest_pins['kind:' + v] = add_kind(ctx.pins['kind:' + v] or { '' },
							neg + named)
						rest = V3CallCtx{
							...ctx
							pins: rest_pins
						}
					}
					f.walk_list(kids[1..], rest, mut edges, mut seen)
					return ctx
				}
			}
			// `$if field.is_struct { x.$(field.name).init() }` in a field loop: the block's
			// selector is a field of that kind, and the branches after it are fields of
			// another kind (see field_any_step)
			if kids.len > 0 {
				if key, kind := comptime_kind_pin(n.value_text()) {
					old := ctx.pins[key] or { '' }
					mut held := ctx.pins.clone()
					held[key] = add_kind(old, kind)
					mut failed := ctx.pins.clone()
					failed[key] = add_kind(old, negate_kind(kind))
					f.walk(kids[0], V3CallCtx{ ...ctx, pins: held }, mut edges, mut seen)
					f.walk_list(kids[1..], V3CallCtx{ ...ctx, pins: failed }, mut edges, mut
						seen)
					return ctx
				}
			}
			// `$if linux { ... }`, `$if use_openssl ? { ... }`: a branch's calls are made
			// only in the builds that take it, the block's when the condition holds and
			// an `$else`'s when it doesn't (an `$else $if` is a `$if` nested in it)
			if kids.len > 0 && is_build_cond(n.value_text()) {
				c := f.build_cond(n)
				for i, k in kids {
					f.walk(k, ctx.built(if i == 0 { c } else { negate_build(c) }), mut edges, mut
						seen)
				}
				return ctx
			}
		}
		.comptime_for {
			// `$for field in T.fields`: each field is a builtin FieldData, and so on for the
			// other kinds of loop (comptime_for_types)
			parts := n.value_text().split('|')
			if parts.len == 2 && parts[1] in comptime_for_types {
				typ := comptime_for_types[parts[1]]
				mut inner := ctx.with_vars([parts[0]], ['t:builtin.${typ}'])
				if parts[1] == 'fields' {
					// the type the loop walks the fields of (see field_any_step), and no
					// narrowing yet: an outer loop's variable of the same name is another
					mut pins := inner.pins.clone()
					pins['loop:' + parts[0]] = f.type_text(n.typ_text())
					pins.delete('kind:' + parts[0])
					inner = V3CallCtx{
						...inner
						pins: pins
					}
				}
				f.walk_list(kids, inner, mut edges, mut seen)
				return ctx
			}
		}
		.select_branch {
			// `value := <-ch { ... }`: the name and the receive are the branch's first
			// children, and the body has the value
			if n.value_text() == 'recv' && kids.len >= 2 {
				f.walk(kids[1], ctx, mut edges, mut seen)
				inner := ctx.with_vars([f.node(kids[0]).value_text()], [f.recipe(kids[1], ctx)])
				f.walk_list(kids[2..], inner, mut edges, mut seen)
				return ctx
			}
		}
		.array_init {
			// `[]T{len: n, init: index.str()}`: V's `index` is the element's index, in `init` only
			for k in kids {
				in_init := f.node(k).kind == .field_init && f.node(k).value_text() == 'init'
				f.walk(k, if in_init { ctx.with_vars(['index'], ['t:int']) } else { ctx }, mut edges, mut
					seen)
			}
			return ctx
		}
		.for_in_stmt {
			if kids.len >= 3 {
				// `for v in xs`, `for k, v in xs`: the second slot is empty
				// without a key
				iter := f.node(kids[2])
				r := f.recipe(kids[2], ctx)
				mut names := []string{}
				mut recipes := []string{}
				if iter.kind == .range {
					names << f.node(kids[0]).value_text()
					recipes << range_recipe(f, kids[2], ctx)
				} else if int(kids[1]) < 0 {
					names << f.node(kids[0]).value_text()
					recipes << if r == '' { '' } else { r + recipe_sep + '[]' }
				} else {
					names << f.node(kids[0]).value_text()
					recipes << if r == '' { '' } else { r + recipe_sep + 'k' }
					names << f.node(kids[1]).value_text()
					recipes << if r == '' { '' } else { r + recipe_sep + '[]' }
				}
				f.walk_list(kids, ctx.with_vars(names, recipes), mut edges, mut seen)
				return ctx
			}
		}
		.if_expr {
			// `if x := f() { ... } else { ... }`: `x` is declared for the
			// first branch, and the error is `err` in the rest
			if kids.len >= 2 && f.node(kids[0]).kind == .decl_assign {
				guard := f.walk(kids[0], ctx, mut edges, mut seen)
				f.walk(kids[1], guard, mut edges, mut seen)
				f.walk_list(kids[2..], ctx.with_vars(['err'], ['t:IError']), mut edges, mut
					seen)
				return ctx
			}
			// `if x is T { ... }`: `x` is a T in the block, and the else
			// branches keep the type it had. `if x !is T { ... }` makes `x` a T in the
			// else branches, and after the `if` when its block always leaves
			// (`return`, `continue`, `panic()`)
			if kids.len >= 2 {
				f.walk(kids[0], ctx, mut edges, mut seen)
				f.walk(kids[1], ctx.narrowed_by(f.type_checks(kids[0])), mut edges, mut seen)
				otherwise := ctx.narrowed_by(f.false_checks(kids[0]))
				f.walk_list(kids[2..], otherwise, mut edges, mut seen)
				if kids.len == 2 && f.always_leaves(kids[1]) {
					return otherwise
				}
				return ctx
			}
		}
		.index {
			// `a[1..]` is a call V lowers to `array.slice`, which the source does not write
			if n.value_text() == 'range' && kids.len > 0 {
				f.record_lowered(kids[0], id, ctx, mut edges, mut seen)
			}
		}
		.assert_stmt {
			// `assert x is T`: what follows sees `x` as a T, as V3 narrows it
			// (apply_post_assert_smartcasts); the message runs where the check failed
			if kids.len >= 1 {
				f.walk_list(kids, ctx, mut edges, mut seen)
				return ctx.narrowed_by(f.type_checks(kids[0]))
			}
		}
		.infix {
			// `x is T && x.f()`: the right side sees `x` as a T
			if n.op == .logical_and && kids.len == 2 {
				f.walk(kids[0], ctx, mut edges, mut seen)
				f.walk(kids[1], ctx.narrowed_by(f.type_checks(kids[0])), mut edges, mut seen)
				return ctx
			}
			// `x !is T || x.f()`: so does the right side of an `||`
			if n.op == .logical_or && kids.len == 2 {
				f.walk(kids[0], ctx, mut edges, mut seen)
				f.walk(kids[1], ctx.narrowed_by(f.false_checks(kids[0])), mut edges, mut seen)
				return ctx
			}
		}
		.match_stmt {
			// `match x { T { ... } }`: `x` is a T in a branch with one type
			// pattern; a branch of values or `else` keeps its type
			if kids.len >= 1 {
				f.walk(kids[0], ctx, mut edges, mut seen)
				for k in kids[1..] {
					f.walk_list(f.kids(k), f.match_branch_ctx(kids[0], k, ctx), mut edges, mut
						seen)
				}
				return ctx
			}
		}
		.or_expr {
			// inside `or { ... }`, `err` is the error
			if kids.len == 2 {
				f.walk(kids[0], ctx, mut edges, mut seen)
				f.walk(kids[1], ctx.with_vars(['err'], ['t:IError']), mut edges, mut seen)
				return ctx
			}
		}
		.fn_literal {
			mut names := []string{}
			mut recipes := []string{}
			mut mut_vars := ctx.mut_vars.clone()
			for k in kids {
				p := f.node(k)
				if p.kind == .param && p.value_text() != '' {
					names << p.value_text()
					recipes << if p.typ_text() != '' { 't:' + f.type_text(p.typ_text()) } else { '' }
					mut_vars = mut_vars.filter(it != p.value_text())
					if p.is_mut {
						mut_vars << p.value_text()
					}
				}
			}
			// a literal sees the enclosing function's locals only as it captures them: `f(1)` in one
			// that doesn't capture a local `f` is the module's function
			seen_ctx := if captures := f.literal_captures(n) {
				V3CallCtx{
					...ctx
					vars:   visible_in_literal(ctx.vars, captures)
					locals: visible_in_literal(ctx.locals, captures)
				}
			} else {
				ctx
			}
			mut inner := seen_ctx.with_vars(names, recipes)
			inner = V3CallCtx{
				...inner
				mut_vars: mut_vars
			}
			for k in kids {
				p := f.node(k)
				if p.kind == .param {
					if t := f.param_type(p) {
						inner.locals[p.value_text()] = t
					}
				}
			}
			f.walk_list(kids, inner, mut edges, mut seen)
			return ctx
		}
		else {}
	}
	if n.kind == .expr_stmt && kids.len == 1 && f.node(kids[0]).kind == .if_expr {
		// an `if` statement can narrow what follows it (see the if_expr case)
		return f.walk(kids[0], ctx, mut edges, mut seen)
	}
	f.walk_list(kids, ctx, mut edges, mut seen)
	if n.kind == .decl_assign {
		return f.declare(n, kids, ctx)
	}
	return ctx
}

// body_type_refs records the types the body node `n` names as `references` edges from the
// declaration the body is in (ctx.from), each with the lines it is named on: a struct
// literal (`Foo{}`, `&http.Server{}`, `chan Foo{}`, `Foo{...b}`), an array or map literal of
// a written type (`[]Foo{}`, `map[string]Foo{}`), a cast (`Foo(x)`), `as` and `is`, a
// compile-time `$if x is Foo`, `sizeof`, `typeof[T]()` and `__offsetof`, a function literal's parameter and return
// types, the types of a match's branches, the type arguments of a generic call
// (`json.decode[Config](s)`), and a type before a field: `Color.red`, `Foo.new()` and
// `mod.Color.red`, which the parser writes as a field of a name (see the selector case).
// A name is read as type_ref reads a signature's, and its generic arguments and a map's
// key, `Bar[Foo]` and `map[Foo]int`, are types it names too (generic_type_args).
fn (mut f V3File) body_type_refs(n &flat.Node, kids []flat.NodeId, ctx V3CallCtx, mut edges []Edge, mut seen map[string]bool) {
	// a node the parser makes up has no place, `sizeof(T)` in `isreftype(T)`: it is on the
	// line of the last node the walk met that has one, which encloses it. The literal of an
	// anonymous struct, `struct { x Foo }{}`, has a place, but V3 gives it one elsewhere in
	// the file, so it is on its statement's line too.
	anon_literal := n.kind == .struct_init && f.anon.len > 0 && base_name(n.value_text()) in f.anon
	if n.pos.offset > 0 && !anon_literal {
		f.body_line = f.line_of(n.pos.offset)
	}
	line := f.body_line
	match n.kind {
		.struct_init, .map_init, .cast_expr, .as_expr, .is_expr, .sizeof_expr, .typeof_expr,
		.offsetof_expr, .assoc {
			// `$embed_file('x')` is a literal of `embed_file.EmbedFileData` the parser writes
			// (as the implied-imports scan reads it), of a type the file doesn't name;
			// `embed_file.Decoder{}` written in a file is a type it does
			if !(n.value_text() == 'embed_file.EmbedFileData' && n.pos.offset < f.src.len
				&& f.src[n.pos.offset..].starts_with('\$embed_file')) {
				f.add_body_ref(ctx.from, n.value_text(), line, mut edges, mut seen)
			}
		}
		.array_init {
			f.add_body_ref(ctx.from, if n.typ_text() != '' { n.typ_text() } else { n.value_text() },
				line, mut edges, mut seen)
		}
		.comptime_if {
			// `$if v is ?time.Time {` or `$if v !is int {`: the condition is its text, split
			// as comptime_type_is splits it, with the option or reference the type is written
			// with; `!is` names the type too, though it narrows nothing (comptime_type_is
			// reads `is` alone). A kind, `$int` or `$map`, or a longer condition names none.
			parts := n.value_text().trim_space().split(' ')
			if parts.len == 3 && parts[1] in ['is', '!is'] {
				f.add_body_ref(ctx.from, parts[2], line, mut edges, mut seen)
			}
		}
		.fn_literal {
			for k in kids {
				p := f.node(k)
				if p.kind == .param {
					f.add_body_ref(ctx.from, p.typ_text(), f.placed_line(p), mut edges, mut seen)
				}
			}
			if n.typ_text() != 'void' {
				f.add_body_ref(ctx.from, n.typ_text(), line, mut edges, mut seen)
			}
		}
		.match_stmt {
			// a branch's patterns are its first children, as many as its value says
			if kids.len < 2 {
				return
			}
			for b in kids[1..] {
				count := f.node(b).value_text().int()
				bk := f.kids(b)
				for pat in bk[..if count < bk.len { count } else { bk.len }] {
					if pt := f.match_pattern_type(pat) {
						f.add_body_ref(ctx.from, pt, f.placed_line(f.node(pat)), mut edges, mut
							seen)
					}
				}
			}
		}
		.comptime_for {
			// `$for f in Todo.fields`: the type whose members it loops over (a type
			// parameter, `T.fields`, add_body_ref skips)
			if n.typ_text() != '' {
				f.add_body_ref(ctx.from, n.typ_text(), line, mut edges, mut seen)
			}
		}
		.sql_expr {
			// an ORM query, `delete from Todo where ...`, kept as its text: its table's type
			// follows `from`, `into`, `table` or `update`, and is on the line it is written on
			words := n.value_text().fields()
			for i, w in words {
				if w in ['from', 'into', 'table', 'update'] && i + 1 < words.len {
					t := words[i + 1]
					at := f.src.index_after(t, n.pos.offset) or { -1 }
					f.add_body_ref(ctx.from, t, if at > 0 { f.line_of(at) } else { line }, mut
						edges, mut seen)
				}
			}
		}
		.selector {
			// `Color.red`, `Foo.new()` and `mod.Color.red` name a type: V names a variable, a
			// constant, a parameter, a global and a function in lower case, so a capital before
			// `.` is a type, apart from `C.`, `JS.` and `WASM.`, a type parameter (add_body_ref
			// skips it) and a module imported under a capital alias, `import os as Os`.
			// `Foo[int].new()` and `mod.Foo[int].new()` name Foo and its arguments (the
			// inner `mod.Foo` is a selector of its own, read when the walk meets it).
			if kids.len == 1 {
				k := f.node(kids[0])
				if k.kind == .ident {
					if t := f.selector_type(k, n) {
						f.add_body_ref(ctx.from, t, line, mut edges, mut seen)
					}
				} else if k.kind == .index {
					ik := f.kids(kids[0])
					if ik.len > 1 {
						base := f.node(ik[0])
						mut generic := false
						if base.kind == .ident && f.capital_type_name(base.value_text()) {
							f.add_body_ref(ctx.from, base.value_text(), line, mut edges, mut seen)
							generic = true
						} else if base.kind == .selector {
							bk := f.kids(ik[0])
							generic = bk.len == 1 && f.node(bk[0]).kind == .ident
								&& f.selector_type(f.node(bk[0]), base) != none
						}
						if generic {
							for ta in ik[1..] {
								f.add_body_ref(ctx.from, f.type_arg_text(ta), line, mut edges, mut
									seen)
							}
						}
					}
				}
			}
		}
		.call {
			// `decode[Config](s)`: the type arguments of a generic call
			if kids.len > 0 && f.node(kids[0]).kind == .index && f.kids(kids[0]).len > 1 {
				ik := f.kids(kids[0])
				for ta in ik[1..] {
					f.add_body_ref(ctx.from, f.type_arg_text(ta), line, mut edges, mut seen)
				}
			}
		}
		else {}
	}
}

// capital_type_name reports whether `name`, written before a `.`, is a type's: it starts
// with a capital and is not a foreign prefix, `C`, `JS` or `WASM` (`WASM.fd_write()` in
// vlib/builtin/wasm), or a module this file imports under that alias.
fn (f &V3File) capital_type_name(name string) bool {
	return name.len > 0 && name[0].is_capital() && name !in foreign_prefixes
		&& name !in f.imports
}

// selector_type is the type the selector `sel`, written `name.field` with `name` the
// identifier `name_node`, names before its field: `name` itself when it is written as a type
// (capital_type_name), or the module's type `name.Field` when `name` is a module this file
// imports and the field has a capital (a module's function or constant has none, so
// `rand.int()` is no type); none otherwise.
fn (f &V3File) selector_type(name_node &flat.Node, sel &flat.Node) ?string {
	name := name_node.value_text()
	if f.capital_type_name(name) {
		return name
	}
	field := sel.value_text()
	if name in f.imports && field.len > 0 && field[0].is_capital() {
		return '${name}.${field}'
	}
	return none
}

// foreign_prefixes are the names V declares another language's functions and types
// under, `fn C.puts()`, `struct JS.Map`, `fn WASM.proc_exit()`
const foreign_prefixes = ['C', 'JS', 'WASM']

// placed_line is the line of the node `n`, or, for one the parser made up, of the node the
// walk met last that has a place (see body_type_refs).
fn (f &V3File) placed_line(n &flat.Node) int {
	return if n.pos.offset > 0 { f.line_of(n.pos.offset) } else { f.body_line }
}

// type_arg_text is a generic call's type argument as written, `Config`, `json.Any` or
// `[]Foo`; '' for an index that is no type, `fns[i](x)`, which add_body_ref then skips
// as it does any name not written as a type.
fn (f &V3File) type_arg_text(id flat.NodeId) string {
	n := f.node(id)
	match n.kind {
		.ident {
			return n.value_text()
		}
		.selector {
			ks := f.kids(id)
			if ks.len == 1 && f.node(ks[0]).kind == .ident {
				return '${f.node(ks[0]).value_text()}.${n.value_text()}'
			}
		}
		.array_init, .map_init {
			return if n.typ_text() != '' { n.typ_text() } else { n.value_text() }
		}
		.index {
			ks := f.kids(id)
			if ks.len > 0 {
				return f.type_arg_text(ks[0])
			}
		}
		else {}
	}
	return ''
}

// add_body_ref records that `from` names the type written `t` on `line` of its body, as
// add_type_ref does for its signature, and merges a repeat into the edge its first use
// made. A name not written as a type is skipped: one starting with a capital, a primitive,
// or a C or JS type is one (V names a variable, a constant or a module in lower case), so
// `sizeof(x)` and `typeof(x)` of a variable make none, and neither does `x is $map`. A
// struct declared in a function, which V3 names `Tick@local@App_x2e_work`, is no symbol of
// the graph, so a use of it makes none either. A type the signature names already has its
// edge, which keeps no lines. A constant that sizes a fixed array in `t` is recorded first
// (add_size_uses).
fn (f &V3File) add_body_ref(from string, t string, line int, mut edges []Edge, mut seen map[string]bool) {
	f.add_size_uses(from, t, line, mut edges)
	if t == '' || t.starts_with('$') || t.contains('@local@') {
		return
	}
	// `Bar[Foo]{}` and `[]Bar[Foo]{}` name Foo too, on the same line
	for arg in generic_type_args(t) {
		f.add_body_ref(from, arg, line, mut edges, mut seen)
	}
	base := base_name(t)
	if base == '' {
		return
	}
	if f.anon.len > 0 {
		if aid := f.anon[base] {
			// each use, so a second one adds its line to the field types' edges (a field
			// of an anonymous struct can't name the struct itself)
			for k in f.kids(aid) {
				fd := f.node(k)
				if fd.kind == .field_decl {
					f.add_body_ref(from, fd.typ_text(), line, mut edges, mut seen)
				}
			}
			return
		}
	}
	typename := f.type_ref(t)
	if typename == '' || is_generic_param(typename) {
		return
	}
	if !base[0].is_capital() && base !in primitive_types && base !in builtin_type_names
		&& !typename.starts_with('C.') && !typename.starts_with('JS.') {
		return
	}
	if typename in seen {
		// the edge is this declaration's, among the last ones: each declaration walks with a
		// map of its own (extract_fn, extract_globals, a field's and a constant's), whose type
		// names come with a reference edge from it, and a call's key holds a \x00
		for i := edges.len - 1; i >= 0 && edges[i].from == from; i-- {
			e := edges[i]
			if e.kind == .references && e.to == typename {
				if e.lines.len > 0 {
					edges[i] = Edge{
						...e
						lines: add_line(e.lines, line)
					}
				}
				return
			}
		}
		// none found: a name the map holds with no edge of this declaration's gets one, so a
		// change to who fills the map loses no use (another declaration's edge is not this one)
	}
	seen[typename] = true
	edges << Edge{
		from:  from
		to:    typename
		kind:  .references
		file:  f.rel
		lines: [line]
	}
}

// match_branch_ctx is `ctx` in the match branch `branch` on `subject`: a branch with
// one type pattern, `T { ... }`, sees a subject it can name (value_path) as a T; a
// branch of values or `else` keeps its type.
fn (f &V3File) match_branch_ctx(subject flat.NodeId, branch flat.NodeId, ctx V3CallCtx) V3CallCtx {
	path := f.value_path(subject)
	bk := f.kids(branch)
	if path != '' && f.node(branch).value_text() == '1' && bk.len >= 2 {
		if pt := f.match_pattern_type(bk[0]) {
			return ctx.narrowed(path, 't:' + f.type_text(pt))
		}
	}
	// `A, B { ... }`, whose patterns come first, as many as the branch's value says
	count := f.node(branch).value_text().int()
	if path != '' && count >= 2 && bk.len > count {
		mut types := []string{cap: count}
		for pat in bk[..count] {
			pt := f.match_pattern_type(pat) or { return ctx }
			types << f.type_text(pt)
		}
		mut aggregates := ctx.aggregates.clone()
		aggregates[path] = types
		return V3CallCtx{
			...ctx
			aggregates: aggregates
		}
	}
	return ctx
}

// aggregate_field_recipe is the recipe of `x.name` where `x` is matched by a branch of several
// types, or '' when it isn't: the field of each type, which V lets differ, so that it has a type
// only when they agree (see aggregate_field). A method on `x` is no such read: V calls each type's.
fn (f &V3File) aggregate_field_recipe(target flat.NodeId, name string, ctx V3CallCtx) string {
	if ctx.aggregates.len == 0 {
		return ''
	}
	types := ctx.aggregates[f.value_path(target)] or { return '' }
	return 'agf:${name}|${types.join('|')}'
}

// always_leaves reports whether a block never runs past its end: its last statement is a
// `return`, `break`, `continue` or `goto`, or a call of `panic` or `exit`.
fn (f &V3File) always_leaves(block flat.NodeId) bool {
	kids := f.kids(block)
	if kids.len == 0 {
		return false
	}
	last := f.node(kids.last())
	if last.kind in [.return_stmt, .break_stmt, .continue_stmt, .goto_stmt] {
		return true
	}
	if last.kind == .expr_stmt {
		lk := f.kids(kids.last())
		if lk.len == 1 && f.node(lk[0]).kind == .call {
			ck := f.kids(lk[0])
			return ck.len > 0 && f.node(ck[0]).kind == .ident
				&& f.node(ck[0]).value_text() in ['panic', 'exit']
		}
	}
	return false
}

// bound_recipe is the recipe of the value a declaration binds. A call's result also records the
// offset of its callee (`at:`), which finds that call's argument recipes (call_args, in infer.v),
// so a generic callee's result can take the type its arguments have. `f() or { ... }` and `f()!`
// are an or-expression around the call, and `(f())` a paren, whose value is the call's (recipe
// reads both the same way). The step follows the recipe's `c:` start, so it is only for a recipe
// that is nothing but that call: `id(x).tag()` is the result of tag() (whose method a recipe's
// last step names, chained_call_ids), and `mk[T]()` is typed by its written type arguments.
fn (f &V3File) bound_recipe(rhs flat.NodeId, ctx V3CallCtx) string {
	rec := f.recipe(rhs, ctx)
	mut call := rhs
	for f.node(call).kind in [.paren, .or_expr] && f.kids(call).len > 0 {
		call = f.kids(call)[0]
	}
	if !rec.starts_with('c:') || rec.contains(recipe_alt) || rec.contains(recipe_sep)
		|| f.node(call).kind != .call {
		return rec
	}
	callee := f.kids(call)
	if callee.len == 0 {
		return rec
	}
	return rec + recipe_sep + 'at:' + f.node(callee[0]).pos.offset.str()
}

// unbound is `rec` without the `at:` steps of bound_recipe: two results of one callee have one
// type whichever calls made them, unless the callee is generic and their arguments differ.
fn unbound(rec string) string {
	if !rec.contains('at:') {
		return rec
	}
	return rec.split(recipe_sep).filter(!it.starts_with('at:')).join(recipe_sep)
}

// declare returns `ctx` with the variables a `:=` declares. `a := x` has the
// children [a, x], `a, b := x, y` [a, x, b, y], and `a, b := f()` [a, f(), b].
fn (f &V3File) declare(n &flat.Node, kids []flat.NodeId, ctx V3CallCtx) V3CallCtx {
	count := decl_count(n.value_text())
	mut names := []string{}
	mut recipes := []string{}
	if kids.len == 2 * count {
		for i := 0; i < kids.len; i += 2 {
			names << f.node(kids[i]).value_text()
			recipes << f.bound_recipe(kids[i + 1], ctx)
		}
	} else if count > 1 && kids.len == count + 1 {
		mut lhs := [kids[0]]
		lhs << kids[2..]
		// `a, b := if ... { x, y } else { ... }`: each name takes the type of its own value,
		// not the first value's with `#i` after it, so a branch's `c` never types `b`
		// a lock's block can also end in one call with several results, `rlock s { s.pair() }`,
		// which no value of its own types: that is the `#i` of the block's value, below
		elems := if f.node(kids[1]).kind in [.if_expr, .match_stmt, .lock_expr] {
			f.tuple_recipes(kids[1], count, ctx)
		} else {
			[]string{}
		}
		if elems.len > 0 && (f.node(kids[1]).kind != .lock_expr || elems.any(it != '')) {
			for i, k in lhs {
				names << f.node(k).value_text()
				recipes << elems[i]
			}
		} else {
			r := f.recipe(kids[1], ctx)
			for i, k in lhs {
				names << f.node(k).value_text()
				recipes << if r == '' { '' } else { r + recipe_sep + '#${i}' }
			}
		}
	} else {
		return ctx
	}
	mut out := ctx.with_vars(names, recipes)
	if count == 1 && f.node(kids[0]).kind == .ident {
		// a struct literal names its type outright, which resolves without
		// the graph (recv_type)
		if t := f.struct_init_type(kids[1]) {
			mut locals := out.locals.clone()
			locals[names[0]] = f.recv_type(t)
			out = V3CallCtx{
				...out
				locals: locals
			}
		}
	}
	return out
}

// tuple_recipes is the recipe of each value of an `if` or `match` that yields several, as
// `compressed, ext := match n { ... }` does: each value takes the recipe of the first branch
// that types it. A branch's own `:=` names are declared first, so the `c` in `c, '.zst'` is
// typed by the `c := f()` above it. A value no branch types has an empty recipe.
fn (f &V3File) tuple_recipes(id flat.NodeId, count int, ctx V3CallCtx) []string {
	mut out := []string{len: count}
	mut blocks := []flat.NodeId{}
	for k in f.kids(id) {
		if f.node(k).kind in [.block, .match_branch] {
			blocks << k
		}
	}
	for b in blocks {
		bctx, vals := f.branch_values(f.kids(b), ctx)
		if vals.len != count {
			continue
		}
		for i, v in vals {
			if out[i] == '' {
				out[i] = f.recipe(v, bctx)
			}
		}
	}
	return out
}

// branch_values is the context a branch's values are read in, and the values. The names a
// branch declares come first, and its values are the expressions of the block it ends in.
fn (f &V3File) branch_values(body []flat.NodeId, ctx V3CallCtx) (V3CallCtx, []flat.NodeId) {
	if body.len == 0 {
		return ctx, []flat.NodeId{}
	}
	mut bctx := ctx
	for s in body[..body.len - 1] {
		if f.node(s).kind == .decl_assign {
			bctx = f.declare(f.node(s), f.kids(s), bctx)
		}
	}
	last := body.last()
	mut vals := []flat.NodeId{}
	if f.node(last).kind == .block {
		for v in f.kids(last) {
			vals << if f.node(v).kind == .expr_stmt && f.kids(v).len > 0 { f.kids(v)[0] } else { v }
		}
	} else if f.node(last).kind == .expr_stmt && f.kids(last).len > 0 {
		vals << f.kids(last)[0]
	}
	return bctx, vals
}

// decl_count is how many names a `:=` declares, from the node's value. The
// parser leaves it empty for one name and writes the count for several. A
// `shared`, `atomic`, `volatile` or `static` in front of the statement is written
// in front of that: `shared s := x` has the value 'shared', `shared a, b := f()`
// 'shared:2'. Any other value declares none, as before.
fn decl_count(value string) int {
	last := value.all_after_last(':')
	if last == '' || last in ['shared', 'atomic', 'volatile', 'static'] {
		return 1
	}
	for i in 0 .. last.len {
		if !last[i].is_digit() {
			return 0
		}
	}
	return last.int()
}

// type_checks are the `x is T` checks that hold where `cond` is true: the
// check itself, or the checks on both sides of an `&&`.
fn (f &V3File) type_checks(cond flat.NodeId) []TypeCheck {
	if int(cond) < 0 {
		return []TypeCheck{}
	}
	n := f.node(cond)
	kids := f.kids(cond)
	if n.kind == .is_expr && kids.len == 1 && n.value_text() != '' && n.op != .not {
		path := f.value_path(kids[0])
		if path != '' {
			return [TypeCheck{
				name: path
				typ:  n.value_text()
			}]
		}
	}
	if n.kind == .infix && n.op == .logical_and && kids.len == 2 {
		mut out := f.type_checks(kids[0])
		out << f.type_checks(kids[1])
		return out
	}
	if n.kind == .paren && kids.len == 1 {
		return f.type_checks(kids[0])
	}
	return []TypeCheck{}
}

// false_checks are the `x is T` checks that hold where `cond` is false: those of
// `x !is T` (`!(x is T)`), or of both sides of an `||`.
fn (f &V3File) false_checks(cond flat.NodeId) []TypeCheck {
	if int(cond) < 0 {
		return []TypeCheck{}
	}
	n := f.node(cond)
	kids := f.kids(cond)
	if n.kind == .prefix && n.op == .not && kids.len == 1 {
		mut inner := kids[0]
		for f.node(inner).kind == .paren && f.kids(inner).len == 1 {
			inner = f.kids(inner)[0]
		}
		if f.node(inner).kind == .is_expr {
			return f.type_checks(inner)
		}
	}
	if n.kind == .infix && n.op == .logical_or && kids.len == 2 {
		mut out := f.false_checks(kids[0])
		out << f.false_checks(kids[1])
		return out
	}
	if n.kind == .paren && kids.len == 1 {
		return f.false_checks(kids[0])
	}
	return []TypeCheck{}
}

// value_path is the variable or field a type check can narrow, as written: `x`, or
// `x.base_type`; '' for any other expression.
fn (f &V3File) value_path(id flat.NodeId) string {
	n := f.node(id)
	if n.kind == .ident {
		return n.value_text()
	}
	if n.kind == .selector && n.value_text() != '$' {
		kids := f.kids(id)
		if kids.len == 1 {
			base := f.value_path(kids[0])
			if base != '' {
				return base + '.' + n.value_text()
			}
		}
	}
	return ''
}

// struct_init_type is the type of a struct literal written directly, `Foo{}`
// or `&Foo{}`.
fn (f &V3File) struct_init_type(id flat.NodeId) ?string {
	n := f.node(id)
	if n.kind == .struct_init && n.value_text() != '' {
		return n.value_text()
	}
	if n.kind == .prefix {
		kids := f.kids(id)
		if kids.len == 1 && f.node(kids[0]).kind == .struct_init {
			return f.node(kids[0]).value_text()
		}
	}
	return none
}

// plain_callee reports whether a call names the function it calls: `f(...)`,
// `m.f(...)`, or a generic `f[T](...)` whose every type argument is a type. A
// variable called as a function, `g := ...; g()`, or a value called by index,
// `fns['k'](...)`, is not one, since its recipe would name a function `g` or `fns`.
fn (f &V3File) plain_callee(call flat.NodeId, ctx V3CallCtx) bool {
	ks := f.kids(call)
	if ks.len == 0 {
		return false
	}
	c := f.node(ks[0])
	if c.kind == .ident {
		return c.value_text() !in ctx.vars
	}
	if c.kind == .selector {
		return true
	}
	if c.kind != .index {
		return false
	}
	ik := f.kids(ks[0])
	if ik.len < 2 || f.node(ik[0]).kind !in [.ident, .selector] {
		return false
	}
	for ta in ik[1..] {
		if (f.type_arg(ta) or { '' }) == '' {
			return false
		}
	}
	return true
}

// type_arg names a type argument of a generic call (`Config` in
// `json.decode[Config](s)`, `json.Any`) as a recipe step needs it: a primitive
// as it is, anything else qualified with its module. An index that isn't a
// type, `a[i](x)` or `[]T`, has no such name. A generic struct, `AnyStruct[json.Any]`,
// is named by its base and its type arguments.
fn (f &V3File) type_arg(id flat.NodeId) ?string {
	n := f.node(id)
	mut name := ''
	if n.kind == .ident {
		name = n.value_text()
	} else if n.kind == .selector {
		ks := f.kids(id)
		if ks.len != 1 || f.node(ks[0]).kind != .ident {
			return none
		}
		name = '${f.node(ks[0]).value_text()}.${n.value_text()}'
	} else if n.kind == .map_init || n.kind == .array_init {
		// a map or array type written out, `map[string]json.Any`, as the type itself,
		// with its module names as the file's imports give them
		t := if n.typ_text() != '' { n.typ_text() } else { n.value_text() }
		return if t == '' { none } else { f.type_text(t) }
	} else if n.kind == .index {
		// a generic struct written out, `AnyStruct[json.Any]`: its name and its type
		// arguments, each named as above
		ks := f.kids(id)
		if ks.len < 2 {
			return none
		}
		base := f.type_arg(ks[0]) or { return none }
		mut args := []string{}
		for ta in ks[1..] {
			args << f.type_arg(ta) or { return none }
		}
		return '${base}[${args.join(',')}]'
	} else {
		return none
	}
	if name == '' {
		return none
	}
	if name in primitive_types {
		return name
	}
	if !name.all_after_last('.')[0].is_capital() {
		return none
	}
	return f.recv_type(name)
}

// primitive_types are the built-in types, which have no declaration to name.
const primitive_types = ['bool', 'string', 'rune', 'byte', 'voidptr', 'charptr', 'i8', 'i16',
	'i32', 'i64', 'i128', 'u8', 'u16', 'u32', 'u64', 'u128', 'int', 'f32', 'f64', 'usize', 'isize']

// implicit_veb_ctx is the recipe of the `ctx` that V declares for a veb route method, as its
// checker does (insert_implicit_veb_ctx): a method that returns `veb.Result`, on a receiver other
// than `Context`, with no `Context` parameter, has a `mut ctx Context` of its module's own
// `Context`, which shadows a global `ctx`. '' for any other method. V also requires the module to
// declare a `Context`, which one file can't see, and counts a parameter of a type that embeds
// `veb.Context` as a context one, which this doesn't read; either way such a method has no `ctx`.
// A type is read through the file's imports, so `w.Context` after `import veb as w` is veb's.
fn (f &V3File) implicit_veb_ctx(n &flat.Node, recv_typ string, params []flat.NodeId) string {
	ret := n.typ_text()
	if ret != 'veb.Result' && f.type_text(ret) != 'veb.Result' {
		return ''
	}
	if recv_typ.trim_left('&').all_after_last('.') == 'Context' {
		return ''
	}
	for p in params[1..] {
		typ := f.node(p).typ_text().trim_left('&').all_after('mut ').trim_space()
		if typ in ['Context', 'veb.Context'] || f.type_text(typ) == 'veb.Context' {
			return ''
		}
	}
	return 't:' + f.type_text('Context')
}

// recipe says how to find the type of the expression `id` from what the file
// states, as steps that resolve_edges follows through the whole graph (see
// infer.v): a start, `t:<type>` for a type written here (in this file's
// terms, as type_text renders it) or `c:<callee>` for the return type of a
// call, named as record_call names it; then any of `m:<name>` (the return type
// of that method), `f:<name>` (that field's type), `[]` (an element), `k` (a
// map's key, or an array's index), `a` (an array of it) and `#<i>` (that value
// of a multi-value return), joined by recipe_sep. A const or global starts
// it as `g:<name>`, or `g:<module>.<name>` from another module, and is
// followed through its own recipe (Symbol.recipe). It is '' when the type
// can't be worked out this way.
fn (f &V3File) recipe(id flat.NodeId, ctx V3CallCtx) string {
	if int(id) < 0 {
		return ''
	}
	n := f.node(id)
	kids := f.kids(id)
	match n.kind {
		.string_literal, .string_interp {
			return 't:string'
		}
		.int_literal {
			return 't:int'
		}
		.float_literal {
			return 't:f64'
		}
		.bool_literal {
			return 't:bool'
		}
		.char_literal {
			// the parser keeps `c'x'`, a C string, as a char literal whose value starts `c:`. It is a
			// `&u8`: typeof says so on both of V's compilers, and the C they generate calls u8's vstring
			return if n.value_text().starts_with('c:') { 't:&u8' } else { 't:rune' }
		}
		.ident {
			if n.value_text() in ctx.vars {
				return ctx.vars[n.value_text()]
			}
			// not a variable in scope: a const or global of this module
			return 'g:' + n.value_text()
		}
		.paren, .or_expr {
			return if kids.len > 0 { f.recipe(kids[0], ctx) } else { '' }
		}
		.prefix {
			if kids.len == 1 {
				// `...xs` spreads an array into a variadic parameter: the array's recipe, ended by
				// spread_step, which nothing follows (collect_call_sites and arg_result read it)
				if n.op == .none && n.value_text() == '...' {
					r := f.recipe(kids[0], ctx)
					return if r != '' { r + recipe_sep + spread_step } else { '' }
				}
				if n.op in [.amp, .mul, .minus, .bit_not] {
					return f.recipe(kids[0], ctx)
				}
				if n.op == .not {
					return 't:bool'
				}
				if n.op == .arrow {
					// `<-c` receives an element of the channel `c`
					r := f.recipe(kids[0], ctx)
					if r != '' {
						return r + recipe_sep + '[]'
					}
				}
			}
		}
		.fn_literal {
			// `f := fn () T { ... }` holds a function with that result (the `R` step), as a
			// parameter of function type does
			if n.typ_text() != '' {
				return 't:fn () ' + f.type_text(n.typ_text())
			}
		}
		.in_expr, .is_expr, .select_stmt {
			// `x in xs` and `x is T` are bools, and so is `select`: whether a branch ran
			return 't:bool'
		}
		.typeof_expr {
			// `typeof(x)` is the name of x's type, a string
			return 't:string'
		}
		.dump_expr {
			// `dump(x)` prints x and has x's value
			if kids.len == 1 {
				return f.recipe(kids[0], ctx)
			}
		}
		.struct_init, .cast_expr, .as_expr {
			if n.value_text() != '' {
				return 't:' + f.type_text(n.value_text())
			}
		}
		.assoc {
			// `Foo{ ...x, a: 1 }`, or `{ ...x, a: 1 }` with the type of the `x` it copies
			if n.value_text() != '' {
				return 't:' + f.type_text(n.value_text())
			}
			if kids.len > 0 {
				return f.recipe(kids[0], ctx)
			}
		}
		.map_init {
			if n.value_text() != '' {
				return 't:' + f.type_text(n.value_text())
			}
			// `{ ...base, 'a': 1 }` has the type of the map it copies
			if kids.len > 0 && f.node(kids[0]).kind == .prefix && f.node(kids[0]).value_text() == '...' {
				inner := f.kids(kids[0])
				if inner.len == 1 {
					return f.recipe(inner[0], ctx)
				}
			}
			// `{ 'name': 'Joe' }` with no type written: its keys and values
			// are literals of one kind each
			if t := literal_map_type(f, kids) {
				return 't:' + t
			}
			// with a value that names no type (a variable, an empty array), the key's
			// type and the first value's that has one are the map's: V gives every entry
			// the same types
			if r := map_entries_recipe(f, kids, ctx) {
				return r
			}
			// entries that state no type, `{ key: 1 }`: it is still a map, builtin's, whose
			// methods don't depend on the key and value types
			if kids.len > 0 {
				return 't:map'
			}
		}
		.comptime_if {
			// `$if c { a } $else { b }` as a value, as vlib/builtin's max_int is: V keeps
			// one branch, so the value has the type of both when they agree. When they
			// don't, a branch that only an option on the command line selects
			// (`$if cross ? { portable_max_int() }`) is not the default build's, so the
			// value is the rest's; else none
			// each branch's recipe is worked out once: an `$else $if` chain nests, and
			// working the `$else` out again would double the work at every level
			brs := kids.map(f.recipe(it, ctx))
			if brs.len > 0 && brs.all(it != '' && it == brs[0]) {
				return brs[0]
			}
			// results of one callee from two calls (`a := f()`, `b := f()`) agree too (unbound)
			plain := brs.map(unbound(it))
			if plain.len > 0 && plain.all(it != '' && it == plain[0]) {
				return plain[0]
			}
			if brs.len == 2 && !default_term(f.build_cond(n)) {
				return brs[1]
			}
			return ''
		}
		.block {
			// `unsafe { x }`: the value of its last expression
			return f.last_value(id, ctx)
		}
		.postfix {
			// `[a, b]!`, a fixed-size array literal, has the type of the literal
			if kids.len > 0 && f.node(kids[0]).kind == .array_literal {
				return f.recipe(kids[0], ctx)
			}
		}
		.array_init {
			t := if n.typ_text() != '' { n.typ_text() } else { n.value_text() }
			if t != '' {
				return 't:' + f.type_text(t)
			}
		}
		.sql_expr {
			// `sql db { select from T }!` has the type the ORM transform gives the block:
			// `![]T` for a select, `!int` for a write or a count, `!orm.AggregateValue`
			// for an aggregate. The parser writes it as `typ`; `!void` has no value.
			if n.typ_text().len > 1 && n.typ_text().starts_with('!') && n.typ_text() != '!void' {
				return 't:' + f.type_text(n.typ_text()[1..])
			}
		}
		.spawn_expr {
			// `spawn f(...)` is a thread of f's result, which its `wait()` gives back
			// (the `th` step of follow_steps); a callee that isn't a plain `c:` one stays
			// a bare thread
			if kids.len == 1 && f.node(kids[0]).kind == .call && f.plain_callee(kids[0], ctx) {
				steps := f.recipe(kids[0], ctx).split(recipe_sep)
				if steps[0].starts_with('c:') && steps[1..].all(it.starts_with('p:')) {
					return steps.join(recipe_sep) + recipe_sep + 'th'
				}
			}
			return 't:thread'
		}
		.array_literal {
			if kids.len > 0 {
				r := f.recipe(kids[0], ctx)
				if r != '' {
					return r + recipe_sep + 'a'
				}
			}
		}
		.index {
			if kids.len > 0 {
				r := f.recipe(kids[0], ctx)
				if r == '' {
					return r
				}
				if n.value_text() == 'range' {
					// a slice has the type of what it slices, or a fixed array's elements
					return r + recipe_sep + 'sl'
				}
				return r + recipe_sep + '[]'
			}
		}
		.selector {
			// a field a type check narrowed, `x.base_type` in `if x.base_type is Alias { ... }`
			if n.value_text() != '$' && ctx.vars.len > 0 {
				path := f.value_path(id)
				if path != '' && path in ctx.vars {
					return ctx.vars[path]
				}
			}
			if n.value_text() == '$' && kids.len == 2 {
				// `x.$(field.name)` is the field an enclosing `$if field.name == 'x'` names, of
				// x's type, or else has the type an enclosing `$if` fixes its field to
				step := f.comptime_name_step(id, ctx)
				if step != '' {
					base := f.recipe(kids[0], ctx)
					return if base == '' { '' } else { base + recipe_sep + step }
				}
				pinned := f.comptime_field_pin(id, ctx)
				if pinned != '' {
					return pinned
				}
				// otherwise it is any field the loop reaches: `fa:` with the narrowings and the
				// loop's type, `L:Data`, which field_any_ids holds x's type to, since x of
				// another type has fields the loop never names
				narrowings, loop := f.field_any_step(id, ctx)
				if loop != '' {
					base := f.recipe(kids[0], ctx)
					if base != '' {
						return base + recipe_sep + 'fa:' + add_kind(narrowings, 'L:' + loop)
					}
				}
				return ''
			}
			if n.value_text() in ['len', 'cap'] {
				return 't:int'
			}
			if kids.len == 1 {
				t := f.node(kids[0])
				if t.kind == .typeof_expr {
					// the fields of `typeof(x)`: its name, index and indirections
					match n.value_text() {
						'name' { return 't:string' }
						'idx' { return 't:int' }
						'indirections' { return 't:u8' }
						else { return '' }
					}
				}
				if t.kind == .ident && t.value_text() in ctx.tparams && t.value_text() !in ctx.vars {
					// the fields of a type parameter, `T.name`, as V's checker types them: its name,
					// its type's index and indirections
					match n.value_text() {
						'name' { return 't:string' }
						'typ', 'unaliased_typ', 'idx' { return 't:int' }
						'indirections' { return 't:u8' }
						else { return '' }
					}
				}
				if t.kind == .ident && t.value_text() in ['C', 'JS'] {
					return ''
				}
				if t.kind == .ident && t.value_text() in f.imports && t.value_text() !in ctx.vars {
					// another module's const or global, `os.args`
					return 'g:' + f.imports[t.value_text()] + '.' + n.value_text()
				}
				agg := f.aggregate_field_recipe(kids[0], n.value_text(), ctx)
				if agg != '' {
					return agg
				}
				r := f.recipe(kids[0], ctx)
				if r != '' {
					return r + recipe_sep + 'f:' + n.value_text()
				}
			}
		}
		.call {
			if kids.len == 0 {
				return ''
			}
			// `fn () string { ... }()`, which is also what the parser lowers `$tmpl(...)` to in
			// an expression, has the literal's written result
			if f.node(kids[0]).kind == .fn_literal {
				ret := f.node(kids[0]).typ_text()
				return if ret == '' { '' } else { 't:' + f.type_text(ret) }
			}
			name, is_method, target := f.callee(kids[0], ctx)
			if name == '' {
				return ''
			}
			if !is_method {
			// `JS.Array.prototype.constructor()` builds a `JS.Array`: the bindings declare no symbol
			// to read that from (extract_fn), and each of them returns its own type
			if name.starts_with('JS.') && name.ends_with(js_constructor) {
				return 't:' + name[..name.len - js_constructor.len]
			}
			// a call of a function value (a parameter of function type) has its return type
			if t := ctx.locals[name] {
				if t.starts_with('fn') {
					return 't:' + t + recipe_sep + 'R'
				}
			}
			// and so does one of a variable holding a function literal (see fn_literal)
			if v := ctx.vars[name] {
				if v.starts_with('t:fn ') {
					return v + recipe_sep + 'R'
				}
				// any other local of the name is what this calls (value_call), `f := mk`, and no
				// function, constant or type elsewhere says what it returns: its own value does
				return if v == '' { '' } else { v + recipe_sep + 'R' }
			}
				mut rec := 'c:' + name
				// `f[Config](x)`: the type arguments, `p:` steps in order,
				// that follow_steps substitutes into the return type
				if f.node(kids[0]).kind == .index {
					ik := f.kids(kids[0])
					if ik.len > 1 {
						// an argument that can't be named (`&T`, `[]T`) keeps its
						// place as an empty step, so the others still line up
						for ta in ik[1..] {
							arg := f.type_arg(ta) or { '' }
							rec += recipe_sep + 'p:' + arg
						}
					}
				}
				return rec
			}
			// `x.$method()` under `$if method.return_type is T` returns a T
			if f.is_dollar_selector(kids[0]) {
				ret := f.comptime_ret_pin(kids[0], ctx)
				if ret != '' {
					return ret
				}
			}
			r := f.recipe(target, ctx)
			if r != '' {
				mut rec := r + recipe_sep + 'm:' + name
				// `x.reflect[User]()`: the type arguments, `p:` steps in order, that
				// follow_steps substitutes for the method's own type parameters
				if f.node(kids[0]).kind == .index {
					ik := f.kids(kids[0])
					if ik.len > 1 {
						for ta in ik[1..] {
							arg := f.type_arg(ta) or { '' }
							rec += recipe_sep + 'p:' + arg
						}
					}
				}
				// `xs.map(fn (x T) R { ... })`: the closure's written return type, R,
				// is the element type of the array it makes
				if name == 'map' && kids.len == 2 && f.node(kids[1]).kind == .fn_literal
					&& f.node(kids[1]).typ_text() != '' {
					rec += recipe_sep + 'mapto:' + f.type_text(f.node(kids[1]).typ_text())
				}
				// `xs.map(it.trim_left(' '))`: the result of the method called on one element
				if name == 'map' && kids.len == 2 && f.it_method(kids[1]) != '' {
					rec += recipe_sep + 'mapit:' + f.it_method(kids[1])
				}
				// `xs.map(it.name.first)`: the array of that field of each element
				if name == 'map' && kids.len == 2 && f.it_fields(kids[1]) != '' {
					rec += recipe_sep + 'mapf:' + f.it_fields(kids[1])
				}
				return rec
			}
		}
		.if_expr {
			// a branch that names no type (an interpolated string, say) is passed over: V
			// gives the expression the type its branches share, so the first branch that
			// has one gives it. A branch sees what its condition narrows, as the walk does:
			// `if x is Alias { x.base_type } else { x }`
			if kids.len >= 2 && f.node(kids[0]).kind != .decl_assign {
				r := f.last_value(kids[1], ctx.narrowed_by(f.type_checks(kids[0])))
				if r != '' {
					return r
				}
				otherwise := ctx.narrowed_by(f.false_checks(kids[0]))
				for k in kids[2..] {
					kind := f.node(k).kind
					e := if kind == .block {
						f.last_value(k, otherwise)
					} else if kind == .if_expr {
						f.recipe(k, otherwise)
					} else {
						''
					}
					if e != '' {
						return e
					}
				}
				return ''
			}
			// `if x := opt { x } else { ... }`: the first branch sees `x`, as the walk declares it,
			// and the rest see the error as `err`
			if kids.len >= 2 && f.node(kids[0]).kind == .decl_assign {
				r := f.last_value(kids[1], f.declare(f.node(kids[0]), f.kids(kids[0]), ctx))
				if r != '' {
					return r
				}
				failed := ctx.with_vars(['err'], ['t:IError'])
				for k in kids[2..] {
					kind := f.node(k).kind
					e := if kind == .block {
						f.last_value(k, failed)
					} else if kind == .if_expr {
						f.recipe(k, failed)
					} else {
						''
					}
					if e != '' {
						return e
					}
				}
				return ''
			}
			for k in kids {
				if f.node(k).kind == .block {
					r := f.last_value(k, ctx)
					if r != '' {
						return r
					}
				}
			}
		}
		.lock_expr {
			// `rlock s { s.items[i] }` has the value of its block
			if kids.len > 0 && f.node(kids.last()).kind == .block {
				return f.last_value(kids.last(), ctx)
			}
		}
		.match_stmt {
			for k in kids {
				if f.node(k).kind == .match_branch {
					r := f.last_value(k, f.match_branch_ctx(kids[0], k, ctx))
					if r != '' {
						return r
					}
				}
			}
		}
		.infix {
			// a comparison, a logical operator, or a membership or type test (`x in xs`,
			// `x is T`) is a bool, so a method on it (`('a' in xs).str()`) has that type
			if n.op in [.eq, .ne, .lt, .gt, .le, .ge, .logical_and, .logical_or] {
				return 't:bool'
			}
			if n.op in [.plus, .minus, .mul, .div, .mod, .amp, .pipe, .xor, .left_shift, .right_shift]
				&& kids.len > 0 {
				return f.recipe(kids[0], ctx)
			}
			// `x >>> n` is the unsigned type of x, as wide as x (the `us` step, which
			// leaves an untyped literal, `int`, unnamed)
			if n.op == .right_shift_unsigned && kids.len > 0 {
				r := f.recipe(kids[0], ctx)
				if r != '' {
					return r + recipe_sep + 'us'
				}
			}
		}
		else {}
	}
	return ''
}

// it_method is the name of the method a call makes on `it`, as in `it.trim_left(' ')`, or ''
// for any other call
fn (f &V3File) it_method(id flat.NodeId) string {
	if f.node(id).kind != .call {
		return ''
	}
	ks := f.kids(id)
	if ks.len == 0 || f.node(ks[0]).kind != .selector {
		return ''
	}
	cs := f.kids(ks[0])
	if cs.len != 1 || f.node(cs[0]).kind != .ident || f.node(cs[0]).value_text() != 'it' {
		return ''
	}
	return f.node(ks[0]).value_text()
}

// it_fields is the fields `it.name.first` reads off `it`, `name.first`, or '' for any other
// expression.
fn (f &V3File) it_fields(id flat.NodeId) string {
	n := f.node(id)
	ks := f.kids(id)
	if n.kind != .selector || ks.len != 1 || n.value_text() == '$' {
		return ''
	}
	base := f.node(ks[0])
	if base.kind == .ident {
		return if base.value_text() == 'it' { n.value_text() } else { '' }
	}
	inner := f.it_fields(ks[0])
	return if inner == '' { '' } else { inner + '.' + n.value_text() }
}

// match_pattern_type is the type a `match` branch's pattern names, which a subject
// of a sum type takes in that branch: a type name, a primitive (`i64`), a module's
// type (`toml.Doc`) or an array type (`[]int`). none for a value.
fn (f &V3File) match_pattern_type(pat flat.NodeId) ?string {
	n := f.node(pat)
	kids := f.kids(pat)
	match n.kind {
		.ident {
			// the parser writes a `map[K]V` pattern as an ident with that text
			if n.value_text() in primitive_types || (n.value_text().len > 0 && n.value_text()[0].is_capital())
				|| n.value_text().starts_with('map[') {
				return n.value_text()
			}
		}
		.selector {
			if kids.len == 1 && f.node(kids[0]).kind == .ident && f.node(kids[0]).value_text() in f.imports
				&& n.value_text().len > 0 && n.value_text()[0].is_capital() {
				return '${f.node(kids[0]).value_text()}.${n.value_text()}'
			}
		}
		.array_init {
			if kids.len == 0 && n.typ_text().starts_with('[') {
				return n.typ_text()
			}
		}
		else {}
	}
	return none
}

// last_value is the recipe of the value a block or match branch ends with.
// literal_map_type is the type of a map literal written without one, when
// its keys are all one type and so are its values: `map[string]string` for
// `{ 'name': 'Joe' }`, `map[string]map[string]int` for a nested literal.
fn literal_map_type(f &V3File, kids []flat.NodeId) ?string {
	if kids.len == 0 || kids.len % 2 != 0 {
		return none
	}
	mut key := ''
	mut val := ''
	for i := 0; i < kids.len; i += 2 {
		k := f.literal_type(kids[i])
		v := f.literal_type(kids[i + 1])
		// a `.dog` shorthand (an enum_val) has the type the other entries have, which V
		// requires them to share; any other entry must state its type
		if (k == '' && f.node(kids[i]).kind != .enum_val)
			|| (v == '' && f.node(kids[i + 1]).kind != .enum_val) {
			return none
		}
		if (key != '' && k != '' && k != key) || (val != '' && v != '' && v != val) {
			return none
		}
		if k != '' {
			key = k
		}
		if v != '' {
			val = v
		}
	}
	if key == '' || val == '' {
		return none
	}
	return 'map[${key}]${val}'
}

// range_recipe is the element type of `a .. b` in a for loop: the type of the
// first bound that states one. An untyped number takes the other bound's type, so
// `u8(0) .. 255` is u8 and `0 .. n` is n's type; int when neither bound says.
fn range_recipe(f &V3File, range_id flat.NodeId, ctx V3CallCtx) string {
	for b in f.kids(range_id) {
		if f.node(b).kind == .int_literal {
			continue
		}
		r := f.recipe(b, ctx)
		if r != '' {
			return r
		}
	}
	return 't:int'
}

// map_entries_recipe is the recipe of a map literal that no entry-by-entry literal
// type gives: the type of its first key that states one, and the type of its first
// value that has a recipe or states one, the key and value of a map V types from
// its entries.
fn map_entries_recipe(f &V3File, kids []flat.NodeId, ctx V3CallCtx) ?string {
	if kids.len < 2 || kids.len % 2 != 0 {
		return none
	}
	mut key := ''
	for i := 0; i < kids.len; i += 2 {
		if k := stated_literal_type(f, kids[i]) {
			key = k
			break
		}
	}
	if key == '' {
		return none
	}
	// a nested literal that states no types says least, so another entry's type comes first
	mut bare_map := false
	for i := 1; i < kids.len; i += 2 {
		r := f.recipe(kids[i], ctx)
		if r == 't:map' {
			bare_map = true
		} else if r != '' {
			return r + recipe_sep + 'mapof:' + key
		}
	}
	if bare_map {
		return 't:map' + recipe_sep + 'mapof:' + key
	}
	for i := 1; i < kids.len; i += 2 {
		if v := stated_literal_type(f, kids[i]) {
			return 't:' + v + recipe_sep + 'mapof:' + key
		}
	}
	return none
}

// stated_literal_type is literal_type of an entry whose text states its type, but
// not of a number: an untyped number takes the type of the entries beside it, so
// it names none.
fn stated_literal_type(f &V3File, id flat.NodeId) ?string {
	if f.node(id).kind in [.int_literal, .float_literal, .prefix] {
		return none
	}
	t := f.literal_type(id)
	if t == '' {
		return none
	}
	return t
}

// literal_type is the type of an expression whose text states it: a literal,
// a cast or a struct or map written with its type, a nested untyped literal
// map or array, a type conversion `Any(1)` or `json.Any(1)`, and a shift or
// arithmetic of one of these. '' when the text doesn't say (a variable, a
// call of a function, an enum value).
fn (f &V3File) literal_type(id flat.NodeId) string {
	if int(id) < 0 {
		return ''
	}
	n := f.node(id)
	kids := f.kids(id)
	match n.kind {
		.string_literal, .string_interp {
			return 'string'
		}
		.int_literal {
			return 'int'
		}
		.bool_literal {
			return 'bool'
		}
		.float_literal {
			return 'f64'
		}
		.char_literal {
			return if n.value_text().starts_with('c:') { '&u8' } else { 'rune' }
		}
		.selector {
			// `Animal.cat`, a member of an enum, has the enum's type: the name before a
			// member is capitalized, which is a type's
			if kids.len == 1 && f.node(kids[0]).kind == .ident && f.node(kids[0]).value_text().len > 0
				&& f.node(kids[0]).value_text()[0].is_capital() && n.value_text().len > 0 && !n.value_text()[0].is_capital() {
				return f.type_text(f.node(kids[0]).value_text())
			}
		}
		.prefix {
			// `-1` and `+1.5` have the type of their number
			if kids.len == 1 && n.op in [.minus, .plus] {
				return f.literal_type(kids[0])
			}
		}
		.cast_expr, .struct_init {
			if n.value_text() != '' {
				return f.type_text(n.value_text())
			}
		}
		.map_init {
			if n.value_text() != '' {
				return f.type_text(n.value_text())
			}
			if t := literal_map_type(f, kids) {
				return t
			}
		}
		.array_literal {
			if kids.len > 0 {
				e := f.literal_type(kids[0])
				if e != '' {
					return '[]' + e
				}
			}
		}
		.call {
			// `Any(1)`, `json.Any(1)`: a capitalized callee is a type, not a function
			if kids.len > 0 {
				c := f.node(kids[0])
				if c.kind == .ident && c.value_text() != '' && (c.value_text() in primitive_types || c.value_text()[0].is_capital()) {
					return f.type_text(c.value_text())
				}
				if c.kind == .selector && c.value_text().len > 0 && c.value_text()[0].is_capital() {
					ck := f.kids(kids[0])
					if ck.len == 1 && f.node(ck[0]).kind == .ident {
						return f.type_text('${f.node(ck[0]).value_text()}.${c.value_text()}')
					}
				}
			}
		}
		.infix {
			if n.op in [.plus, .minus, .mul, .div, .mod, .amp, .pipe, .xor, .left_shift, .right_shift]
				&& kids.len > 0 {
				return f.literal_type(kids[0])
			}
		}
		.paren {
			if kids.len > 0 {
				return f.literal_type(kids[0])
			}
		}
		else {}
	}
	return ''
}

fn (f &V3File) last_value(id flat.NodeId, ctx V3CallCtx) string {
	kids := f.kids(id)
	if kids.len == 0 {
		return ''
	}
	last := f.node(kids.last())
	lk := f.kids(kids.last())
	if last.kind == .expr_stmt && lk.len > 0 {
		// the block's own `:=` names type its value, `parts := s.split('/'); parts[0]`
		mut bctx := ctx
		for k in kids[..kids.len - 1] {
			if f.node(k).kind == .decl_assign {
				bctx = f.declare(f.node(k), f.kids(k), bctx)
			}
		}
		return f.recipe(lk[0], bctx)
	}
	return ''
}

// callee names the function a call refers to: a plain `foo()`, a
// module-qualified `os.join_path()` named by the module's path (`json.decode`
// -> `x.json2.decode`), a static `Box.new()` as `Box__static__new`, or a
// method `x.foo()` as `foo`, with the receiver expression `x`.
fn (f &V3File) callee(callee_id flat.NodeId, ctx V3CallCtx) (string, bool, flat.NodeId) {
	mut cid := callee_id
	// a generic call, `f[int](x)`, or a call of a function an array or map holds,
	// `h.list[i](x)`, named by what is indexed. One level only: a deeper index on a
	// receiver the walk can't type would reach name matching as a method call
	if f.node(cid).kind == .index {
		ks := f.kids(cid)
		if ks.len == 0 {
			return '', false, flat.NodeId(-1)
		}
		cid = ks[0]
	}
	c := f.node(cid)
	if c.kind == .ident {
		mut name := c.value_text().trim_left('@')
		if mod := f.selected[name] {
			name = '${mod}.${name}'
		}
		return name, false, flat.NodeId(-1)
	}
	if c.kind != .selector {
		return '', false, flat.NodeId(-1)
	}
	ks := f.kids(cid)
	if ks.len == 0 {
		return '', false, flat.NodeId(-1)
	}
	target := f.node(ks[0])
	if target.kind == .selector && c.value_text().len > 0 && target.value_text().len > 0
		&& target.value_text()[0].is_capital() {
		// a static method through its module, `flat.FlatAst.new()`
		tk := f.kids(ks[0])
		if tk.len > 0 && f.node(tk[0]).kind == .ident {
			if mod := f.imports[f.node(tk[0]).value_text()] {
				return '${mod}.${target.value_text()}__static__${c.value_text()}', false, flat.NodeId(-1)
			}
		}
	}
	if target.kind == .ident && (target.value_text() in ['C', 'JS'] || target.value_text() in f.imports)
		&& target.value_text() !in ctx.vars {
		mod := f.imports[target.value_text()] or { target.value_text() }
		return '${mod}.${c.value_text()}', false, flat.NodeId(-1)
	}
	// a function of the module the file is in, called through the module's own name
	// (`semver.from(s)` inside `module semver`): not a method on a global of that name,
	// unless a local or a variable of the same name shadows it
	if target.kind == .ident && target.value_text().len > 0 && target.value_text() == f.mod_id.all_after_last('.')
		&& target.value_text() !in ctx.vars && target.value_text() !in ctx.locals {
		return '${f.mod_id}.${c.value_text()}', false, flat.NodeId(-1)
	}
	if target.kind == .ident && target.value_text().len > 0 && target.value_text()[0].is_capital()
		&& target.value_text() !in ctx.locals {
		// a type a selective import names, `import mod { Box }` then `Box.make()`, is the
		// module's, as a function's is above
		if mod := f.selected[target.value_text()] {
			return '${mod}.${target.value_text()}__static__${c.value_text()}', false, flat.NodeId(-1)
		}
		return '${target.value_text()}__static__${c.value_text()}', false, flat.NodeId(-1)
	}
	// a static member of a JS binding, `JS.Promise.race(p)` or `JS.Array.prototype.constructor()`,
	// is a call into the JS host as `JS.parseInt` is, so its full path is its name
	if js := f.js_path(ks[0]) {
		return '${js}.${c.value_text()}', false, flat.NodeId(-1)
	}
	return c.value_text(), true, ks[0]
}

// js_path is the dotted path of a selector chain that starts at the `JS` binding:
// `JS.Array.prototype` for the target of `JS.Array.prototype.constructor()`. none for any
// other chain.
fn (f &V3File) js_path(id flat.NodeId) ?string {
	n := f.node(id)
	if n.kind == .ident {
		if n.value_text() == 'JS' {
			return 'JS'
		}
		return none
	}
	ks := f.kids(id)
	if n.kind != .selector || ks.len == 0 {
		return none
	}
	root := f.js_path(ks[0]) or { return none }
	return '${root}.${n.value_text()}'
}

// receiver_of is the receiver `id` of a method call or a field use: its type when the code
// writes it (Edge.recv_type), and otherwise the recipe for working it out (Edge.recv_recipe),
// which for a narrowed variable also carries its declared type (see narrowed).
fn (f &V3File) receiver_of(id flat.NodeId, ctx V3CallCtx) (string, string) {
	target := f.node(id)
	mut rt := ''
	if target.kind == .ident {
		if ctx.recv_name != '' && target.value_text() == ctx.recv_name {
			rt = ctx.recv_type
		} else if t := ctx.locals[target.value_text()] {
			rt = t
		}
	} else if target.kind == .struct_init && target.value_text() != '' {
		rt = f.recv_type(target.value_text())
	}
	if rt != '' {
		return rt, ''
	}
	mut recipe := f.recipe(id, ctx)
	if target.kind == .ident && target.value_text() in ctx.fallbacks && recipe != '' {
		recipe += recipe_alt + ctx.fallbacks[target.value_text()]
	}
	return '', recipe
}

// site_build is the builds that compile what is walked under this context (Edge.build).
fn (ctx V3CallCtx) site_build() string {
	mut build := ''
	for c in ctx.builds {
		build = join_build(build, c)
	}
	return build
}

// record_call adds one `calls` edge per distinct callee in a body (see
// callee). A method call carries its receiver's type when the code writes it
// (recv_type), and otherwise the recipe for working it out (recv_recipe), so
// `a.len()` and `b.len()` on different types are separate edges. The edge itself is
// made by add_call_edge, which record_lowered shares for the call a slice makes.
fn (mut f V3File) record_call(callee_id flat.NodeId, args []flat.NodeId, ctx V3CallCtx, mut edges []Edge, mut seen map[string]bool) {
	name, is_method, target_id := f.callee(callee_id, ctx)
	mut rt := ''
	mut recipe := ''
	if is_method {
		rt, recipe = f.receiver_of(target_id, ctx)
	}
	if name == '' || name.starts_with('$') || name.starts_with('__v_') || name.starts_with('__v3_')
		|| name == '__addr' {
		// `$`, `__v_` and `__v3_` names are compile-time forms and V3's own stand-ins, and
		// `__addr` is a compiler intrinsic that V lowers: V keeps no call of any of them
		return
	}
	// `f()` where `f` is a variable or parameter calls a function value
	value_call := !is_method && name in ctx.vars
	// a call keeps its argument recipes, one site at a time, since a generic callee's type
	// parameters come from every call site, a method's own (`encode[T](val T)`) as a free
	// function's; a repeat call merges into the edge its first call made. Each site starts with
	// `at:` and the offset of its callee, so a bound result can find the site of its own call
	site := 'at:${f.node(callee_id).pos.offset}' + arg_site_end + f.type_arg_site(callee_id) +
		f.arg_site(args, ctx)
	f.add_call_edge(name, is_method, rt, recipe, value_call, site, f.node(callee_id).pos.offset,
		ctx, mut edges, mut seen)
}

// lowered_slice is the name of the call that slice syntax, `a[1..]`, makes. V lowers the
// slice to `array.slice`, or to `string.substr` for a string, and the walk cannot tell the
// two apart, so resolve_edges names the method from the receiver's type (Infer.lowered_slice)
// and drops the edge when it has none. The name is never an id of the graph.
const lowered_slice = '__slice'

// record_lowered records the call that the slice `slice_id` makes on `recv_id`, the value it
// slices, as a method call of `lowered_slice`. It is one edge per receiver, as a written call's
// is (see add_call_edge).
fn (mut f V3File) record_lowered(recv_id flat.NodeId, slice_id flat.NodeId, ctx V3CallCtx, mut edges []Edge, mut seen map[string]bool) {
	rt, recipe := f.receiver_of(recv_id, ctx)
	offset := f.node(slice_id).pos.offset
	f.add_call_edge(lowered_slice, true, rt, recipe, false, 'at:${offset}' + arg_site_end,
		offset, ctx, mut edges, mut seen)
}

// add_call_edge adds the call of `name` at `offset`, made from `ctx`, as an edge from the
// enclosing declaration, or a site of the edge that an earlier call of the same name, receiver
// and guards made. `site` is the call's own entry in the edge's arg_sites.
fn (mut f V3File) add_call_edge(name string, is_method bool, rt string, recipe string, value_call bool, site string, offset i32, ctx V3CallCtx, mut edges []Edge, mut seen map[string]bool) {
	// a method call keeps the comptime conditions it is under (see guarded), so calls
	// under different ones are different edges; so does a static call on a type parameter,
	// `T.parse()`, which reaches each instance's static (see expand_edges)
	guards := if is_method || (name.contains('__static__')
		&& name.all_before('__static__') in ctx.tparams) {
		ctx.guards.join(recipe_sep)
	} else {
		''
	}
	key := '${name}\x00${rt}\x00${recipe}\x00${value_call}\x00${guards}'
	build := ctx.site_build()
	line := f.line_of(offset)
	if key in seen {
		add_call_site(mut edges, ctx.from, name, rt, recipe, value_call, guards, site, line, build)
		return
	}
	seen[key] = true
	edges << Edge{
		from:        ctx.from
		to:          name
		kind:        .calls
		is_method:   is_method
		recv_type:   rt
		recv_recipe: recipe
		file:        ctx.file
		provenance:  if value_call { EdgeProvenance.undeclared } else { .extracted }
		arg_sites:   site + arg_site_end
		guards:      guards
		lines:       [line]
		build:       build
	}
}

// arg_site_end ends each call site's argument recipes in an edge's arg_sites.
const arg_site_end = '\x08'

// spread_step ends the recipe of a spread argument, `...xs`: the values of a variadic parameter
// taken from the array xs. follow_steps knows no such step, so only the readers of call
// arguments that strip it, collect_call_sites and arg_result, read such a recipe.
const spread_step = '...'

// arg_site is the recipes of a call's arguments, joined by \x0b. One with no
// recipe is ''.
fn (mut f V3File) arg_site(args []flat.NodeId, ctx V3CallCtx) string {
	mut parts := []string{}
	for a in args {
		parts << f.recipe(a, ctx)
	}
	return parts.join('\x0b')
}

// type_arg_site is the explicit type arguments of a generic call, `decode_gzip[Context]()`:
// a site of its own, `ta:` and the names joined by \x0b, ended by arg_site_end, before the
// argument recipes. '' when the call names none, or none that can be named.
fn (f &V3File) type_arg_site(callee_id flat.NodeId) string {
	if f.node(callee_id).kind != .index {
		return ''
	}
	ks := f.kids(callee_id)
	if ks.len < 2 {
		return ''
	}
	mut names := []string{}
	for ta in ks[1..] {
		names << f.type_arg(ta) or { '' }
	}
	if names.all(it == '') {
		return ''
	}
	return 'ta:' + names.join('\x0b') + arg_site_end
}

// add_call_site records one more call site of a call that an edge from `from` in this
// body already records: its line, the build that compiles it, and its argument recipes.
// The edge is the one record_call's key names, so a call of a value (`value_call`, the
// local `f` in `f()`) joins only a value call's edge, and a call of the function `f`
// only the function's, though both have the name `f`.
fn add_call_site(mut edges []Edge, from string, to string, recv_type string, recipe string, value_call bool, guards string, site string, line int, build string) {
	for i := edges.len - 1; i >= 0 && edges[i].from == from; i-- {
		e := edges[i]
		if e.to == to && e.kind == .calls && e.recv_type == recv_type
			&& e.recv_recipe == recipe && (e.provenance == .undeclared) == value_call
			&& e.guards == guards {
			edges[i] = Edge{
				...e
				arg_sites: e.arg_sites + site + arg_site_end
				lines:     add_line(e.lines, line)
				build:     either_build(e.build, build)
			}
			return
		}
	}
}

// add_line is `lines`, in order and without repeats, with `line` in it.
fn add_line(lines []int, line int) []int {
	if line <= 0 || line in lines {
		return lines
	}
	mut out := lines.clone()
	out << line
	out.sort()
	return out
}

// merge_lines is the lines of `a` and `b`, in order and without repeats.
fn merge_lines(a []int, b []int) []int {
	mut out := a.clone()
	for l in b {
		out = add_line(out, l)
	}
	return out
}
