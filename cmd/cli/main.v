module main

import os
import graphify

const usage = 'graphify - build a queryable code graph to cut AI token usage

usage:
  graphify extract <path> [--out D] [--no-library]
                                            build the graph (default ./graphify-out/);
                                            calls into vlib and ~/.vmodules resolve
                                            unless --no-library
  graphify overview                        compact summary: counts + most-connected symbols
  graphify query   <text> [opts]           traverse from matching symbols (token-bounded)
  graphify path    <A> <B>                 shortest path between two symbols
  graphify explain <symbol>                summarize a symbol and its relationships
  graphify body    <symbol>                print only that declaration body (every one of
                                            a shared C. function or type alias)
  graphify neighbors <symbol>              list the symbols directly linked to it
  graphify skeleton <path>                 print a body-less skeleton of <path>
  graphify merge-graphs <a.json> <b.json> [more.json...] [--out F] [--labels a,b,...]
                                            combine graphs into one, namespaced by label
  graphify communities [--resolution N] [--restarts N]
                                            split the graph into subsystems (Leiden-style)
  graphify export <graphml|cypher|svg|html> [--out F]
                                            write the graph in that format
  graphify diff    <old.json> <new.json>   list symbols in <old> missing from <new>,
                                            grouped by file and why (parse failure,
                                            stale cache, or a genuine change)
  graphify pr <number> [--remove] [--depth n]
                                            graph a pull request of the project the
                                            working directory is in, and the point it
                                            branched from, and list the declarations
                                            it adds, changes and removes with their
                                            callers, and the declarations that use a
                                            changed or removed one up to n steps away
                                            (default 3) by a call, a type or constant,
                                            or a field read or write (needs gh and a
                                            store); --remove deletes what it made

query options:
  --budget <n>   token budget for the result (default 2000)
  --dfs          walk depth-first instead of breadth-first

path options:
  --routes <n>   chains of calls to list (default 5, at most 50)

merge-graphs options:
  --out <file>     output path (default ./merged-graph.json)
  --labels <list>  comma-separated namespace label per input graph, in order;
                   defaults to each graph\'s own root directory name

communities options:
  --resolution <n>  > 1 favors more, smaller communities; < 1 favors fewer,
                     larger ones (default 1.0)
  --restarts <n>    randomized attempts, keeping the best result -- higher is
                     slower but more reliable (default 20)

export options:
  --out <file>  output path (default ./graph.<format>)

common options:
  --graph <file>   graph.json to read (default ./graphify-out/graph.json)
  --store <dir>    central store of graphs (or GRAPHIFY_STORE): read the graph of
                   the project the working directory is in, layered on the store\'s
                   graph of the vlib it read; in another git worktree of it, the
                   worktree\'s own graph, extracted again when the worktree changed
  --base <file>    graph.json to layer the graph on, for calls into vlib
  --source-dir <dir>
                   checkout to read sources from (or GRAPHIFY_SOURCE_DIR), for a
                   graph extracted on another machine

A lookup that finds nothing (query, path, explain, body, neighbors) says so on
stderr and exits 1.
'

fn main() {
	args := os.args[1..]
	if args.len == 0 || args[0] in ['-h', '--help'] {
		println(usage)
		return
	}
	cmd := args[0]
	rest := args[1..]
	check_values(rest)
	match cmd {
		'extract' {
			cmd_extract(rest)
		}
		'query' {
			cmd_query(rest)
		}
		'path' {
			cmd_path(rest)
		}
		'overview' {
			cmd_overview(rest)
		}
		'explain' {
			cmd_explain(rest)
		}
		'body' {
			cmd_body(rest)
		}
		'neighbors' {
			cmd_neighbors(rest)
		}
		'skeleton' {
			cmd_skeleton(rest)
		}
		'merge-graphs' {
			cmd_merge(rest)
		}
		'communities' {
			cmd_communities(rest)
		}
		'export' {
			cmd_export(rest)
		}
		'diff' {
			cmd_diff(rest)
		}
		'pr' {
			cmd_pr(rest)
		}
		'_parse-batch' {
			cmd_parse_batch(rest)
		}
		else {
			eprintln('unknown command: ' + cmd)
			fail(usage)
		}
	}
}

fn cmd_extract(args []string) {
	// the -prealloc build beside this one is faster, and every extract going through it
	// keeps one hash for a graph and its cache (see graphify.extract_handover); if it
	// can't run, this build extracts
	$if !prealloc {
		exe := os.executable()
		extractor := graphify.extract_handover(exe)
		if extractor != exe {
			$if windows {
				// Windows has no exec: _execvp starts the extractor and ends this process at
				// once, so whatever waits on it (a shell, the updater, the MCP server) would go
				// on before the extract is done. Run it on this process's standard streams, wait,
				// and exit as it did; one that can't be started leaves this build to extract,
				// as a failed exec does
				if code := graphify.run_waiting(extractor, os.args[1..]) {
					exit(code)
				}
			} $else {
				os.execvp(extractor, os.args[1..]) or {}
			}
		}
	}
	path := positional(args, 0) or { '.' }
	store := store_dir(args)
	if store != '' && '--out' !in args {
		// a worktree of a project in the store goes to its worktree store, which the
		// MCP server and the other commands answer from: filed under its own name, it
		// was a second project, which nothing refreshed or removed
		if found := worktree_of(store, path) {
			wt := graphify.worktree_store(graphify.worktree_stores(), found.root)
			graphify.extract_worktree_store(wt, found, os.executable()) or {
				fail('extract failed: ${err}')
			}
			println('${found.root} is a worktree of the project graph ${found.graph}')
			println('wrote ${wt}/graph.json, GRAPH_REPORT.md, manifest.json')
			return
		}
	}
	out := resolve_out(args, path)
	// parse each file in its own worker process, so one file that panics V's
	// parser is skipped (and reported) rather than aborting the whole extract.
	// Files unchanged since the last extract to `out` are reused from its
	// cache instead of being reparsed. The modules the project imports from vlib
	// and ~/.vmodules are read too, so its calls into them resolve.
	lib := if '--no-library' in args { graphify.LibraryRoots{} } else { graphify.detect_library_roots() }
	g, report := graphify.build_graph_with_library(path, os.executable(), out, lib)
	// the bundle's text is written and forgotten, so in a -prealloc build it is
	// encoded into an arena of its own; only g's counts are read after it
	$if prealloc {
		scope := unsafe { prealloc_scope_begin() }
		graphify.write_bundle(g, out, report) or { fail('write failed: ${err}') }
		unsafe { prealloc_scope_end(scope) }
	} $else {
		graphify.write_bundle(g, out, report) or { fail('write failed: ${err}') }
	}
	println('extracted ${g.symbols.len} symbols, ${g.edges.len} edges')
	if report.failed.len > 0 {
		shown := if report.failed.len > 8 { report.failed#[..8] } else { report.failed }
		mut msg := 'skipped ${report.failed.len} unparseable file(s): ' + shown.join(', ')
		if report.failed.len > 8 {
			msg += ' …'
		}
		println(msg)
	}
	if report.stale.len > 0 {
		shown := if report.stale.len > 8 { report.stale#[..8] } else { report.stale }
		mut msg := 'serving ${report.stale.len} file(s) from a stale cache (failed to reparse): ' +
			shown.join(', ')
		if report.stale.len > 8 {
			msg += ' …'
		}
		println(msg)
	}
	if report.partial.len > 0 {
		shown := if report.partial.len > 8 { report.partial#[..8] } else { report.partial }
		mut msg := '${report.partial.len} file(s) parsed with syntax errors (recovered; declarations near an error may be missing): ' +
			shown.join(', ')
		if report.partial.len > 8 {
			msg += ' …'
		}
		println(msg)
	}
	println('wrote ${out}/graph.json, GRAPH_REPORT.md, manifest.json')
}

// cmd_parse_batch is the hidden worker: parse each `path<TAB>rel` line from
// <listfile>, writing one NDJSON FileResult per file to <outfile> and flushing
// after each. If V's parser panics mid-batch, this process dies but the lines
// already flushed survive, so the parent knows exactly which file crashed.
fn C.freopen(&char, &char, &C.FILE) &C.FILE

// silence_stderr points this process's stderr at the null device.
//
// Batch workers are spawned concurrently and inherit the parent's console, so
// V's parser complaining about a script-mode file — or panicking outright on
// one, which is expected and recovered from — floods the extract log with
// pages of noise on every run. The parent detects a crashed worker from how
// many lines reached <outfile>, never from stderr, so nothing is lost.
//
// Done here rather than by redirecting the child's pipes from the parent: with
// nr_cpus() workers running at once, unread pipes fill and the child blocks on
// write, which would hang the whole extract instead of merely being noisy.
fn silence_stderr() {
	unsafe {
		C.freopen(&char(os.path_devnull.str), c'w', C.stderr)
	}
}

fn cmd_parse_batch(args []string) {
	silence_stderr()
	if args.len < 2 {
		exit(1)
	}
	lines := os.read_lines(args[0]) or { exit(1) }
	mut f := os.create(args[1]) or { exit(1) }
	for line in lines {
		parts := line.split('\t')
		if parts.len < 2 {
			f.writeln('{}') or {} // keep index alignment for empty/odd lines
			f.flush()
			continue
		}
		// Nothing from one file's parse outlives its line in <outfile>, so in a
		// -prealloc build each file allocates into its own arena, freed once
		// that line is flushed, so a batch does not keep every file's parse.
		$if prealloc {
			scope := unsafe { prealloc_scope_begin() }
			f.writeln(graphify.encode_file_result(graphify.extract_v_file_result(parts[0], parts[1]))) or {}
			f.flush()
			unsafe { prealloc_scope_end(scope) }
		} $else {
			f.writeln(graphify.encode_file_result(graphify.extract_v_file_result(parts[0], parts[1]))) or {}
			f.flush()
		}
	}
	f.close()
}

fn cmd_query(args []string) {
	text := positional(args, 0) or { fail('query: needs a search text') }
	budget := int_flag(args, '--budget') or { 2000 }
	dfs := '--dfs' in args
	g := load(args)
	out := g.query(text, budget, dfs)
	answer(out, out.starts_with('no symbols match: '))
}

fn cmd_path(args []string) {
	a := positional(args, 0) or { fail('path: needs two symbols') }
	b := positional(args, 1) or { fail('path: needs two symbols') }
	g := load(args)
	text := if routes := int_flag(args, '--routes') {
		g.path_between_routes(a, b, routes)
	} else {
		g.path_between(a, b)
	}
	answer(if text == '' { 'no path between "${a}" and "${b}"' } else { text }, text == '')
}

fn cmd_overview(args []string) {
	g := load(args)
	println(g.report())
	if !isnil(g.base.under) {
		println('(layered on the vlib of ${g.base.root}: ${g.index().base_count} more symbols, which the other commands reach)')
	}
}

fn cmd_explain(args []string) {
	node := positional(args, 0) or { fail('explain: needs a symbol') }
	g := load(args)
	out := g.explain(node)
	answer(out, out.starts_with(no_match))
}

fn cmd_neighbors(args []string) {
	node := positional(args, 0) or { fail('neighbors: needs a symbol') }
	g := load(args)
	names := g.neighbor_names(node)
	answer(if names.len == 0 { 'no neighbors of "${node}", or no such symbol' } else { names.join('\n') },
		names.len == 0)
}

fn cmd_body(args []string) {
	node := positional(args, 0) or { fail('body: needs a symbol') }
	g := load(args)
	out := g.get_body(node)
	answer(out, out.starts_with(no_match))
}

// no_match begins what explain and body answer for a symbol there is none of.
const no_match = 'no symbol matches: '

// answer prints what a lookup found; for one that found nothing, it says so on
// stderr and exits 1, so that a script can tell.
fn answer(text string, missed bool) {
	if missed {
		fail(text)
	}
	println(text)
}

fn cmd_skeleton(args []string) {
	path := positional(args, 0) or { '.' }
	g := graphify.build_graph(graphify.Options{ root: path })
	println(g.emit_skeleton())
}

fn cmd_merge(args []string) {
	paths := positionals(args)
	if paths.len < 2 {
		fail('merge-graphs: needs at least two graph.json paths')
	}
	out := str_flag(args, '--out') or { 'merged-graph.json' }
	mut labels := []string{}
	if l := str_flag(args, '--labels') {
		labels = l.split(',')
	}
	mut graphs := []graphify.Graph{}
	for p in paths {
		graphs << graphify.load_graph(p) or { fail('cannot read ${p}: ${err}') }
	}
	merged := graphify.merge_graphs(graphs, labels)
	graphify.save_graph(merged, out) or { fail('write failed: ${err}') }
	println('merged ${graphs.len} graphs -> ${merged.symbols.len} symbols, ${merged.edges.len} edges')
	println('wrote ${out}')
}

fn cmd_communities(args []string) {
	resolution := f64_flag(args, '--resolution') or { 1.0 }
	restarts := int_flag(args, '--restarts') or { graphify.default_leiden_restarts }
	g := load(args)
	idx := g.index()
	result := g.communities(resolution: resolution, restarts: restarts)
	println('${result.len} communities (resolution ${resolution}, restarts ${restarts})')
	for c in result {
		shown := if c.members.len > 6 { c.members#[..6] } else { c.members }
		mut names := []string{cap: shown.len}
		for id in shown {
			s := idx.by_id[id] or { continue }
			names << s.name
		}
		more := if c.members.len > shown.len { ' (+${c.members.len - shown.len} more)' } else { '' }
		println('- ${c.label} (${c.members.len} members): ${names.join(', ')}${more}')
	}
}

fn cmd_export(args []string) {
	format := positional(args, 0) or { fail('export: needs a format (graphml, cypher, svg, html)') }
	g := load(args)
	mut content := ''
	mut default_out := ''
	match format {
		'graphml' {
			content = g.emit_graphml()
			default_out = 'graph.graphml'
		}
		'cypher' {
			content = g.emit_cypher()
			default_out = 'graph.cypher'
		}
		'svg' {
			content = g.emit_svg()
			default_out = 'graph.svg'
		}
		'html' {
			content = g.emit_graph_html()
			default_out = 'graph.html'
		}
		else {
			fail('export: unknown format "${format}" (want graphml, cypher, svg, or html)')
		}
	}
	out := str_flag(args, '--out') or { default_out }
	os.write_file(out, content) or { fail('write failed: ${err}') }
	println('wrote ${out}')
}

// cmd_diff audits what disappeared between two extracts of the same project:
// every symbol id in <old.json> that isn't in <new.json>, grouped by file and
// (when a manifest.json sits next to <new.json>) why — a parse failure, a
// stale cache carry-forward, or a genuine change, so an expected loss (a file
// that failed to reparse) doesn't read the same as an unexplained one.
fn cmd_diff(args []string) {
	old_path := positional(args, 0) or { fail('diff: needs <old.json> and <new.json>') }
	new_path := positional(args, 1) or { fail('diff: needs <old.json> and <new.json>') }
	old := graphify.load_graph(old_path) or { fail('cannot read ${old_path}: ${err}') }
	new := graphify.load_graph(new_path) or { fail('cannot read ${new_path}: ${err}') }
	losses := graphify.diff_graphs(old, new, os.dir(new_path))
	if losses.len == 0 {
		println('no symbols disappeared between ${old_path} and ${new_path}')
		return
	}
	mut total := 0
	for loss in losses {
		total += loss.symbols.len
	}
	println('${total} symbol(s) across ${losses.len} file(s) disappeared:\n')
	for loss in losses {
		println('${loss.file} (${loss.status})')
		shown := if loss.symbols.len > 8 { loss.symbols#[..8] } else { loss.symbols }
		for s in shown {
			println('  - ${s.id} (${s.kind.str()})   // was ${s.loc()}')
		}
		if loss.symbols.len > shown.len {
			println('  … and ${loss.symbols.len - shown.len} more')
		}
		println('')
	}
}

// store_dir returns the central graph store (--store flag or GRAPHIFY_STORE
// env), or '' if none is configured.
fn store_dir(args []string) string {
	return str_flag(args, '--store') or { os.getenv('GRAPHIFY_STORE') }
}

// resolve_out picks where `extract` writes: an explicit --out, else the project's
// own directory in the central store (graphify.store_project_dir), else the default
// ./graphify-out/.
fn resolve_out(args []string, path string) string {
	if o := str_flag(args, '--out') {
		return o
	}
	store := store_dir(args)
	if store != '' {
		return graphify.store_project_dir(store, path)
	}
	return graphify.out_dir_name
}

// worktree_of is the project graph in `store` that the directory `path` is the root
// of a worktree of, as store_graph finds one; none when it is no worktree's root.
fn worktree_of(store string, path string) ?graphify.WorktreeGraph {
	project := graphify.project_for(store, path, '') or { '' }
	found := graphify.worktree_graph(store, path, project, '', '')?
	return if os.real_path(path) == os.real_path(found.root) { found } else { none }
}

// load reads the persisted graph (or builds one from cwd when the default
// ./graphify-out/graph.json is missing), as the MCP server serves it: with a central
// store, the graph of the project whose root holds the working directory, layered on
// the store's graph of the vlib it read; in another git worktree of it, the
// worktree's own graph, extracted again when the worktree has changed. `--base
// <file>` layers the graph on that graph instead. `--source-dir <dir>` (or
// GRAPHIFY_SOURCE_DIR) overrides the root the graph was extracted from, so a graph
// shared from another machine/OS resolves `body` against a local checkout.
fn load(args []string) graphify.Graph {
	store := store_dir(args)
	mut base_file := str_flag(args, '--base') or { '' }
	mut file := str_flag(args, '--graph') or { os.getenv('GRAPHIFY_GRAPH') }
	// only the default graph is built from "." when it is missing: a graph named, or
	// one looked up in a store, is the one asked for, and "." may be no project at all
	named := file != '' || store != ''
	from_store := file == '' && store != ''
	source_dir := str_flag(args, '--source-dir') or { os.getenv('GRAPHIFY_SOURCE_DIR') }
	if from_store {
		// a graph shared from another machine has no worktree here, as the MCP
		// server takes it
		found, under := store_graph(store, source_dir == '')
		file = found
		if base_file == '' {
			base_file = under
		}
	} else if file == '' {
		file = os.join_path(graphify.out_dir_name, 'graph.json')
	}
	built := !os.exists(file)
	mut g := if !built {
		graphify.load_graph(file) or { fail('cannot read ${file}: ${err}') }
	} else if from_store {
		fail('no graph in ${store} is of a project that holds ${os.getwd()}: run `graphify extract <project> --store ${store}` first')
	} else if named {
		fail('${file} not found: run `graphify extract` on the project first')
	} else {
		eprintln('note: ${file} not found, building graph from "." (run `graphify extract` to persist)')
		build_here()
	}
	shared := source_dir != ''
	if shared {
		g.root = source_dir
	}
	// a graph shared from another machine was built by another graphify, so
	// only its commit is worth comparing
	cli := if shared { '' } else { os.executable() }
	mut notes := []string{}
	// a graph just built is of the files as they are
	note := if built { '' } else { graphify.stale_note(file, g.root, cli) }
	if note != '' {
		notes << note
	}
	if base_file != '' {
		mut base := graphify.load_graph(base_file) or { fail('cannot read ${base_file}: ${err}') }
		base.cache_index()
		g = graphify.layer_graph(g, base)
		l := graphify.layer_note(file, base_file)
		if l != '' {
			notes << l
		}
		n := graphify.stale_note(base_file, base.root, cli)
		if n != '' {
			notes << 'the vlib under it: ${n}'
		}
	}
	for n in notes {
		eprintln('note: ${n}')
	}
	g.cli = true
	// built once: a command looks things up in it many times, and none changes the graph
	g.cache_index()
	return g
}

// build_here builds the graph of ".", as `extract` does, with the vlib and VMODULES
// modules it imports, so that its calls into them resolve, and a graph layered with
// --base reaches into vlib. Its cache is kept in the user's cache directory, one
// for each directory, so that the next command in it reparses only what changed.
fn build_here() graphify.Graph {
	cache := graphify.worktree_store(os.join_path(os.cache_dir(), 'graphify', 'built'), '.')
	g, _ := graphify.build_graph_with_library('.', os.executable(), cache, graphify.detect_library_roots())
	return g
}

// store_graph is the graph.json in the central `store` to answer from in the working
// directory, and the graph.json to layer it on, or '': the project graph whose root
// holds the working directory, on the graph of the vlib it read (graphify.base_for);
// in another git worktree of a graph's repository, wherever the worktree is, the
// worktree's own graph in its worktree store, extracted first when the worktree has
// changed since, unless `worktrees` is false. '' when no graph in the store is of the
// working directory.
fn store_graph(store string, worktrees bool) (string, string) {
	dir := os.getwd()
	project := graphify.project_for(store, dir, '') or { '' }
	found := graphify.worktree_graph(store, if worktrees { dir } else { '' }, project, '', '') or {
		return project, if project == '' { '' } else { graphify.base_for(store, project) or { '' } }
	}
	base := graphify.base_for(store, found.graph) or { '' }
	stores := graphify.worktree_stores()
	graphify.prune_worktree_stores(stores)
	wt := graphify.worktree_store(stores, found.root)
	wt_graph := os.join_path(wt, 'graph.json')
	if !graphify.worktree_store_current(wt, found.root) {
		eprintln('note: extracting the worktree ${found.root}...')
		graphify.extract_worktree_store(wt, found, os.executable()) or {
			// a graph extracted for the worktree before has its branch, as the MCP
			// server serves it
			if extracted_for(wt, found.root) {
				eprintln('note: the worktree ${found.root} has changed, but its graph could not be extracted again (${err}), so this is its graph from before')
				return wt_graph, base
			}
			eprintln('note: cannot extract the worktree ${found.root} (${err}), so this is the graph of the checkout, not of this branch')
			return found.graph, base
		}
	}
	return wt_graph, base
}

// extracted_for reports whether the worktree `store` holds a graph extracted from
// the worktree rooted at `root`.
fn extracted_for(store string, root string) bool {
	if !os.exists(os.join_path(store, 'graph.json')) {
		return false
	}
	m := graphify.load_manifest(os.join_path(store, 'manifest.json')) or { return false }
	return os.real_path(m.root) == os.real_path(root)
}

// --- tiny arg helpers ---

// value_flags are the flags followed by a value.
const value_flags = ['--budget', '--graph', '--base', '--source-dir', '--out', '--store', '--labels',
	'--resolution', '--restarts', '--routes', '--depth']

// check_values fails on a flag of value_flags with no value after it, which would
// otherwise go unread: `overview --store` read no store.
fn check_values(args []string) {
	for i, a in args {
		if a in value_flags && (i + 1 == args.len || args[i + 1].starts_with('--')) {
			fail('${a} needs a value')
		}
	}
}

// positionals returns every arg that is not a recognized flag or that
// flag's value, in order.
fn positionals(args []string) []string {
	mut out := []string{}
	for i := 0; i < args.len; i++ {
		a := args[i]
		if a.starts_with('--') {
			if a in value_flags {
				i++ // skip the flag's value
			}
			continue
		}
		out << a
	}
	return out
}

fn positional(args []string, n int) ?string {
	all := positionals(args)
	return if n < all.len { all[n] } else { none }
}

fn str_flag(args []string, name string) ?string {
	for i, a in args {
		if a == name && i + 1 < args.len {
			return args[i + 1]
		}
	}
	return none
}

fn int_flag(args []string, name string) ?int {
	v := str_flag(args, name) or { return none }
	return v.int()
}

fn f64_flag(args []string, name string) ?f64 {
	v := str_flag(args, name) or { return none }
	return v.f64()
}

@[noreturn]
fn fail(msg string) {
	eprintln(msg)
	exit(1)
}
