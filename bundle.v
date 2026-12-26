module graphify

import os
import time
import x.json2

// default output directory, matching Python Graphify's `graphify-out/`.
pub const out_dir_name = 'graphify-out'

// Manifest is manifest.json's shape — enough to tell a clean graph from a
// degraded one without opening graph.json itself: which extractor binary
// produced it (matches the incremental cache's own binary-hash gate), which
// source commit it was extracted from (best-effort; '' outside a git repo or
// if git isn't available), and which files fell short of a fresh, successful
// parse this run. `pub` (struct and fields) so `load_manifest` can decode one
// from outside this module, e.g. `graphify diff`'s comparison of two runs.
pub struct Manifest {
pub:
	tool          string
	version       string
	root          string
	source_commit string
	binary_hash   string
	generated     string
	files         int
	symbols       int
	edges         int
	failed        []string
	stale         []string
	partial       []string
	source_files  []SourceFile
	// the library roots the extract read (Graph.library), with the commit each was
	// at, so stale_note can say the library has moved since
	library []LibraryState
}

// LibraryState is one library root as an extract read it.
pub struct LibraryState {
pub:
	label  string
	root   string
	commit string
	// for VMODULES, which is no repository itself: each module the graph keeps
	// declarations of, with the commit its clone was at, so a module updated in place
	// (`v install`, a pull) is seen as a vlib that moved is
	modules []ModuleState
}

// ModuleState is one module under VMODULES as an extract read it: its directory
// there (`vglyph`) and its clone's commit, '' when it isn't one.
pub struct ModuleState {
pub:
	name   string
	commit string
}

// vmodules_states lists the modules under `root` (VMODULES) whose declarations the
// library keeps, each by the directory there of the clone that holds it, with that
// clone's commit: `vglyph`, or `quaesitor_scientiam/vebidor` for one `v install` put
// under its owner. A module in no clone of its own is listed by its top directory,
// with no commit.
fn vmodules_states(lib Library, root string) []ModuleState {
	mut dirs := map[string]bool{}
	for s in lib.symbols {
		if !s.file.starts_with(lib_vmodules_prefix) {
			continue
		}
		rel := s.file[lib_vmodules_prefix.len..]
		if rel.contains('/') {
			dirs[rel.all_before_last('/')] = true
		}
	}
	mut commits := map[string]string{}
	for dir in dirs.keys() {
		name, commit := clone_of(root, dir)
		commits[name] = commit
	}
	mut names := commits.keys()
	names.sort()
	return names.map(ModuleState{
		name:   it
		commit: commits[it]
	})
}

// clone_of is the directory under `root` of the git clone holding `dir`, a module's
// directory there, nearest first, and the clone's commit; `dir`'s top directory and ''
// when no directory from `dir` up to `root` is a clone.
fn clone_of(root string, dir string) (string, string) {
	mut d := dir
	for d != '' {
		path := os.join_path(root, d)
		if os.exists(os.join_path(path, '.git')) {
			return d, git_commit_of(path)
		}
		d = if d.contains('/') { d.all_before_last('/') } else { '' }
	}
	return dir.all_before('/'), ''
}

// SourceFile is one source file's text hash as the extract read it, so
// get_body can tell the file has changed since (Graph.file_hashes).
pub struct SourceFile {
pub:
	path string
	hash string
}

// source_files_of lists g.file_hashes by path, so manifest.json is the same
// for the same extract.
fn source_files_of(g Graph) []SourceFile {
	mut paths := g.file_hashes.keys()
	paths.sort()
	mut out := []SourceFile{cap: paths.len}
	for p in paths {
		out << SourceFile{
			path: p
			hash: g.file_hashes[p]
		}
	}
	return out
}

// load_manifest reads a manifest.json previously written by write_bundle.
pub fn load_manifest(path string) !Manifest {
	content := os.read_file(path)!
	return json2.decode[Manifest](content)!
}

// git_commit_of best-effort resolves `root`'s current commit hash, or ''
// when `root` isn't inside a git repository, git isn't on PATH, or the
// command otherwise fails — a missing commit is recorded as absent, never
// treated as an error that should stop an extract from publishing.
fn git_commit_of(root string) string {
	result := os.exec(['git', '-C', root, 'rev-parse', 'HEAD'])
	if result.exit_code != 0 {
		return ''
	}
	return result.output.trim_space()
}

// write_bundle writes the Graphify-style output bundle into `out_dir`:
//   graph.json        persistent, queryable graph
//   GRAPH_REPORT.md   plain-language summary + suggested queries
//   manifest.json     metadata + counts
// and, after graph.json, the hook's file list (write_file_list), so the hook finds a list
// as new as the graph and need not load the graph to build one. A list that can't be
// written is reported on stderr and fails nothing: the hook builds it on its next call.
pub fn write_bundle(g Graph, out_dir string, report ExtractReport) ! {
	os.mkdir_all(out_dir)!
	graph_path := os.join_path(out_dir, 'graph.json')
	save_graph(g, graph_path)!
	write_file_list(graph_files(g), graph_path) or {
		eprintln('warning: the hook file list ${file_list_path(graph_path)} was not written (${err}); the hook builds it on its next call')
	}
	os.write_file(os.join_path(out_dir, 'GRAPH_REPORT.md'), g.report())!
	os.write_file(os.join_path(out_dir, 'manifest.json'), g.manifest_json(report))!
}

// file_list_complete is the last line of a whole file list. A list whose writer stopped
// part way lacks it, so the hook builds the list again instead of trusting it.
pub const file_list_complete = '#complete'

// file_list_path is the path of the hook's file list for the graph.json at `graph_path`:
// the file beside it, named as it is with `.files` added.
pub fn file_list_path(graph_path string) string {
	return graph_path + '.files'
}

// graph_files is the file of each symbol of `g`, lowercased, each once, in the order the
// symbols first name it. The hook tells from it whether a path it is given is in the graph.
pub fn graph_files(g Graph) []string {
	mut seen := map[string]bool{}
	mut files := []string{}
	for s in g.symbols {
		lower := s.file.to_lower()
		if lower !in seen {
			seen[lower] = true
			files << lower
		}
	}
	return files
}

// FileListBody is a file list as publish writes it: one file per line, then
// file_list_complete.
struct FileListBody {
	files []string
}

fn (b FileListBody) write_to(mut f os.File) !u64 {
	mut wrote := u64(0)
	for file in b.files {
		wrote += write_cache_piece(mut f, file + '\n')!
	}
	wrote += write_cache_piece(mut f, file_list_complete)!
	return wrote
}

// write_file_list writes `files` as the hook's file list of the graph.json at `graph_path`
// (file_list_path), whole, with publish: the list there is the earlier one or all of this
// one. It returns publish's error and writes nothing else.
pub fn write_file_list(files []string, graph_path string) ! {
	publish(file_list_path(graph_path), FileListBody{ files: files })!
}

// report renders GRAPH_REPORT.md: counts, the most-connected nodes, and a few
// suggested queries to get a reader started.
pub fn (g Graph) report() string {
	idx := g.index()

	mut files := map[string]bool{}
	mut sym_kinds := map[string]int{}
	for s in g.symbols {
		files[s.file] = true
		sym_kinds[s.kind.str()]++
	}
	// the project's own edges: a module from VMODULES kept whole has its edges in the
	// graph too (keep_reached_library), which are the module's, not the project's
	edges := if g.library.symbols.len > 0 {
		g.edges.filter(it.from !in idx.lib_by_id)
	} else {
		g.edges
	}
	mut edge_kinds := map[string]int{}
	for e in edges {
		edge_kinds[edge_kind_str(e.kind)]++
	}
	calls_prov := count_provenance(idx, edges, .calls)
	refs_prov := count_provenance(idx, edges, .references)
	embeds_prov := count_provenance(idx, edges, .embeds)

	mut b := []string{}
	b << '# Graph report'
	b << ''
	b << '- root: `${g.root}`'
	b << '- files: ${files.len}'
	b << '- symbols: ${g.symbols.len}'
	left_out := g.edges.len - edges.len
	library_note := if left_out > 0 {
		' (${left_out} more from library declarations, not counted)'
	} else {
		''
	}
	b << '- edges: ${edges.len}${library_note}'
	if g.library.symbols.len > 0 {
		mut roots := []string{}
		for label, root in g.library.roots {
			roots << '${label} `${root}`'
		}
		roots.sort()
		b << '- library: ${g.library.symbols.len} declarations the project reaches, from ${roots.join(' and ')}'
	}
	b << ''
	b << '## Symbols by kind'
	for k, n in sym_kinds {
		b << '- ${k}: ${n}'
	}
	b << ''
	b << '## Edges by kind'
	for k, n in edge_kinds {
		b << '- ${k}: ${n}'
	}
	b << ''
	b << '## Edges by provenance'
	b << '`extracted` = unique name or (calls only) a parser-typed receiver; `inferred` = picked among several real candidates by the inferred receiver type or by locality/visibility; `built-in` = a primitive type such as `int`, which has no declaration to resolve to; `library` = a declaration in a module the project imports from vlib or ~/.vmodules, outside its tree; `external` = a call to a `C.` or `JS.` function, or a `C.` or `JS.` type that nothing in the program declares, or that several modules declare, none of them the module of the referencing code or one it imports; `undeclared` = a call with no declaration to resolve to, of a function value or a method V provides itself (`thread.wait()`); `comptime` = one of the methods a call on `x.\$(field.name)` in a `\$for field in T.fields` loop reaches, one edge per field type; `lowered` = a call the source never writes: slice syntax, `a[1..]`, which V lowers to `array.slice` (`string.substr` for a string); `unresolved` = name stayed ambiguous or unknown.'
	b << '- calls: ${calls_prov.str()}'
	b << '- references: ${refs_prov.str()}'
	b << '- embeds: ${embeds_prov.str()}'
	b << field_use_counts(edges)
	b << ''
	b << '## Most connected symbols'
	for entry in top_by_degree(idx, 10) {
		s := idx.by_id[entry.id] or { continue }
		b << '- `${s.name}` (${entry.degree} links) — ${s.loc()}'
	}
	b << ''
	b << '## Suggested queries'
	for entry in top_by_degree(idx, 3) {
		s := idx.by_id[entry.id] or { continue }
		b << '- `graphify explain "${s.name}"`'
	}
	b << '- `graphify query "<topic>" --budget 2000`'
	b << ''
	return b.join('\n')
}

// manifest_json renders manifest.json.
pub fn (g Graph) manifest_json(report ExtractReport) string {
	mut files := map[string]bool{}
	for s in g.symbols {
		files[s.file] = true
	}
	source_files := source_files_of(g)
	mut library := []LibraryState{}
	if g.library.symbols.len > 0 {
		mut labels := g.library.roots.keys()
		labels.sort()
		for label in labels {
			root := g.library.roots[label]
			library << LibraryState{
				label:   label
				root:    root
				commit:  git_commit_of(root)
				modules: if label == 'vmodules' { vmodules_states(g.library, root) } else { [] }
			}
		}
	}
	m := Manifest{
		tool:          'graphify'
		version:       '0.0.1'
		root:          g.root
		source_commit: git_commit_of(g.root)
		binary_hash:   report.binary_hash
		generated:     time.now().format_ss()
		files:         files.len
		symbols:       g.symbols.len
		edges:         g.edges.len
		failed:        report.failed
		stale:         report.stale
		partial:       report.partial
		source_files:  source_files
		library:       library
	}
	return json2.encode(m, prettify: true)
}

struct Degree {
	id     string
	degree int
}

fn top_by_degree(idx Index, n int) []Degree {
	mut ds := []Degree{}
	for id, neighbors in idx.adj {
		ds << Degree{
			id:     id
			degree: neighbors.len
		}
	}
	ds.sort(a.degree > b.degree)
	return if ds.len > n { ds[..n] } else { ds }
}

fn edge_kind_str(k EdgeKind) string {
	return match k {
		.defines { 'defines' }
		.calls { 'calls' }
		.imports { 'imports' }
		.implements { 'implements' }
		.embeds { 'embeds' }
		.references { 'references' }
		.reads { 'reads' }
		.writes { 'writes' }
	}
}

struct ProvCounts {
mut:
	extracted  int
	inferred   int
	comptime   int // one field type's method of a call in a field loop, see EdgeProvenance
	lowered    int // slice syntax, a call the source never writes, see EdgeProvenance
	builtin    int // a primitive type name, see builtin_type_names
	library    int // a declaration in the library, Graph.library
	external   int // a call to a `C.` or `JS.` function, or a `C.` or `JS.` type undeclared (host_type_ref)
	undeclared int // a call with no declaration, see EdgeProvenance
	unresolved int
}

fn (c ProvCounts) str() string {
	builtin := if c.builtin > 0 { ', built-in ${c.builtin}' } else { '' }
	library := if c.library > 0 { ', library ${c.library}' } else { '' }
	external := if c.external > 0 { ', external ${c.external}' } else { '' }
	undeclared := if c.undeclared > 0 { ', undeclared ${c.undeclared}' } else { '' }
	comptime := if c.comptime > 0 { ', comptime ${c.comptime}' } else { '' }
	lowered := if c.lowered > 0 { ', lowered ${c.lowered}' } else { '' }
	return 'extracted ${c.extracted}, inferred ${c.inferred}${comptime}${lowered}${library}${builtin}${external}${undeclared}, unresolved ${c.unresolved}'
}

// builtin_type_names are V's primitive types. Unlike `string`, `array` and
// `map`, which vlib/builtin declares as structs, they have no declaration,
// so a reference to one can never resolve; on the V compiler's own tree they
// were 35,072 of 36,625 unresolved references, hiding the ones worth a look.
const builtin_type_names = ['bool', 'i8', 'i16', 'int', 'i32', 'i64', 'i128', 'u8', 'byte', 'u16',
	'u32', 'u64', 'u128', 'usize', 'isize', 'uint', 'f32', 'f64', 'rune', 'char', 'voidptr', 'byteptr',
	'charptr', 'void', 'any', 'none', 'nil', 'thread', 'chan', 'int_literal', 'float_literal']

// count_provenance buckets every edge of `kind` by how (and whether) its `to`
// was resolved. provenance only means something once `to` is a real symbol
// id — an edge resolve_edges never pinned down keeps the zero-value
// `extracted` it was never actually given, so resolution is checked first or
// an unresolved edge would read as unearned confidence. A `lowered` edge is counted as
// its own kind, and no other. An undeclared edge resolved to
// nothing even when a symbol has its name as id: `C.foo` bound only in a test file that
// the call is not in.
fn count_provenance(idx Index, edges []Edge, kind EdgeKind) ProvCounts {
	mut c := ProvCounts{}
	for e in edges {
		if e.kind != kind {
			continue
		}
		if e.provenance == .undeclared || e.to !in idx.by_id {
			if e.to in idx.lib_by_id {
				c.library++
			} else if e.kind != .calls && e.to in builtin_type_names {
				c.builtin++
			} else if e.kind == .calls && (e.to.starts_with('C.') || e.to.starts_with('JS.')) {
				// no symbol the call resolves to: a C function that neither the program nor
				// the library modules it imports bind, or that only another test file
				// binds, or one bound under several ids of which host_type_ref picks none
				// for the call (a binding is the symbol `C.foo`, see extract_fn), or a JS
				// function, whose binding is never a symbol; its body is foreign code anyway
				c.external++
			} else if e.provenance == .undeclared {
				// a type is undeclared only when it is a C or JS one no
				// declaration the referencing code can see names (see host_type_ref)
				if e.kind == .calls {
					c.undeclared++
				} else {
					c.external++
				}
			} else {
				c.unresolved++
			}
		} else if e.provenance == .inferred {
			c.inferred++
		} else if e.provenance == .comptime {
			c.comptime++
		} else if e.provenance == .lowered {
			c.lowered++
		} else {
			c.extracted++
		}
	}
	return c
}
