module graphify

// SymbolKind classifies a declaration node in the graph.
pub enum SymbolKind {
	mod_    // `module xyz`
	import_ // `import abc`
	function
	method
	struct_
	enum_
	interface_
	constant
	global
	type_alias
	field
}

// EdgeKind classifies a relationship between two symbols.
pub enum EdgeKind {
	defines    // container -> member (file -> fn, struct -> method)
	calls      // fn -> fn
	imports    // module -> module
	implements // type -> interface
	embeds     // struct -> embedded struct
	references // symbol -> type it mentions
	reads      // declaration -> field it reads (see field_uses.v)
	writes     // declaration -> field it changes
}

// EdgeProvenance marks how confidently an edge's `to` was determined.
// Meaningful only for `calls` edges: every other kind is read straight off
// the AST (a declared id, an embedded field's type, an import's module name)
// with no ambiguity to resolve, so they are always `extracted`. A `calls`
// edge is `extracted` when the callee name was globally unique or its
// receiver's type came straight from the parser (see resolve_callee's
// self-receiver shortcut); it is `inferred` when several real declarations
// shared the name and one was picked by a locality/visibility heuristic, or
// by the receiver's type as worked out through the graph (see infer.v).
// `undeclared` marks an unresolved `calls` edge that has no declaration to
// resolve to: a call of a function value held in a variable or parameter,
// or a method V provides without declaring it (`thread.wait()`,
// `array.filter()`, `str()` on a type that doesn't declare one, a `@[flag]`
// enum's `has()`). Its `to` stays the raw name. A call of a function-typed
// field resolves to the field instead. On a `references` or `embeds` edge,
// `undeclared` marks a `C.` or `JS.` type that no declaration in the program
// names, or several the referencing code can't see do (see host_type_ref), and
// the report counts it as external. On a `reads` or `writes` edge it marks a use of a
// field whose struct isn't known, whose `to` stays the field's bare name.
// `comptime` marks one of the edges of a call on `x.$(field.name)` in a
// `$for field in T.fields` loop: each iteration is another field, so the call
// is linked to the method on every field type the loop reaches, one edge each
// (see field_any_ids). `lowered` marks a call the source never writes: slice
// syntax, `a[1..]`, which V lowers to a call of `array.slice`, or `s[1..]` to one of
// `string.substr`. Each is appended last, so the values before it keep the
// numbers graph.json and the cache store.
pub enum EdgeProvenance {
	extracted
	inferred
	undeclared
	comptime
	lowered
}

// Symbol is one node in the graph: a single declaration.
pub struct Symbol {
pub mut:
	id        string // stable identity, e.g. 'mymod.User.name' or 'mymod.add'
	name      string // short display name
	kind      SymbolKind
	signature string // token-lean essence, e.g. 'pub fn add(a int, b int) int'
	file      string // path relative to graph root
	line      int    // 1-based start line
	end_line  int    // 1-based end line (for fetching the body); 0 if unknown
	is_pub    bool
	parent    string // id of containing symbol, '' for top-level
	doc       string // leading doc comment, if any
	// build is the condition, as a `$if` would write it, under which V compiles the
	// declaration: from its file's name (`ssl_d_use_openssl.v` is `use_openssl ?`,
	// `os_nix.c.v` is `!windows`) and the file-scope `$if` branches it is in, joined
	// by `&&`. Empty when every build has it. See file_build and top_level_builds.
	build string
	// recipe is a const's or global's type recipe (see recipe in
	// backend_v.v), for inferring the type of a call's receiver that names
	// it; for a free function, its comma-separated type parameters, which a
	// generic call's type arguments are matched to. Extraction-only, like
	// Edge.recv_recipe: not written to graph.json.
	recipe string @[json: '-']
	// tparams is a method's own type parameters, `T` in `fn (d Doc) reflect[T]() T`
	// (its recipe holds its receiver's). Extraction-only, like recipe.
	tparams string @[json: '-']
}

// Edge is one relationship between two symbols (by id).
pub struct Edge {
pub:
	from string
	to   string // resolved symbol id, or a raw name when unresolved
	kind EdgeKind
	// provenance is only meaningful for a resolved `calls` edge — see
	// EdgeProvenance. Every other edge keeps the zero value, `extracted`,
	// which is simply true for them.
	provenance EdgeProvenance
	// is_method marks a `calls` edge that came from `x.foo()` rather than
	// `foo()`. It is an extraction-time hint consumed by resolve_edges to
	// narrow candidates; it is deliberately not written to graph.json, since
	// once resolution has run it carries no further meaning.
	is_method bool
	// recv_type is the id of the receiver's type when the parser can see it
	// without inference — currently `t.foo()` inside a method whose own
	// receiver is `t`, where the type is written on the enclosing FnDecl.
	// Empty whenever the receiver would need the checker to type. Like
	// is_method, it is extraction-only and not persisted.
	recv_type string
	// recv_recipe says how to work out the receiver's type when recv_type
	// can't: a chain of steps from something the file states, to be followed
	// through the whole graph's signatures and field types by resolve_edges
	// (see infer.v), e.g. "the return type of os.read_file, then its method
	// trim_space's return type". Empty when the receiver's origin is unknown.
	// Like is_method, it is extraction-only and not persisted.
	recv_recipe string
	// arg_sites holds, for a call, the argument recipes of each call site
	// it stands for: a site's arguments are joined by \x0b, sites by \x07. A generic
	// callee's type parameters are found from them (see instantiations in infer.v).
	// On a field use, it is instead the name of the method called on the field, if any
	// (note_method in field_uses.v). Extraction-only and not persisted.
	arg_sites string @[json: '-']
	// guards holds, for a method call, the comptime conditions on a type parameter
	// around it that the call is compiled under: each is `+` for the block it is in
	// or `-` for an `$else`, joined by \x05 (see V3CallCtx.guarded). An instance of the
	// parameter must meet them for the call to reach its method (see generics.v).
	// Extraction-only and not persisted.
	guards string @[json: '-']
	// lines are the lines of a `calls` edge's call sites, in the caller's file, in
	// order: an edge stands for every call of its callee in one declaration. A
	// `references` edge from a body has the lines its type is named on (add_body_ref
	// in backend_v.v); one from a signature or a field's type has none, except one to a
	// constant that sizes an array there, which has its lines (const_uses.v). A `reads` or
	// `writes` edge has the lines of the field's uses. Written to
	// graph.json; empty on other edges, and on a graph extracted before them.
	lines []int
	// build is the condition, as a `$if` would write it, under which V compiles a
	// `calls` edge's calls: the `$if` branches around them in the caller's body,
	// joined by `&&`, or by `||` across call sites under different ones. Empty when
	// a build compiles every call site's branch, or the call is under none (see
	// Symbol.build for the declaration's own).
	build string
	// file is the path of the file that emitted this edge — populated for
	// `calls`/`embeds`/`references` edges, whose `from` is the id of a
	// declaration that may need disambiguating (see disambiguate_ids in
	// graphify.v): id collisions can only be told apart by the file they
	// came from, and an edge is otherwise indistinguishable from another one
	// sharing the same raw `from`/`to` text. Like is_method/recv_type,
	// extraction-only and not persisted — disambiguation always runs before
	// a graph is saved, so a loaded graph never needs it again.
	file string
}

// FileResult is one file's extracted symbols and edges — the unit passed back
// from a per-file worker process to the resilient orchestrator.
pub struct FileResult {
pub mut:
	symbols []Symbol
	edges   []Edge
	// parse_error is the parser's first error for this file, as
	// `line:col: message`, or '' when the file parsed cleanly. The parser
	// recovers past most syntax errors, so a non-empty parse_error does not
	// mean the file was cut short, but declarations around an error may be
	// missing or incomplete.
	parse_error string
}

// Graph is the whole project: every symbol and relationship discovered.
pub struct Graph {
pub mut:
	root    string
	symbols []Symbol
	edges   []Edge
	// roots maps a merged graph's namespace label chain (matching the
	// `label::` prefix merge_graphs gives that source's symbol ids) to that
	// source's own original absolute root. Empty for a graph extracted
	// directly, where `root` above is the only root there is — get_body
	// falls back to it whenever roots is empty, so existing single-source
	// graph.json files keep working unchanged.
	roots map[string]string
	// file_hashes is each source file's text_hash at extraction, by its
	// relative path, so get_body can tell when a file has changed since.
	// Not in graph.json: load_graph reads it from manifest.json, and a
	// merged graph (which has roots) carries none.
	file_hashes map[string]string @[json: '-']
	// library holds the declarations outside the project that its edges reach, in
	// the vlib and VMODULES modules it imports (see FUTURE_WORK.md §10). They are
	// not in `symbols`: an edge names one by its id, and the index keeps them apart.
	library Library
	// base is the graph this one is layered on (layer_graph): the V tree's, whose vlib
	// declarations and edges its index falls through to. Empty for a graph served on
	// its own. Not in graph.json: the layer is made when served.
	base Base @[json: '-']
	// index_cache is the index cache_index built, which index() returns instead of
	// building it again; nil until then. Not in graph.json.
	index_cache &Index = unsafe { nil } @[json: '-']
	// cli is whether the graph answers the command line rather than the MCP tools,
	// so that a hint names the command to run (Graph.command). Not in graph.json.
	cli bool @[json: '-']
}

// command is how a hint names the MCP tool `tool`: by that name, or, for a graph
// that answers the command line (Graph.cli), as the command that does the same.
pub fn (g Graph) command(tool string) string {
	if !g.cli {
		return tool
	}
	return match tool {
		'get_node' { 'graphify explain' }
		'get_body' { 'graphify body' }
		'query_graph' { 'graphify query' }
		'shortest_path' { 'graphify path' }
		else { tool }
	}
}

// Base is the graph a layered graph is on (see layer_graph): `under`, the V tree's,
// whose vlib declarations the layered graph reaches through its index without
// copying them, and the modules from VMODULES it took from the project's library.
pub struct Base {
pub mut:
	root string
	// under shares the base graph's symbols, edges and index; nil when not layered
	under &Graph = unsafe { nil }
	// own is how many of the layered graph's symbols are the project's; the
	// modules' follow them
	own  int
	mods map[string]bool
	// bindings are the modules' declarations of C functions and type aliases that the
	// project or vlib declares too: none of the graph's symbols, as they resolve
	// nothing, and only listed among a name's declarations (binding_sites)
	bindings []Symbol
}

// Library is the part of the standard library and of installed modules that a
// project's edges reach. `roots` maps `vlib` to VROOT and `vmodules` to VMODULES,
// the directories a library symbol's `file` is read from (Library.path_of).
pub struct Library {
pub mut:
	roots   map[string]string
	symbols []Symbol
}

// is_field_use reports whether the edge is a read or a write of a field. Such an edge is
// kept apart from the rest: the index has it in Index.uses and not in Index.edges, so no
// path, query, community or export has one.
pub fn (e Edge) is_field_use() bool {
	return e.kind in [EdgeKind.reads, .writes]
}

// add_symbol appends a symbol and returns its id for convenient edge wiring.
pub fn (mut g Graph) add_symbol(s Symbol) string {
	g.symbols << s
	return s.id
}

// add_edge appends a relationship, skipping obviously empty ones.
pub fn (mut g Graph) add_edge(e Edge) {
	if e.from == '' || e.to == '' {
		return
	}
	g.edges << e
}

// loc renders a clickable `file:line` location for a symbol.
pub fn (s Symbol) loc() string {
	return '${s.file}:${s.line}'
}

// render returns a one-line, body-less view of a symbol with its location,
// e.g. `pub fn add(a int, b int) int { ... }   // math.v:12`.
pub fn (s Symbol) render() string {
	body := if s.kind == .function || s.kind == .method { ' { ... }' } else { '' }
	return '${s.signature}${body}   // ${s.loc()}'
}

// kind_str renders a SymbolKind as the keyword a reader expects.
pub fn (k SymbolKind) str() string {
	return match k {
		.mod_ { 'module' }
		.import_ { 'import' }
		.function { 'fn' }
		.method { 'method' }
		.struct_ { 'struct' }
		.enum_ { 'enum' }
		.interface_ { 'interface' }
		.constant { 'const' }
		.global { 'global' }
		.type_alias { 'type' }
		.field { 'field' }
	}
}
