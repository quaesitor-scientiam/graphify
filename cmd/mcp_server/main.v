module main

// graphify MCP server — speaks MCP over stdio through V's mcp module, the
// transport Claude Code uses for local MCP servers. It loads a persisted
// graph.json once and exposes graph traversal as tools, so the model queries
// the graph instead of re-reading source files.
//
//   v run cmd/mcp_server [graphify-out/graph.json] [source-dir] [--projects <dir>]
//
// The directory is not named `mcp`, like the module it imports, so that `import mcp`
// below can only mean vlib's.
//
// Tools: query_graph, get_node, get_neighbors, shortest_path, get_body, overview.
//
// With --projects, a directory of project graphs (`extract --store`), it serves the
// project whose root holds its working directory, layered on the graph it was given
// (the V tree's), so that a traversal from the project carries on into vlib
// (graphify.layer_graph, FUTURE_WORK.md §11); elsewhere it serves that graph alone.
//
// Started in a git worktree of a project, or of the V tree, it extracts the
// worktree's own graph in the background, with the graphify beside it, into a store
// of its own (graphify.worktree_store) seeded with the checkout's cache, and serves
// that graph in place of the checkout's once it is there; the checkout's until
// then. It extracts again when the worktree has changed since, so that the graph
// has the branch's edits (FUTURE_WORK.md §11).
//
// It reloads a graph when its graph.json changes on disk (an extract publishes
// it atomically), and a tool result starts with a note when the graph looks
// out of date (graphify.stale_note).
//
// Each session's server relays its tool calls to one daemon, which reads the base
// graph once for every session (daemon.v); without one it reads the graphs itself.
import os
import net.unix
import net.urllib
import sync
import time
import x.json2
import mcp
import graphify

// Served is what the tools answer from: `g`, the graph served, and when it is a
// project layered on the base graph, the project's own graph, whose report the
// overview is.
struct Served {
	g       graphify.Graph
	project graphify.Graph
	layered bool
}

// root is the root of the graph served: the project's, when it is layered.
fn (s Served) root() string {
	return if s.layered { s.project.root } else { s.g.root }
}

// Config is how the server was started: the base graph, the store of project
// graphs, and the source directory that stands in for the base's root.
struct Config {
	graph_path   string
	projects_dir string
	src_dir      string
	base_root    string
	cli          string
}

// App is what the tools answer from for one session's directory, and where it
// comes from: the base graph read from `base_path`, the project's graph from
// `project_path`, and the worktree of the session's directory, `here`. Each tool
// call brings it up to date (refresh). Base graphs come from `bases`, which the
// daemon shares between the sessions it serves (daemon.v).
@[heap]
struct App {
	Config
mut:
	bases         &BaseCache = unsafe { nil }
	here          string
	project_path  string
	wt            Worktree
	base          graphify.Graph
	base_path     string
	served        Served
	stamp         string
	project_stamp string
	note          string
	note_at       i64
	used_at       i64
	// the daemon's lock its tool calls run under, let go of while one waits for the
	// worktree's extract (wait_extract); nil without a daemon
	held &sync.Mutex = unsafe { nil }
}

// BaseCache holds the base graphs read, each indexed once, by the graph.json it was
// read from: the V tree's, and a worktree's of it. A copy of a graph shares its
// index, so each session's App and each layered graph on it use the one index.
@[heap]
struct BaseCache {
mut:
	graphs map[string]CachedBase
}

struct CachedBase {
	g     graphify.Graph
	stamp string
}

// get is the graph at `path` (with its root replaced by `src_dir` when set),
// read again only when its graph.json has changed since.
fn (mut b BaseCache) get(path string, src_dir string) !graphify.Graph {
	key := '${path}\n${src_dir}'
	stamp := file_stamp(path)
	if c := b.graphs[key] {
		if c.stamp == stamp {
			return c.g
		}
		b.graphs.delete(key)
	}
	mut g := load(path, src_dir)!
	g.cache_index()
	b.graphs[key] = CachedBase{
		g:     g
		stamp: stamp
	}
	return g
}

// keep drops each graph no path in `used` names.
fn (mut b BaseCache) keep(used map[string]bool) {
	for key in b.graphs.keys() {
		if key.all_before('\n') !in used {
			b.graphs.delete(key)
		}
	}
}

fn main() {
	mut positional := []string{}
	mut projects_dir := ''
	mut daemon := false
	for i := 1; i < os.args.len; i++ {
		if os.args[i] == '--projects' && i + 1 < os.args.len {
			projects_dir = os.args[i + 1]
			i++
			continue
		}
		if os.args[i] == '--daemon' {
			daemon = true
			continue
		}
		positional << os.args[i]
	}
	graph_path := if positional.len > 0 {
		positional[0]
	} else {
		os.join_path(graphify.out_dir_name, 'graph.json')
	}
	// optional 2nd arg / GRAPHIFY_SOURCE_DIR: override the extraction root so a
	// graph shared from another machine resolves get_body against local source.
	src_dir := if positional.len > 1 { positional[1] } else { os.getenv('GRAPHIFY_SOURCE_DIR') }
	cfg := Config{
		graph_path:   graph_path
		projects_dir: projects_dir
		src_dir:      src_dir
		base_root:    if m := graphify.load_manifest(os.join_path(os.dir(graph_path),
			'manifest.json'))
		{
			m.root
		} else {
			''
		}
		// a shared graph was built by another machine's graphify: compare commits only
		cli:          if src_dir != '' { '' } else { graphify.cli_beside(server_exe()) }
	}
	if daemon {
		run_daemon(cfg)
		return
	}
	// the session's directory: where the server was started until the client says
	// otherwise (ask_roots)
	mut sess := &Session{
		cfg:  cfg
		here: os.getwd()
	}
	// one daemon answers for every session (daemon.v); without one, this server
	// reads the graphs itself
	if daemon_enabled() {
		sess.remote = connect_daemon(cfg) or { unsafe { nil } }
	}
	if isnil(sess.remote) {
		sess.app = new_app(cfg, sess.here, sess.bases) or {
			eprintln('graphify-mcp: ${err}')
			exit(1)
		}
	}

	mut server := mcp.new_server(
		name:                 'graphify'
		version:              '0.0.1'
		notification_handler: fn [sess] (ctx mcp.Context, method string, _ string) {
			// the client's roots, after the handshake and when they change: asked
			// from another thread, since the read loop must go on to read the answer
			if method in roots_notifications && caps_have_roots(ctx.client_capabilities) {
				spawn ask_roots(ctx, sess.dirs)
			}
		}
	)
	for t in tool_list() {
		name := t.name
		server.add_tool(t, fn [mut sess, name] (ctx mcp.Context, arguments string) !mcp.ToolResult {
			return sess.call(ctx, name, arguments)
		}) or { panic(err) }
	}
	// reading the graph leaves as much garbage again: let it go before the first
	// tool call adds its own, which would grow the heap past it
	gc_collect()
	server.serve_stdio() or {
		eprintln('graphify-mcp: ${err}')
		exit(1)
	}
}

// new_app reads what the tools answer from for the session's directory `dir`.
fn new_app(cfg Config, dir string, bases &BaseCache) !&App {
	mut project_path := graphify.project_for(cfg.projects_dir, dir, cfg.base_root) or { '' }
	// a worktree's extract starts before the base graph is read, which takes longer
	// than a project's extract, so that the worktree's graph is the first one served
	mut wt := Worktree{}
	if cfg.src_dir == '' {
		wt = start_worktree(cfg.projects_dir, dir, project_path, cfg.graph_path, cfg.base_root)
	}
	// Each graph.json's stamp is taken before it is read: one an extract replaces
	// while it is read then differs from the stamp, and refresh reads it again. A
	// stamp taken after the read would be the new file's, and the old graph read
	// would be served until the file changed once more.
	mut b := unsafe { bases }
	mut base_path := if wt.ready && wt.graph == cfg.graph_path { wt.path } else { cfg.graph_path }
	mut stamp := file_stamp(base_path)
	mut base := b.get(base_path, if base_path == cfg.graph_path { cfg.src_dir } else { '' }) or {
		return error('cannot load ${base_path}: ${err}')
	}
	if wt.poll() && wt.graph == cfg.graph_path {
		wt_stamp := file_stamp(wt.path)
		if g := b.get(wt.path, '') {
			base = g
			base_path = wt.path
			stamp = wt_stamp
		}
	}
	if wt.ready && wt.graph != cfg.graph_path {
		project_path = wt.path
	}
	// mtime has one-second resolution, so the size is compared as well
	project_stamp := if project_path != '' { file_stamp(project_path) } else { '' }
	served := serve(base, project_path)
	return &App{
		Config:        cfg
		bases:         bases
		here:          dir
		project_path:  project_path
		wt:            wt
		base:          base
		base_path:     base_path
		served:        served
		stamp:         stamp
		project_stamp: project_stamp
		note:          notes(base_path, project_path, served, cfg.cli)
		note_at:       time.now().unix()
		used_at:       time.now().unix()
	}
}

// Session is one client's: the session's directory, from the client's roots, and
// either the daemon that answers for it (`remote`) or the App this server answers
// from itself.
@[heap]
struct Session {
	cfg Config
mut:
	here   string
	remote &unix.StreamConn = unsafe { nil }
	// what the daemon sent after the last answer it read
	pending []u8
	app     &App = unsafe { nil }
	// the base graphs this server reads itself, and the Apps of the folders its tool
	// calls name (folder_of), when there is no daemon
	bases   &BaseCache = &BaseCache{}
	folders &Daemon    = unsafe { nil }
	// the session's directory, from the client's roots (ask_roots): the latest only
	dirs chan string = chan string{cap: 1}
	// whether a 2026-07-28 client was asked for its roots, which it is once
	roots_asked bool
}

// call runs the tool `name` for the session's directory.
fn (mut s Session) call(ctx mcp.Context, name string, arguments string) !mcp.ToolResult {
	// A 2026-07-28 client has no session to be asked for its roots in: the first
	// tool call asks, and the client calls again with them (MRTR).
	if res := ctx.take_roots_result('roots') {
		if res.roots.len > 0 {
			if dir := dir_of_uri(res.roots[0].uri) {
				s.move_to(dir)
			}
		}
	} else if ctx.protocol_version == mcp.protocol_version_2026_07_28 && !s.roots_asked
		&& caps_have_roots(ctx.client_capabilities) {
		s.roots_asked = true
		return ctx.require_roots('roots')
	}
	mut dir := ''
	if s.dirs.try_pop(mut dir) == .success {
		s.move_to(dir)
	}
	text, is_error := s.answer(name, arguments)
	return mcp.ToolResult{
		content:  '[${mcp.text_content(text)}]'
		is_error: is_error
	}
}

// move_to takes `dir` for the session's directory.
fn (mut s Session) move_to(dir string) {
	s.here = dir
	if !isnil(s.app) {
		s.app.move_to(dir)
	}
}

// answer is the daemon's answer, or this server's own when there is no daemon to
// ask: one that went away is started again once, and then this server reads the
// graphs itself.
fn (mut s Session) answer(name string, arguments string) (string, bool) {
	if !isnil(s.remote) {
		if text, is_error := s.ask(name, arguments) {
			return text, is_error
		}
		s.remote = connect_daemon(s.cfg) or { unsafe { nil } }
		if !isnil(s.remote) {
			if text, is_error := s.ask(name, arguments) {
				return text, is_error
			}
		}
		eprintln('graphify-mcp: no daemon to answer; reading the graphs here')
		s.remote = unsafe { nil }
	}
	folder := folder_of(arguments) or { return err.msg(), true }
	if folder != '' {
		if isnil(s.folders) {
			s.folders = &Daemon{
				cfg:   s.cfg
				bases: s.bases
			}
		}
		s.folders.drop_idle()
		return s.folders.call(s.here, name, arguments)
	}
	if isnil(s.app) {
		s.app = new_app(s.cfg, s.here, s.bases) or {
			return 'graphify-mcp: ${err}', true
		}
	}
	return s.app.answer(name, arguments)
}

// answer brings the App up to date and runs the tool `name` on it.
fn (mut app App) answer(name string, arguments string) (string, bool) {
	app.used_at = time.now().unix()
	app.refresh()
	app.wait_stale(extract_wait)
	args := (json2.decode[json2.Any](arguments) or { json2.null }).as_map()
	mut text, is_error := tool_text(name, args, app.served)
	// what was looked up may be what changed in the worktree, which is being extracted
	// again: the command line extracts before it answers, so wait for the extract, a
	// while, and look in the graph it publishes. A function just written was not found.
	if !is_error && app.wt.running && missed(name, text) && app.wait_extract(extract_wait) {
		app.refresh()
		text, is_error = tool_text(name, args, app.served)
	}
	return with_note(text, is_error, join_notes(app.wt.note(), app.note))
}

// answer_for is the answer for a tool call that names the folder whose graph is
// rooted at `root`, this App's directory: that graph, a worktree's once the extract
// running is done, for which it waits up to `timeout`, or an error; never another
// root's graph, nor one from before a change it has seen in the worktree, which it
// looks for once more after the wait and not again. The answer's first line is the
// root of the graph.
fn (mut app App) answer_for(root string, timeout time.Duration, name string, arguments string) (string, bool) {
	app.used_at = time.now().unix()
	app.refresh()
	if app.wt.running && app.wait_extract(timeout) {
		app.refresh()
	}
	if app.wt.running {
		return 'folder: the graph of ${root} is still being extracted; call again', true
	}
	if app.wt.failed != '' {
		return 'folder: the graph of ${root} could not be extracted: ${app.wt.failed}', true
	}
	if os.real_path(app.served.root()) != root {
		return 'folder: the graph of ${root} could not be extracted or read; the server has that of ${app.served.root()}', true
	}
	args := (json2.decode[json2.Any](arguments) or { json2.null }).as_map()
	text, is_error := tool_text(name, args, app.served)
	noted, _ := with_note(text, is_error, app.note)
	return with_folder(noted, is_error, root)
}

// with_folder puts which folder's graph it is before the tool's answer `text`.
fn with_folder(text string, is_error bool, root string) (string, bool) {
	if is_error {
		return text, is_error
	}
	return '(folder: this is the graph of ${root})\n\n${text}', false
}

// wait_extract waits up to `timeout` for the worktree's extract to finish, and
// reports whether it did. Its outcome stays in `done` for poll to take, as refresh
// does. The daemon's lock is let go of between looks, so that the other sessions'
// tool calls are answered meanwhile, and one in this directory may take the outcome
// first: the extract is then done as well. The App is in use all the while, not idle
// since the call began: a wait longer than daemon_idle() would see it dropped.
fn (mut app App) wait_extract(timeout time.Duration) bool {
	deadline := time.now().add(timeout)
	for app.wt.running && app.wt.done.len == 0 {
		if time.now() >= deadline {
			return false
		}
		app.used_at = time.now().unix()
		if isnil(app.held) {
			time.sleep(100 * time.millisecond)
		} else {
			mut held := app.held
			held.unlock()
			time.sleep(100 * time.millisecond)
			held.lock()
		}
	}
	return true
}

// wait_stale waits up to `timeout` for the worktree's extract when the graph served
// is one from before graphify or V was updated, as after an update and a restart,
// and serves the graph it publishes: that graph's answers, not the old one's with
// a note that it is out of date. Once one lookup has waited, the others do not.
fn (mut app App) wait_stale(timeout time.Duration) {
	if !app.wt.stale {
		return
	}
	if app.wt.running && app.wait_extract(timeout) {
		app.refresh()
	}
	app.wt.stale = false
}

// extract_wait bounds how long a lookup that found nothing waits for the worktree's
// extract (App.answer): a vlang worktree's takes about 20 s with its cache.
const extract_wait = 30 * time.second

// folder_wait bounds how long a call that names a folder waits for its graph
// (App.answer_for).
const folder_wait = 90 * time.second

// missed reports whether `text`, the tool `name`'s answer, is that it found nothing.
fn missed(name string, text string) bool {
	return match name {
		'get_node', 'get_body' { text.starts_with('no symbol matches: ') }
		'query_graph' { text.starts_with('no symbols match: ') }
		'get_neighbors' { text == no_neighbors }
		'shortest_path' { text == no_path }
		else { false }
	}
}

// move_to picks the project and the worktree again for `dir`, the session's
// directory; the next refresh reads what changed and serves it.
fn (mut app App) move_to(dir string) {
	if os.real_path(dir) == os.real_path(app.here) {
		return
	}
	app.here = dir
	eprintln('graphify-mcp: the session is in ${dir}')
	app.project_path = graphify.project_for(app.projects_dir, dir, app.base_root) or { '' }
	app.wt = Worktree{}
	was_base := app.base_path
	app.base_path = app.graph_path
	if app.src_dir == '' {
		app.wt = start_worktree(app.projects_dir, dir, app.project_path, app.graph_path,
			app.base_root)
		if app.wt.ready {
			if app.wt.graph == app.graph_path {
				app.base_path = app.wt.path
			} else {
				app.project_path = app.wt.path
			}
		}
	}
	// the base only when it is another graph.json
	if app.base_path != was_base {
		app.stamp = ''
	}
	app.project_stamp = ''
}

// refresh serves the worktree's graph once it is there, and a graph.json a
// re-extract replaced, and looks again whether the graph is out of date.
fn (mut app App) refresh() {
	if app.wt.root != '' {
		// the worktree's graph is there now: serve it in place of the checkout's
		if app.wt.poll() {
			// only the graph replaced is read again
			if app.wt.graph == app.graph_path {
				app.base_path = app.wt.path
				app.stamp = ''
			} else {
				app.project_path = app.wt.path
				app.project_stamp = ''
			}
		}
		app.wt.refresh()
	}
	// a re-extract replaced a graph.json: serve the new graph
	now_stamp := file_stamp(app.base_path)
	now_project := if app.project_path != '' { file_stamp(app.project_path) } else { '' }
	if now_stamp != app.stamp || now_project != app.project_stamp {
		if now_stamp != app.stamp {
			if fresh := app.bases.get(app.base_path, if app.base_path == app.graph_path {
				app.src_dir
			} else {
				''
			})
			{
				app.base = fresh
			}
		}
		// the graph served before is let go first, so that the new one can take
		// its memory: a worktree's is served again after each change
		app.served = Served{}
		gc_collect()
		app.served = serve(app.base, app.project_path)
		app.stamp = now_stamp
		app.project_stamp = now_project
		app.note_at = 0
	}
	// the checkout moves on its own; look again at most once a minute
	if time.now().unix() - app.note_at >= 60 {
		app.note = notes(app.base_path, app.project_path, app.served, app.cli)
		app.note_at = time.now().unix()
	}
}

fn file_stamp(path string) string {
	return '${os.file_last_mod_unix(path)}:${os.file_size(path)}'
}

// load reads the graph, with its root replaced by `src_dir` when one is given.
fn load(graph_path string, src_dir string) !graphify.Graph {
	mut g := graphify.load_graph(graph_path)!
	if src_dir != '' {
		g.root = src_dir
	}
	eprintln('graphify-mcp: loaded ${g.symbols.len} symbols from ${graph_path}')
	return g
}

// serve is the graph to answer from: the project at `project_path` layered on
// `base`, or `base` alone when there is no project, or it can't be read.
fn serve(base graphify.Graph, project_path string) Served {
	// each tool call uses the graph's index: build it once, for the graph served
	if project_path == '' {
		mut alone := base
		alone.cache_index()
		return Served{
			g: alone
		}
	}
	project := load(project_path, '') or {
		eprintln('graphify-mcp: cannot load ${project_path}: ${err}; serving the base graph alone')
		mut alone := base
		alone.cache_index()
		return Served{
			g: alone
		}
	}
	mut g := graphify.layer_graph(project, base)
	g.cache_index()
	eprintln('graphify-mcp: layered ${project_path} on the base graph: ${g.index().base_count} vlib symbols under it')
	return Served{
		g:       g
		project: project
		layered: true
	}
}

// notes is the stale note of each graph served, the project's and the base's, and
// whether the vlib layered under a project is the one it read (graphify.layer_note).
fn notes(graph_path string, project_path string, served Served, cli string) string {
	mut out := []string{}
	if served.layered {
		n := graphify.stale_note(project_path, served.project.root, cli)
		if n != '' {
			out << 'the project: ${n}'
		}
		l := graphify.layer_note(project_path, graph_path)
		if l != '' {
			out << l
		}
	}
	root := if served.layered { served.g.base.root } else { served.g.root }
	n := graphify.stale_note(graph_path, root, cli)
	if n != '' {
		out << if served.layered { 'the vlib under it: ${n}' } else { n }
	}
	return sentences(out)
}

// folder_of is the `folder` a tool call's `arguments` name, '' when they name none, and
// an error when it is no full path of a local directory. On Windows that is a drive, a
// colon and a separator: every other form is relative to something of the server's, or
// may be a network path, and only looking at one can send the user's credentials to it.
fn folder_of(arguments string) !string {
	args := (json2.decode[json2.Any](arguments) or { json2.null }).as_map()
	folder := args['folder'] or { return '' }
	if folder is json2.Null {
		return ''
	}
	if folder !is string {
		return error('folder: not a string; give a full path, or leave it out')
	}
	path := folder.str()
	full := $if windows {
		path.len > 2 && path[0].is_letter() && path[1] == `:` && path[2] in [`\\`, `/`]
	} $else {
		path.starts_with('/')
	}
	if !full {
		return error('folder: `${path}` is not a full local path; give one, or leave it out')
	}
	return path
}

// covered_root is the root of the graph that answers for `folder`: the place of the
// project's root, or the base's, in the worktree that holds it, or in their own
// checkout. An error, which lists the roots there are, when the folder is not there,
// none of them holds it, or a repository or worktree of its own does, that is none of
// theirs or that git can't tell of, inside one that is.
fn covered_root(cfg Config, folder string) !string {
	if cfg.src_dir != '' {
		return error('folder: this server answers from a shared graph, of no local folder')
	}
	if !os.is_dir(folder) {
		return error('folder: ${folder} is not a directory; ${roots_text(cfg)}')
	}
	here := os.real_path(folder)
	project := graphify.project_for(cfg.projects_dir, here, cfg.base_root) or { '' }
	mut root := ''
	if found := graphify.worktree_graph(cfg.projects_dir, here, project, cfg.graph_path, cfg.base_root) {
		root = os.real_path(found.root)
	} else if project != '' {
		m := graphify.load_manifest(os.join_path(os.dir(project), 'manifest.json')) or {
			graphify.Manifest{}
		}
		root = if m.root == '' { '' } else { os.real_path(m.root) }
	} else if cfg.base_root != '' {
		root = os.real_path(cfg.base_root)
	}
	if root == '' || !graphify.path_holds(root, here) {
		return error('folder: no graph here is of ${folder}; ${roots_text(cfg)}')
	}
	mut dir := here
	for dir.len > root.len {
		if os.exists(os.join_path(dir, '.git')) {
			return error('folder: ${dir} is a repository or worktree of its own, and no graph here is of it; ${roots_text(cfg)}')
		}
		dir = os.dir(dir)
	}
	return root
}

// roots_text says which roots a `folder` can be in.
fn roots_text(cfg Config) string {
	mut roots := []string{}
	if cfg.base_root != '' {
		roots << cfg.base_root
	}
	if cfg.projects_dir != '' {
		for name in os.ls(cfg.projects_dir) or { []string{} } {
			m := graphify.load_manifest(os.join_path(cfg.projects_dir, name, 'manifest.json')) or {
				continue
			}
			if m.root != '' && m.root !in roots
				&& os.exists(os.join_path(cfg.projects_dir, name, 'graph.json')) {
				roots << m.root
			}
		}
	}
	return 'the graphs here are of these, and of their git worktrees: ${roots.join(', ')}'
}

// with_note puts `note` before the tool's answer `text`, when it is set.
fn with_note(text string, is_error bool, note string) (string, bool) {
	if is_error || note == '' {
		return text, is_error
	}
	return '(note: ${note})\n\n${text}', false
}

// what get_neighbors and shortest_path answer when they find nothing
const no_neighbors = '(no neighbors / unknown node)'
const no_path = '(no path)'

// tool_text runs one tool and returns its text, and whether it is a tool error the
// client should surface rather than treat as an answer. The note goes first in the
// result (with_note).
fn tool_text(name string, args map[string]json2.Any, served Served) (string, bool) {
	g := served.g
	mut str_args := map[string]string{}
	for k, v in args {
		if v is string {
			str_args[k] = v
		}
	}
	missing := graphify.missing_tool_arg(name, str_args)
	if missing != '' {
		return missing, true
	}
	text := match name {
		'query_graph' {
			budget := if 'budget' in args { (args['budget'] or { json2.null }).int() } else { 2000 }
			dfs := if 'dfs' in args { (args['dfs'] or { json2.null }).bool() } else { false }
			g.query((args['text'] or { json2.null }).str(), budget, dfs)
		}
		'get_node' {
			g.explain((args['node'] or { json2.null }).str())
		}
		'get_body' {
			g.get_body((args['node'] or { json2.null }).str())
		}
		'overview' {
			if served.layered {
				// the project's own report: vlib's counts and hubs would drown it
				'${served.project.report()}\n(layered on the vlib of ${g.base.root}: ${g.index().base_count} more symbols, which the other tools reach)'
			} else {
				g.report()
			}
		}
		'get_neighbors' {
			names := g.neighbor_names((args['node'] or { json2.null }).str())
			if names.len == 0 {
				no_neighbors
			} else {
				names.join('\n')
			}
		}
		'shortest_path' {
			a := (args['a'] or { json2.null }).str()
			b := (args['b'] or { json2.null }).str()
			path := if 'routes' in args {
				g.path_between_routes(a, b, (args['routes'] or { json2.null }).int())
			} else {
				g.path_between(a, b)
			}
			if path == '' {
				no_path
			} else {
				path
			}
		}
		else {
			'unknown tool: ${name}'
		}
	}
	return text, false
}

// --- MCP metadata ---

fn tool_list() []mcp.Tool {
	return [
		tool('query_graph',
			'Traverse the code graph from symbols matching a search text, breadth-first (or depth-first), returning a token-bounded body-less view with file:line locations. Use this instead of reading whole files.', schema({
			'text':   prop('string',
				'search text; seeds the traversal from matching symbol names/signatures')
			'budget': prop('integer', 'approximate token budget for the result (default 2000)')
			'dfs':    prop('boolean', 'walk depth-first instead of breadth-first (default false)')
		}, ['text'])),
		tool('get_node',
			'Summarize one symbol: signature, location, and its relationships (defines/defined-in, references/referenced-by, embeds, calls/called-by) — each with file:line, but a defining module with the declaring file, where the graph has it, and no line. For a field, also who changes it and who reads it, with the lines.', schema({
			'node': prop('string', 'symbol name or id')
		}, ['node'])),
		tool('get_body',
			'Return the source of ONE declaration by name, read by line range — fetch a single function/struct/const instead of reading the whole file. A C. function or type alias that several files declare returns each declaration.', schema({
			'node': prop('string', 'symbol name or id')
		}, ['node'])),
		tool('overview',
			'A COMPACT summary: file/symbol/edge counts, symbols by kind, and the most-connected symbols with file:line. Small — orient with this, then query_graph/get_node to drill in. Not a full dump.', schema(map[string]json2.Any{},
			[]string{})),
		tool('get_neighbors',
			'List the names of all symbols directly linked to a symbol (calls, callers, defines, imports).', schema({
			'node': prop('string', 'symbol name or id')
		}, ['node'])),
		tool('shortest_path', 'How a reaches b: how many chains of calls lead from a to b, none needing builds that contradict each other, and the 5 shortest (`routes` for more), those of the default build first, each call with its line and the build it needs where not every build has it (or those from b to a, when only that way has one); with no chain of calls, the shortest link through any relation.', schema({
			'a':      prop('string', 'start symbol name or id')
			'b':      prop('string', 'goal symbol name or id')
			'routes': prop('integer', 'how many chains of calls to list (default 5, at most 50)')
		}, ['a', 'b'])),
	]
}

// --- json2 builders ---

fn jstr(s string) json2.Any {
	return json2.Any(s)
}

fn jobj(m map[string]json2.Any) json2.Any {
	return json2.Any(m)
}

fn jarr(a []json2.Any) json2.Any {
	return json2.Any(a)
}

fn prop(typ string, desc string) json2.Any {
	return jobj({
		'type':        jstr(typ)
		'description': jstr(desc)
	})
}

// schema is a tool's input schema, with the `folder` each tool takes (folder_of).
fn schema(props map[string]json2.Any, required []string) json2.Any {
	mut all := props.clone()
	all['folder'] = prop('string',
		'full path of a folder, such as a git worktree, to answer from the graph of; that of the folder the session is in if left out')
	mut req := []json2.Any{}
	for r in required {
		req << jstr(r)
	}
	return jobj({
		'type':       jstr('object')
		'properties': jobj(all)
		'required':   jarr(req)
	})
}

fn tool(name string, desc string, input_schema json2.Any) mcp.Tool {
	return mcp.Tool{
		name:         name
		description:  desc
		input_schema: input_schema.json_str()
	}
}

// Worktree is the git worktree this server was started in, when it is another
// worktree of a graph's repository: `graph`, the checkout's graph.json; `root`,
// the graph's root in the worktree; `path`, the graph.json its own graph is
// extracted to. An extract runs in the background, and `done` has its outcome.
// `stale` is set while the graph served from the start is one extracted before
// graphify or V was updated, until a lookup has waited for the extract (App.wait_stale).
struct Worktree {
	graph string
	root  string
	path  string
	cli   string
mut:
	ready    bool
	running  bool
	failed   string
	stale    bool
	state    string
	state_at i64
	done     chan string
}

// start_worktree finds the worktree `dir`, the session's directory, is in (graphify.worktree_graph)
// and starts extracting its graph; a Worktree with no root when there is none, or
// no graphify beside this server to extract it with. A graph a server extracted for
// the worktree before is served from the start, while it is extracted again; one
// from before graphify or V was updated only once the lookups have waited for that
// extract (App.wait_stale).
fn start_worktree(projects_dir string, dir string, project_path string, graph_path string, base_root string) Worktree {
	stores := graphify.worktree_stores()
	graphify.prune_worktree_stores(stores)
	found := graphify.worktree_graph(projects_dir, dir, project_path, graph_path, base_root) or {
		return Worktree{}
	}
	cli := graphify.cli_beside(server_exe())
	if !os.exists(cli) {
		eprintln('graphify-mcp: ${found.root} is a worktree, but there is no ${cli} to extract it with')
		return Worktree{}
	}
	store := graphify.worktree_store(stores, found.root)
	graphify.seed_worktree_store(store, found.graph) or {
		eprintln('graphify-mcp: cannot make ${store}: ${err}')
		return Worktree{}
	}
	path := os.join_path(store, 'graph.json')
	mut wt := Worktree{
		graph: found.graph
		root:  found.root
		path:  path
		cli:   cli
		done:  chan string{cap: 1}
	}
	if m := graphify.load_manifest(os.join_path(store, 'manifest.json')) {
		wt.ready = os.exists(path) && os.real_path(m.root) == os.real_path(found.root)
	}
	wt.stale = wt.ready && graphify.stale_note(path, found.root, cli) != ''
	wt.extract()
	return wt
}

// extract starts extracting the worktree's graph in the background, after taking
// the worktree's state, so that a change made while it runs is extracted after it.
fn (mut wt Worktree) extract() {
	wt.state = graphify.worktree_state(wt.root)
	wt.state_at = time.now().unix()
	wt.running = true
	eprintln('graphify-mcp: extracting the worktree ${wt.root}')
	spawn extract_worktree(wt.cli, wt.root, os.dir(wt.path), wt.state, wt.done)
}

// extract_worktree runs `graphify extract` on the worktree into `store`, saving
// `state` with it for the command line (graphify.extract_worktree_at), and sends ''
// when it published the graph, or what went wrong.
fn extract_worktree(cli string, root string, store string, state string, done chan string) {
	graphify.extract_worktree_at(store, root, cli, state) or {
		done <- err.msg()
		return
	}
	done <- ''
}

// poll takes the outcome of the extract running, when it is done, and reports
// whether the worktree's graph has just come: the first that is there, to be served
// in place of the checkout's. A graph published again is reloaded as any is.
fn (mut wt Worktree) poll() bool {
	if !wt.running {
		return false
	}
	mut msg := ''
	if wt.done.try_pop(mut msg) != .success {
		return false
	}
	wt.running = false
	wt.failed = msg
	if msg != '' {
		eprintln('graphify-mcp: cannot extract the worktree ${wt.root}: ${msg}')
		return false
	}
	eprintln('graphify-mcp: extracted the worktree ${wt.root}')
	came := !wt.ready
	wt.ready = true
	return came
}

// refresh extracts the worktree again when it has changed since the last extract
// started, looking at most every two seconds; never while one runs.
fn (mut wt Worktree) refresh() {
	if wt.running || time.now().unix() - wt.state_at < 2 {
		return
	}
	wt.state_at = time.now().unix()
	if graphify.worktree_state(wt.root) != wt.state {
		wt.extract()
	}
}

// note says what the graph served is to the worktree: the checkout's, until the
// worktree's own is there; the worktree's from before a change, while it is
// extracted again; '' once it is up to date.
fn (wt Worktree) note() string {
	if wt.root == '' {
		return ''
	}
	checkout := os.dir(wt.graph)
	if !wt.ready {
		if wt.failed != '' {
			return 'the graph of this worktree, ${wt.root}, could not be extracted (${wt.failed}), so this is the graph of the checkout in ${checkout}, not of this branch'
		}
		return 'the graph of this worktree, ${wt.root}, is being extracted; until it is there, this is the graph of the checkout in ${checkout}, not of this branch'
	}
	if wt.running {
		return 'the worktree has changed since its graph was extracted; it is being extracted again'
	}
	if wt.failed != '' {
		return 'the worktree has changed, but its graph could not be extracted again (${wt.failed})'
	}
	return ''
}

// join_notes joins the notes that are set.
fn join_notes(a string, b string) string {
	return sentences([a, b])
}

// sentences joins the notes that are set, each ended as a sentence, so that one
// does not run on into the next; each after the first begins with a capital letter.
fn sentences(notes []string) string {
	mut out := []string{}
	for n in notes {
		if n != '' {
			ended := if n.ends_with('.') { n } else { '${n}.' }
			out << if out.len > 0 { ended.capitalize() } else { ended }
		}
	}
	return out.join(' ')
}

// roots_notifications are the client's notifications after which it is asked for
// its roots: the end of the handshake, and the roots changing.
const roots_notifications = ['notifications/initialized', 'notifications/roots/list_changed']

// roots_timeout bounds waiting for the client's answer to roots/list.
const roots_timeout = 10 * time.second

// ask_roots asks the client for its roots and sends the session's directory, its
// first root, on `dirs`, where the next tool call takes it.
fn ask_roots(ctx mcp.Context, dirs chan string) {
	res := ctx.list_roots(roots_timeout) or { return }
	if res.roots.len == 0 {
		return
	}
	dir := dir_of_uri(res.roots[0].uri) or { return }
	// only the latest is wanted
	mut old := ''
	dirs.try_pop(mut old)
	dirs.try_push(dir)
}

// caps_have_roots reports whether the client's capabilities, a JSON object, say it
// can list its roots.
fn caps_have_roots(caps string) bool {
	any := json2.decode[json2.Any](caps) or { return false }
	return 'roots' in any.as_map()
}

// dir_of_uri is the local directory a `file://` URI names, percent-decoded, with
// the slash before a Windows drive left out; none when it names no directory.
fn dir_of_uri(uri string) ?string {
	if !uri.starts_with('file://') {
		return none
	}
	mut path := urllib.path_unescape(uri['file://'.len..]) or { return none }
	if path.len > 2 && path[0] == `/` && path[2] == `:` {
		path = path[1..]
	}
	return if os.is_dir(path) { path } else { none }
}
