module graphify

import hash.fnv1a
import os
import os.filelock

// PrChangeKind is what a pull request did to a declaration.
pub enum PrChangeKind {
	added
	removed
	changed
}

// default_pr_depth is how many steps from a changed declaration the report follows
// the declarations that use it.
const default_pr_depth = 3

// max_pr_affected is how many affected declarations one change lists.
const max_pr_affected = 50

// PrOptions are what declaration_changes may be told: `depth`, how many steps it
// follows users from a changed or removed declaration.
@[params]
pub struct PrOptions {
pub:
	depth int = default_pr_depth
}

// PrStep is one declaration on the path from a changed one to one it affects: `sym`
// uses the declaration before it (for the first step, the changed one) by an edge of
// `kind`. `uncertain` is set when the graph picked that edge among candidates, or
// it stands for one of several that a comptime loop may reach.
pub struct PrStep {
pub:
	sym       Symbol
	kind      EdgeKind
	uncertain bool
}

// Affected is a declaration that uses a changed or removed one, directly or through
// others: `steps` are the declarations from the changed one outward, the affected
// one last.
pub struct Affected {
pub:
	steps []PrStep
}

// sym is the affected declaration.
pub fn (a Affected) sym() Symbol {
	return a.steps.last().sym
}

// PrChange is one declaration a pull request added, removed or changed: `sym`
// as the pull request has it, or as the branch point had a removed one, and
// `callers`, the declarations that call a changed or removed one directly.
// `affected` are the other declarations that use it, by a call, a mention of its
// type or constant, or a read or write of its field, up to `depth` steps away: in
// the pull request's graph for a changed one, in the branch point's for a removed
// one. `more_affected` is how many more there were than max_pr_affected, and
// `unfollowed` says users lie beyond `depth`.
pub struct PrChange {
pub:
	kind          PrChangeKind
	sym           Symbol
	callers       []Symbol
	affected      []Affected
	more_affected int
	unfollowed    bool
	depth         int
}

// PrDecl is a declaration and its own source text.
struct PrDecl {
	sym  Symbol
	text string
}

// declaration_text is the source of `s` in its file's `lines`: the comment and
// attribute lines above it, and the declaration to decl_end. A comment or
// attribute that ends that range is the next declaration's, and is left out.
fn declaration_text(lines []string, s Symbol, siblings []Symbol) string {
	mut start := s.line - 1
	if start < 0 || start >= lines.len {
		return ''
	}
	for start > 0 && leads_a_declaration(lines[start - 1]) {
		start--
	}
	// the graph's end_line is the whole declaration's, except a function's (the end
	// of its header) and a type alias's (its first line)
	mut end := if s.kind !in [.function, .method, .type_alias] && s.end_line >= s.line {
		s.end_line
	} else {
		decl_end(lines, s, siblings)
	}
	if end > lines.len {
		end = lines.len
	}
	for end > s.line && (leads_a_declaration(lines[end - 1]) || lines[end - 1].trim_space() == '') {
		end--
	}
	return lines[start..end].join('\n')
}

// leads_a_declaration reports whether a line is a comment or an attribute, which
// belongs to the declaration below it.
fn leads_a_declaration(line string) bool {
	t := line.trim_space()
	return t.starts_with('//') || t.starts_with('@[')
}

// files_that_differ is each file `g` has that `other` does not have with the same
// text. A declaration in a file both have alike is the same in both.
fn files_that_differ(g Graph, other Graph) map[string]bool {
	mut out := map[string]bool{}
	for s in g.symbols {
		h := g.file_hashes[s.file]
		if h == '' || h != other.file_hashes[s.file] {
			out[s.file] = true
		}
	}
	return out
}

// declarations_in is the declarations of `g` in `files`, by id: several share one
// id when each platform file has its own copy. Modules and imports are no
// declarations of what a pull request changes.
fn declarations_in(g Graph, files map[string]bool) map[string][]PrDecl {
	mut by_file := map[string][]Symbol{}
	for s in g.symbols {
		if s.file in files && s.kind !in [.mod_, .import_] {
			by_file[s.file] << s
		}
	}
	mut out := map[string][]PrDecl{}
	for file, symbols in by_file {
		// a file that cannot be read gives no text, so that its declarations still
		// show as changed rather than the same
		src := os.read_file(os.join_path(g.root, file)) or { '\0unread ${g.root}' }
		lines := src.replace('\r\n', '\n').split('\n')
		for s in symbols {
			text := if src.starts_with('\0') { src } else { declaration_text(lines, s, symbols) }
			out[s.id] << PrDecl{s, text}
		}
	}
	return out
}

// left_over is the declarations of `all` whose text none of `others` has, each of
// `others` matching one. Copies in one file are matched first, so that of two with
// the same text the one left over is in the file that has none to match it.
fn left_over(all []PrDecl, others []PrDecl) []PrDecl {
	mut used := []bool{len: others.len}
	mut matched := []bool{len: all.len}
	for same_file in [true, false] {
		for i, d in all {
			if matched[i] {
				continue
			}
			for j, o in others {
				if !used[j] && o.text == d.text && (!same_file || o.sym.file == d.sym.file) {
					used[j] = true
					matched[i] = true
					break
				}
			}
		}
	}
	mut out := []PrDecl{}
	for i, d in all {
		if !matched[i] {
			out << d
		}
	}
	return out
}

// pr_walked are the edges a change reaches its users by: a call, a mention of a type
// or constant, and a read or write of a field.
const pr_walked = [EdgeKind.calls, .references, .reads, .writes]

// PrUse is one declaration that uses another, by an edge of `kind`.
struct PrUse {
	from      string
	kind      EdgeKind
	uncertain bool
}

// PrUsers is a graph's edges turned around: `by` is, for each declaration, those
// that use it, in the order of their ids, then of the kind of use, then certain before
// uncertain. One that uses it in two ways is there once for each; reach takes the first.
struct PrUsers {
	by      map[string][]PrUse
	symbols map[string]Symbol
}

// pr_users turns the edges of `g` that pr_walked names around. A call that no
// declaration is behind (undeclared) and a use of itself are left out. A use the
// graph picked among candidates (inferred) or one that a comptime loop may reach
// is uncertain; of two edges that differ only in that, the certain one comes first.
fn pr_users(g Graph) PrUsers {
	mut by := map[string][]PrUse{}
	for e in g.edges {
		if e.kind !in pr_walked || e.from == e.to || e.provenance == .undeclared {
			continue
		}
		by[e.to] << PrUse{
			from:      e.from
			kind:      e.kind
			uncertain: e.provenance in [.inferred, .comptime]
		}
	}
	for id in by.keys() {
		mut uses := by[id].clone()
		uses.sort_with_compare(fn (a &PrUse, b &PrUse) int {
			if a.from != b.from {
				return if a.from < b.from { -1 } else { 1 }
			}
			if a.kind != b.kind {
				return if int(a.kind) < int(b.kind) { -1 } else { 1 }
			}
			return int(a.uncertain) - int(b.uncertain)
		})
		by[id] = uses
	}
	mut symbols := map[string]Symbol{}
	for s in g.symbols {
		symbols[s.id] = s
	}
	return PrUsers{by, symbols}
}

// PrNode is a declaration reached, and the path it was reached by.
struct PrNode {
	id    string
	steps []PrStep
}

// PrReach is what reach found: `found` are the declarations that use the seed,
// nearest first, and `beyond` says users of the last ones lie past the depth.
struct PrReach {
	found  []Affected
	beyond bool
}

// reach follows the users of `seed`, then theirs, up to `depth` steps, and gives each
// declaration once, by the first path to it: nearest first, and at one distance in
// the order of the declarations it was reached from, then of their ids. It never gives
// `seed`. `beyond` is set when a declaration reached at the last step has a user
// not yet seen, so that a cycle back to one already reached is not beyond. A user the
// graph has no declaration for is not followed. A declaration that several files have
// under one id (a copy for each platform) is shown as the last of them in the graph,
// as direct_callers does.
fn (u PrUsers) reach(seed string, depth int) PrReach {
	mut found := []Affected{}
	mut seen := {
		seed: true
	}
	mut level := [PrNode{
		id: seed
	}]
	for _ in 0 .. depth {
		// depth may be any count a command line gives: stop when nothing is left to follow
		if level.len == 0 {
			break
		}
		mut next := []PrNode{}
		for n in level {
			for x in u.by[n.id] {
				if x.from in seen {
					continue
				}
				sym := u.symbols[x.from] or { continue }
				seen[x.from] = true
				mut steps := n.steps.clone()
				steps << PrStep{
					sym:       sym
					kind:      x.kind
					uncertain: x.uncertain
				}
				next << PrNode{x.from, steps}
			}
		}
		for n in next {
			found << Affected{n.steps}
		}
		level = next.clone()
	}
	mut beyond := false
	for n in level {
		for x in u.by[n.id] {
			if x.from !in seen && x.from in u.symbols {
				beyond = true
			}
		}
	}
	return PrReach{found, beyond}
}

// cut_affected is `found` without the declarations that are `callers` (the report
// lists those itself), and only its first `limit`, with how many more there were.
fn cut_affected(found []Affected, callers []Symbol, limit int) ([]Affected, int) {
	mut direct := map[string]bool{}
	for c in callers {
		direct[c.id] = true
	}
	mut kept := []Affected{}
	mut more := 0
	for a in found {
		if a.sym().id in direct {
			continue
		}
		if kept.len < limit {
			kept << a
		} else {
			more++
		}
	}
	return kept, more
}

// direct_callers is, for each id of `ids`, the declarations of `g` with a call to
// it, in the order of their ids.
fn direct_callers(g Graph, ids map[string]bool) map[string][]Symbol {
	mut callers := map[string]map[string]bool{}
	for e in g.edges {
		if e.kind == .calls && e.to in ids && e.from != e.to {
			callers[e.to][e.from] = true
		}
	}
	mut symbols := map[string]Symbol{}
	for s in g.symbols {
		symbols[s.id] = s
	}
	mut out := map[string][]Symbol{}
	for id, from in callers {
		mut names := from.keys()
		names.sort()
		out[id] = names.filter(it in symbols).map(symbols[it])
	}
	return out
}

// declaration_changes lists what differs between `base` and `head`: the
// declarations only `head` has (added), only `base` has (removed), and those whose
// own text differs (changed). One moved, within its file or to another of its
// module, with the same text is no change; in another module it has another id, so
// it is removed and added. The order is by id, then kind. A changed or removed
// declaration also lists the declarations that use it (see PrChange.affected), up
// to `opts.depth` steps away.
pub fn declaration_changes(base Graph, head Graph, opts PrOptions) []PrChange {
	mut files := files_that_differ(base, head)
	for file, _ in files_that_differ(head, base) {
		files[file] = true
	}
	before := declarations_in(base, files)
	after := declarations_in(head, files)
	mut ids := map[string]bool{}
	for id, _ in before {
		ids[id] = true
	}
	for id, _ in after {
		ids[id] = true
	}
	mut sorted := ids.keys()
	sorted.sort()
	mut found := []PrChange{}
	mut changed := map[string]bool{}
	mut removed := map[string]bool{}
	for id in sorted {
		old := left_over(before[id], after[id])
		new := left_over(after[id], before[id])
		for i, d in new {
			kind := if i < old.len { PrChangeKind.changed } else { PrChangeKind.added }
			if kind == .changed {
				changed[id] = true
			}
			found << PrChange{
				kind: kind
				sym:  d.sym
			}
		}
		for i := new.len; i < old.len; i++ {
			removed[id] = true
			found << PrChange{
				kind: .removed
				sym:  old[i].sym
			}
		}
	}
	// who calls a removed declaration is known only where it still was
	now := direct_callers(head, changed)
	then := direct_callers(base, removed)
	// the users are followed in the same graph as the callers are found in
	head_users := if changed.len > 0 { pr_users(head) } else { PrUsers{} }
	base_users := if removed.len > 0 { pr_users(base) } else { PrUsers{} }
	mut out := []PrChange{cap: found.len}
	for c in found {
		if c.kind == .added {
			out << c
			continue
		}
		callers := if c.kind == .changed { now[c.sym.id] } else { then[c.sym.id] }
		users := if c.kind == .changed { head_users } else { base_users }
		reached := users.reach(c.sym.id, opts.depth)
		affected, more := cut_affected(reached.found, callers, max_pr_affected)
		out << PrChange{
			...c
			callers:       callers
			affected:      affected
			more_affected: more
			unfollowed:    reached.beyond
			depth:         opts.depth
		}
	}
	return out
}

// affected_path is the path to an affected declaration from the changed one `seed`,
// as `seed <-calls- a <-reads- b`: each declaration uses the one before it.
fn affected_path(seed string, a Affected) string {
	mut out := seed
	for s in a.steps {
		out += ' <-${s.kind}${if s.uncertain { ' (uncertain)' } else { '' }}- ${s.sym.id}'
	}
	return out
}

// pr_report renders `changes` for a reviewer.
pub fn pr_report(changes []PrChange) string {
	mut out := []string{}
	for kind in [PrChangeKind.added, .changed, .removed] {
		of_kind := changes.filter(it.kind == kind)
		if of_kind.len == 0 {
			continue
		}
		out << '\n${kind} (${of_kind.len})'
		for c in of_kind {
			out << '  ${c.sym.id}   // ${c.sym.loc()}'
			shown := if c.callers.len > max_pr_callers {
				c.callers[..max_pr_callers]
			} else {
				c.callers
			}
			for s in shown {
				out << '    called by ${s.id}   // ${s.loc()}'
			}
			if c.callers.len > shown.len {
				out << '    … and ${c.callers.len - shown.len} more callers'
			}
			for a in c.affected {
				s := a.sym()
				out << '    also affected ${s.id}   // ${s.loc()}   ${affected_path(c.sym.id, a)}'
			}
			if c.more_affected > 0 {
				out << '    … and ${c.more_affected} more affected'
			}
			if c.unfollowed {
				unit := if c.depth == 1 { 'step' } else { 'steps' }
				out << '    … declarations more than ${c.depth} ${unit} away are not followed'
			}
		}
	}
	if out.len == 0 {
		out << '\nno declaration was added, changed or removed'
	}
	out << '\nOnly .v files are compared, by the text of each declaration: a declaration that only uses a changed one is listed under it as affected, not as changed.'
	return out.join('\n').trim_left('\n')
}

// max_pr_callers is how many callers of one declaration pr_report lists.
const max_pr_callers = 20

// pr_number is `s` as a pull request's number; none when it is not one.
pub fn pr_number(s string) ?int {
	if s == '' || s.len > 9 || !s.bytes().all(it.is_digit()) || s.int() == 0 {
		return none
	}
	return s.int()
}

// git_do runs git with `args` in `dir` and returns its trimmed output, or an error
// with what it said.
fn git_do(dir string, args ...string) !string {
	mut cmd := ['git', '-C', dir]
	cmd << args
	res := os.exec(cmd)
	if res.exit_code != 0 {
		return error('git ${args.join(' ')}: ${res.output.trim_space()}')
	}
	return res.output.trim_space()
}

// PrCommits are the two commits of a pull request to compare.
pub struct PrCommits {
pub:
	head         string // the pull request's last commit
	branch_point string // the newest commit of its base branch that it holds
}

// pr_ref is the ref pull request `number` is fetched to, which keeps its commits
// while its graphs are there.
fn pr_ref(number int) string {
	return 'refs/graphify/pr/${number}/head'
}

// delete_pr_ref deletes the ref pull request `number` was fetched to.
fn delete_pr_ref(repo string, number int) ! {
	git_do(repo, 'update-ref', '-d', pr_ref(number))!
}

// branch_point is the newest commit from before the pull request whose commits are
// `listed` and whose last one is `head`: a parent of one of them that is none of
// them. The base branch is not asked, so a request that is merged, or whose base
// branch is gone, compares as an open one does.
fn branch_point(repo string, number int, head string, listed []string) !string {
	if head !in listed {
		return error('the list of commits of pull request ${number} does not end at its head; try again')
	}
	mut args := ['rev-list', '--no-walk', '--parents']
	args << listed
	mut outside := []string{}
	for line in git_do(repo, ...args)!.split_into_lines() {
		for parent in line.split(' ')[1..] {
			if parent !in listed && parent !in outside {
				outside << parent
			}
		}
	}
	if outside.len == 0 {
		return error('pull request ${number} holds no commit from before its own')
	}
	// one that merged its base branch has a parent there for each merge
	if outside.len > 1 {
		mut newest := ['merge-base', '--independent']
		newest << outside
		outside = git_do(repo, ...newest)!.split_into_lines()
	}
	if outside.len != 1 {
		return error('pull request ${number} holds ${outside.len} commits of its base branch, none of which holds the others, so there is no one point to compare with')
	}
	return outside[0]
}

// pr_fetch fetches pull request `number` from the origin of `repo`. `listed` is
// the hashes of the request's commits, as GitHub lists them.
pub fn pr_fetch(repo string, number int, listed []string) !PrCommits {
	git_do(repo, 'fetch', '-q', '--no-tags', 'origin', '+refs/pull/${number}/head:${pr_ref(number)}')!
	head := git_do(repo, 'rev-parse', '--verify', pr_ref(number))!
	point := branch_point(repo, number, head, listed) or {
		delete_pr_ref(repo, number)!
		return err
	}
	return PrCommits{
		head:         head
		branch_point: point
	}
}

// pr_lock takes the lock of pull request `number` of the project whose folder of
// pull requests is `dir`: one byte of `file` for each such pair, so that the file
// is made once and stays. The lock goes when it is released or the process ends.
pub fn pr_lock(file string, dir string, number int) !filelock.FileLock {
	os.mkdir_all(os.dir(file))!
	mut made := os.open_append(file)!
	made.close()
	start := u64(fnv1a.sum32_string(dir) & 0x7fffffff) << 32 | u64(number)
	mut taken := filelock.new_file(file, start: start, len: 1)
	if !taken.try_acquire() {
		return error('another run is working on pull request ${number} (its lock in ${file} is taken)')
	}
	return taken
}

// is_worktree_of reports whether `dir` is the root of a worktree of `repo`'s
// repository.
fn is_worktree_of(dir string, repo string) bool {
	top := git_out(dir, 'rev-parse', '--show-toplevel')
	return top != '' && os.real_path(top) == os.real_path(dir)
		&& git_common_dir(dir) == git_common_dir(repo)
}

// pr_checkout checks `commit` out in `dir`, a detached worktree of `repo`, made when
// it is not there. No hook runs, and a link in the commit is checked out as a plain
// file, so that no link of the commit leads the extraction out of `dir`.
pub fn pr_checkout(repo string, dir string, commit string) ! {
	safe := ['-c', 'core.hooksPath=/dev/null', '-c', 'core.symlinks=false', '-c', 'core.longpaths=true']
	mut args := safe.clone()
	if os.exists(dir) {
		// git would look for a repository above a folder that is none
		if !is_worktree_of(dir, repo) {
			return error('${dir} is there and is no worktree of ${repo}')
		}
		args << ['checkout', '-q', '--force', '--detach', commit]
		git_do(dir, ...args)!
		return
	}
	os.mkdir_all(os.dir(dir))!
	// --force: a worktree whose folder was deleted by hand is still registered
	args << ['worktree', 'add', '-q', '--force', '--detach', dir, commit]
	git_do(repo, ...args)!
}

// first_link is a link or junction under `dir`, '' when there is none. A folder
// that cannot be listed is an error: it may hold one.
fn first_link(dir string) !string {
	for name in os.ls(dir)! {
		path := os.join_path(dir, name)
		if os.is_link(path) {
			return path
		}
		if os.is_dir(path) {
			found := first_link(path)!
			if found != '' {
				return found
			}
		}
	}
	return ''
}

// pr_remove removes what `graphify pr` made for pull request `number` of `repo`:
// the worktrees `head` and `base` in `dir`, their stores under `stores`, the
// fetched ref, and then `dir` and the folder it is in, each once it is empty.
// `sub` is where the project is in the repository, '' at its root. Nothing is
// removed when a worktree holds a link, which git would delete through.
pub fn pr_remove(repo string, dir string, number int, sub string, stores string) ! {
	both := ['head', 'base'].map(os.join_path(dir, it))
	worktrees := both.filter(os.exists(it))
	for wt in worktrees {
		if os.is_link(wt) || !is_worktree_of(wt, repo) {
			return error('${wt} is no worktree of ${repo}; nothing was removed')
		}
		link := first_link(wt) or { return error('cannot look through ${wt}: ${err}; nothing was removed') }
		if link != '' {
			return error('${link} is a link, which removing the worktree could delete through; nothing was removed')
		}
	}
	// a worktree deleted by hand still has its graph. A folder that is gone is not
	// resolved through a link above it, so the graph, named after the folder as it
	// was, is found from `dir`, which is there.
	real_dir := os.real_path(dir)
	for i, wt in both {
		place := os.join_path(real_dir, ['head', 'base'][i])
		store := worktree_store(stores, if sub == '' { place } else { os.join_path(place, sub) })
		if wt in worktrees {
			git_do(repo, 'worktree', 'remove', '--force', wt)!
		}
		if os.is_dir(store) {
			os.rmdir_all(store)!
		}
	}
	delete_pr_ref(repo, number)!
	os.rmdir(dir) or {}
	os.rmdir(os.dir(dir)) or {}
}
