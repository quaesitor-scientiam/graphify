module graphify

import os

// Helpers of the extractor (backend_v.v) that don't need V's parser: ids,
// doc comments, type references, the source rewrites done before parsing and
// import resolution.

// module_id builds a module id from `rel`, the graph-root-relative path of the
// file, instead of from V's `file.mod.name`. V qualifies that name by the
// file's path relative to the parent of the *process working directory*, so the
// same file yields a different name depending on where graphify was invoked
// from: `ci/common/runner.v` parses as `vlang.ci.common` from inside the vlang
// repo, `repo.vlang.ci.common` one level up, and a bare `common` from /tmp.
// That made every id -- and so every edge endpoint -- depend on the caller's
// cwd, which is why two machines extracting the same commit produced graphs
// that could not be compared. `rel` is derived from the extraction root, which
// is recorded in manifest.json, so it is stable across machines and callers.
//
// The directory is used as the whole identity, not just as a prefix on the
// declared name: V allows one module per directory, so the path already
// identifies it uniquely (`vlib/rand` and `vlib/crypto/rand` both declare
// `module rand` and stay distinct as `vlib.rand` / `vlib.crypto.rand`). The
// declared name deliberately does NOT contribute, because it cannot be read
// back reliably -- when V qualifies, it *replaces* the declared name with the
// path-derived one, so `examples/call_v_from_c/v_test_math.v` (which declares
// `module test_math`) reports `examples.call_v_from_c` from inside the repo and
// `test_math` from outside it. Only files with no directory of their own fall
// back to V's name, which is all there is to go on for a single-file run.
//
// Two modules in one directory -- a `_test.v` declaring `module main` beside an
// ordinary module -- therefore land on the same id here, which is precisely the
// build-unit collision disambiguate_ids already splits by file.
fn module_id(rel string, mod_name string) string {
	dir := os.dir(rel)
	if dir == '' || dir == '.' || dir == rel {
		// V's `module x` is a single identifier, so anything before the last
		// dot is qualification V added from the cwd, not part of the name.
		declared := mod_name.all_after_last('.')
		return if declared == '' { 'main' } else { declared }
	}
	return dir.replace('\\', '/').replace('/', '.')
}

// import_id is the id of the symbol for module `mod_id` importing `imported`.
// The V backend's extract gives each written import its symbol with it, and
// extract_implied_imports each import V adds on its own.
fn import_id(mod_id string, imported string) string {
	return '${mod_id}::import::${imported}'
}

// strip_generic_args drops the `[...]` argument list after a generic type's
// name, so `veb.Middleware[Context]` is read as `veb.Middleware` rather than
// leaving base_type_name nothing after the closing bracket. A `[` that
// follows an identifier opens generic arguments, except after `map`, whose
// brackets hold the key type; array brackets (`[]Foo`, `[4]Foo`) never follow
// an identifier and are kept.
fn strip_generic_args(name string) string {
	mut out := []u8{cap: name.len}
	mut depth := 0
	for i := 0; i < name.len; i++ {
		ch := name[i]
		if depth > 0 {
			if ch == `[` {
				depth++
			} else if ch == `]` {
				depth--
			}
			continue
		}
		if ch == `[` && out.len > 0 && (out.last().is_alnum() || out.last() == `_`)
			&& !out.bytestr().ends_with('map') {
			depth = 1
			continue
		}
		out << ch
	}
	return out.bytestr()
}

// generic_type_args is the other types `name` names in brackets: each generic argument,
// `Bar[Foo, mod.Baz]` -> [Foo, mod.Baz], `[]Bar[Foo]` -> [Foo], and a map's key,
// `map[string]Foo` -> [string] (base_name reads the value). A `[` that follows a name
// opens them, as in strip_generic_args, which keeps a map's; an array's brackets
// (`[]Foo`, `[4]Foo`) follow none. An argument that is itself generic,
// `Bar[Queue[Foo]]`, stays whole: its own arguments are read when it is. What isn't
// written as a type is no argument: a fixed array's size after a map, `map[string][3]int`,
// and an old field attribute V3 leaves in the type text, `int [primary]` or
// `string [json: 'id']` (see written_as_type).
fn generic_type_args(name string) []string {
	mut args := []string{}
	mut before := []u8{cap: name.len}
	mut i := 0
	for i < name.len {
		ch := name[i]
		if ch == `[` && before.len > 0 && (before.last().is_alnum() || before.last() == `_`) {
			mut depth := 1
			mut start := i + 1
			mut j := i + 1
			for j < name.len && depth > 0 {
				c := name[j]
				if c == `[` {
					depth++
				} else if c == `]` {
					depth--
					if depth == 0 {
						break
					}
				} else if c == `,` && depth == 1 {
					args << name[start..j].trim_space()
					start = j + 1
				}
				j++
			}
			// (an empty list, `Foo[]`, adds '', which the filter below drops)
			args << name[start..j].trim_space()
			// the bracket closed: a `[` right after it, `map[string][3]int`, follows no name
			before << `]`
			i = j + 1
			continue
		}
		before << ch
		i++
	}
	return args.filter(written_as_type(it))
}

// written_as_type reports whether `t` is written as V writes a type: a name with a
// capital, a primitive, or one a module or `C.` qualifies, as `Foo`, `[]int`,
// `&mod.Bar[T]`. A number or an old field attribute is not: V3 keeps `[primary]` and the
// name before a `:` or `;`, `[json: x]` -> `json`, in the field's type text. V names a
// type in lower case only in a `@[translated]` module, whose generic arguments are then
// not read.
fn written_as_type(t string) bool {
	base := base_name(t)
	if base == '' {
		return false
	}
	return base[0].is_capital() || base in primitive_types || base in builtin_type_names
		|| strip_generic_args(t).trim_left('&?![]0123456789').contains('.')
}

// is_generic_param reports whether a type name is a generic parameter such as
// `T`: V requires those to be exactly one capital letter, and they name no
// declaration, so a reference to one could never resolve.
fn is_generic_param(name string) bool {
	return name.len == 1 && name[0] >= `A` && name[0] <= `Z`
}

// doc_from collects the `//` block directly above `line` (1-based) from the
// source text. It stops at a blank line or anything that is not a comment, so a
// licence header, a section banner, or a note about the code *above* never gets
// attached to the declaration below it.
//
// Read from source rather than from the AST on purpose: in `.toplevel_comments`
// mode V surfaces only the *first* line of a contiguous block as a top-level
// node, which silently truncated every multi-line doc to one line. Reading the
// block directly is exact, and lets the parse stay in the cheaper
// `.skip_comments` mode.
fn doc_from(src []string, line int) string {
	mut out := []string{}
	mut i := line - 2 // 0-based index of the line above the declaration
	for i >= 0 && i < src.len {
		t := src[i].trim_space()
		if t.starts_with('@[') {
			i-- // attributes sit between the doc and the declaration
			continue
		}
		if !t.starts_with('//') {
			break
		}
		out.prepend(t.trim_string_left('//').trim_space())
		i--
	}
	return out.join('\n').trim_space()
}

// add_ref records a `references` edge to a type name, deduped per declaration.
fn add_ref(from string, typename string, file string, mut edges []Edge, mut seen map[string]bool) {
	if typename == '' || typename in seen || is_generic_param(typename) {
		return
	}
	seen[typename] = true
	edges << Edge{
		from: from
		to:   typename
		kind: .references
		file: file
	}
}

// without_if_attrs blanks each `@[if cond]` guard (and the `if cond;` part of
// `@[if cond ?; inline]`) with spaces. V3's parser drops a guarded
// declaration's body when the condition is false on this host, so an
// `@[if windows]` function lost its calls on the Mac and an `@[if !windows]`
// one on Windows; V 0.5.2 kept both. Spaces keep every offset and line.
fn without_if_attrs(src string) string {
	if !src.contains('[if ') {
		return src
	}
	mut b := src.bytes()
	mut line_start := 0
	for line_start < b.len {
		mut line_end := line_start
		for line_end < b.len && b[line_end] != `\n` {
			line_end++
		}
		mut i := line_start
		for i < line_end && (b[i] == ` ` || b[i] == `\t`) {
			i++
		}
		open := i
		if i < line_end && b[i] == `@` {
			i++
		}
		if i + 4 <= line_end && b[i] == `[` && b[i + 1] == `i` && b[i + 2] == `f`
			&& b[i + 3] == ` ` {
			mut close := i + 4
			for close < line_end && b[close] != `]` && b[close] != `;` {
				close++
			}
			if close < line_end {
				// `@[if c]` goes entirely; `@[if c; inline]` keeps `@[` and the rest
				from := if b[close] == `]` { open } else { i + 1 }
				for k in from .. close + 1 {
					b[k] = ` `
				}
			}
		}
		line_start = line_end + 1
	}
	return b.bytestr()
}

// with_every_match_branch writes `$match @OS {` as `$match mut @OS {`. V3's
// parser resolves a `$match` on a pseudo variable for this host and keeps one
// branch, even with every `$if` kept; with `mut` it builds the `$if` chain
// instead, which the extractor keeps whole, as V 0.5.2 did. The rewrite adds
// text within the line, so line numbers stay the same.
fn with_every_match_branch(src string) string {
	return src.replace(r'$match @', r'$match mut @')
}

// resolve_import names the module an `import` means, looking only inside the
// extracted tree so the result is the same on every host. `file_path` is the
// importing file and `rel` its path from the tree's root; without them the
// import is kept as written. The lookup follows V3's order: the importing
// project's root (its nearest v.mod), the importing file's directory, the
// tree's own `vlib` (when extracting V itself), then each ancestor directory.
// A candidate is a directory holding .v files. The importing file's own directory
// counts only when it declares the module imported: an external test, `module main`
// in vlib/v/tests/private_mutability, imports `private_mutability` from beside it,
// but `import mcp` in a `module main` program in a directory `mcp` is vlib's mcp
// (since vlang db2faff8fa V refuses to build such a program). The name is the
// module's path below `vlib` (`v.tests.geometry`, and `os` for vlib/os), or below the tree's
// root elsewhere. A module found nowhere, such as the standard library of a
// project that doesn't include it, stays as written, unless the library is read
// too and it is an alias directory there (library_import).
fn resolve_import(mod string, file_path string, rel string) string {
	if file_path == '' || rel == '' || mod == '' {
		return mod
	}
	fp := file_path.replace('\\', '/')
	r := rel.replace('\\', '/')
	if !fp.ends_with('/' + r) {
		// a VMODULES library file (`vmodules/vglyph/x.v`), whose rel is not its path
		return library_import(mod, file_path)
	}
	root := fp[..fp.len - r.len - 1]
	file_dir := fp.all_before_last('/')
	mod_path := mod.replace('.', '/')
	vlib := if os.file_name(root) == 'vlib' { root } else { root + '/vlib' }
	mut cands := []string{}
	mut d := file_dir
	for {
		if os.exists(d + '/v.mod') {
			cands << d + '/' + mod_path
			break
		}
		if d.len <= root.len {
			break
		}
		d = d.all_before_last('/')
	}
	cands << file_dir + '/' + mod_path
	cands << vlib + '/' + mod_path
	d = file_dir
	for {
		cands << d + '/' + mod_path
		if d.len <= root.len {
			break
		}
		d = d.all_before_last('/')
	}
	for c in cands {
		if has_v_sources(c) && (c != file_dir || declares_module(c, mod.all_after_last('.'))) {
			// an alias directory holds only the attribute, and `import x.json2` is
			// the module it names (`json2`, for vlib/json2)
			if target := alias_dir_target(c) {
				full := root + '/' + target
				base := if full.starts_with(vlib + '/') { vlib } else { root }
				return full[base.len + 1..].replace('/', '.')
			}
			base := if c.starts_with(vlib + '/') { vlib } else { root }
			return c[base.len + 1..].replace('/', '.')
		}
	}
	// a VMODULES module that is this tree itself, through a link to the checkout
	// (`import vebidor.webdriver` in vebidor, with ~/.vmodules/vebidor linked to it),
	// is the tree's own module, named by its path in the tree
	vmodules := os.getenv(lib_env_vmodules)
	if vmodules != '' {
		c := vmodules + '/' + mod_path
		if has_v_sources(c) {
			real := os.real_path(c).replace('\\', '/')
			if real.starts_with(root + '/') {
				return real[root.len + 1..].replace('/', '.')
			}
		}
	}
	return library_import(mod, '')
}

// alias_dir_target is the path that a directory's `@[alias: '@VMODROOT/<path>']`
// names (`vlib/json2` for vlib/x/json2), or none when `dir` is not an alias
// directory. V keeps the attribute in the directory's alias.v.
fn alias_dir_target(dir string) ?string {
	src := os.read_file(os.join_path(dir, 'alias.v')) or { return none }
	prefix := "@[alias: '@VMODROOT/"
	start := src.index(prefix) or { return none }
	return src[start + prefix.len..].all_before("'")
}

// declares_module reports whether a file in `dir` other than a test declares
// `module name`.
fn declares_module(dir string, name string) bool {
	for f in os.ls(dir) or { return false } {
		if !f.ends_with('.v') || f.ends_with('_test.v') {
			continue
		}
		text := os.read_file(os.join_path(dir, f)) or { continue }
		for line in text.split_into_lines() {
			l := line.trim_space()
			if l.starts_with('module ') {
				if l.all_after('module ').trim_space() == name {
					return true
				}
				break
			}
		}
	}
	return false
}

// has_v_sources reports whether `dir` holds a .v file other than a test, which a
// module needs: a directory of tests alone, such as vlib/v/tests/arrays, is no module
// to import, and `import arrays` beside it is vlib's.
fn has_v_sources(dir string) bool {
	if !os.is_dir(dir) {
		return false
	}
	entries := os.ls(dir) or { return false }
	return entries.any(it.ends_with('.v') && !is_test_file(it))
}
