module main

import os
import graphify

// cmd_pr builds the graphs of a pull request and of where it branched, each from a
// worktree of its own, and reports the declarations it changes. The repository is
// that of the project graph in the store that the working directory is in. `--depth n`
// is how many steps from a changed declaration the report follows its users.
fn cmd_pr(args []string) {
	text := positional(args, 0) or { fail('pr: needs a pull request number') }
	number := graphify.pr_number(text) or { fail('pr: ${text} is not a pull request number') }
	opts := if '--depth' in args {
		d := str_flag(args, '--depth') or { '' }
		n := graphify.pr_number(d) or { fail('pr: --depth needs a whole number of 1 or more') }
		graphify.PrOptions{
			depth: n
		}
	} else {
		graphify.PrOptions{}
	}
	store := store_dir(args)
	if store == '' {
		fail('pr: needs a central store (--store or GRAPHIFY_STORE)')
	}
	cwd := os.getwd()
	graph := graphify.project_for(store, cwd, '') or {
		found := graphify.worktree_graph(store, cwd, '', '', '') or {
			fail('pr: no graph in ${store} is of a project that holds ${cwd}')
		}
		found.graph
	}
	manifest := graphify.load_manifest(os.join_path(os.dir(graph), 'manifest.json')) or {
		fail('pr: cannot read the manifest of ${graph}: ${err}')
	}
	top := os.real_path(run_in(manifest.root, ['git', 'rev-parse', '--show-toplevel']))
	root := os.real_path(manifest.root)
	sub := if root.len > top.len { root[top.len + 1..] } else { '' }
	// a folder for each project: two of one repository each remove their own
	dir := graphify.worktree_store(os.join_path(os.cache_dir(), 'graphify', 'pr'), root)
	pr_dir := os.join_path(dir, '${number}')
	stores := graphify.worktree_stores()
	// held until the command ends
	mut taken := graphify.pr_lock(os.join_path(os.cache_dir(), 'graphify', 'pr.lock'), dir, number) or {
		fail('pr: ${err}')
	}
	defer {
		taken.release()
	}
	if '--remove' in args {
		if !os.exists(pr_dir) {
			fail('pr: nothing was made for pull request ${number} of ${root}')
		}
		graphify.pr_remove(top, pr_dir, number, sub, stores) or { fail('pr: ${err}') }
		println('removed the worktrees and graphs of pull request ${number}')
		return
	}
	url := run_in(top, ['git', 'remote', 'get-url', 'origin'])
	listed := pr_commit_list(top, url, number)
	eprintln('note: fetching pull request ${number}...')
	commits := graphify.pr_fetch(top, number, listed) or { fail('pr: ${err}') }
	mut roots := []string{}
	mut graphs := []graphify.Graph{}
	for i, commit in [commits.branch_point, commits.head] {
		side := ['base', 'head'][i]
		wt := os.join_path(pr_dir, side)
		graphify.pr_checkout(top, wt, commit) or { fail('pr: ${err}') }
		wt_root := if sub == '' { wt } else { os.join_path(wt, sub) }
		out := graphify.worktree_store(stores, wt_root)
		if !graphify.worktree_store_current(out, wt_root) {
			eprintln('note: extracting ${wt_root}...')
			found := graphify.WorktreeGraph{
				graph: graph
				root:  wt_root
			}
			graphify.extract_worktree_store(out, found, os.executable()) or {
				fail('pr: cannot extract ${wt_root}: ${err}')
			}
		}
		roots << wt_root
		graphs << graphify.load_graph(os.join_path(out, 'graph.json')) or {
			fail('pr: cannot read the graph of ${wt_root}: ${err}')
		}
	}
	println('pull request ${number}: ${commits.branch_point[..10]}..${commits.head[..10]}')
	println('its folder:          ${roots[1]}')
	println('branch point folder: ${roots[0]}\n')
	println(graphify.pr_report(graphify.declaration_changes(graphs[0], graphs[1], opts)))
}

// pr_commit_list is the hashes of the commits of pull request `number` of the
// repository at `url`, as GitHub lists them. A request with more commits than
// GitHub lists ends the command.
fn pr_commit_list(dir string, url string, number int) []string {
	// https://<host>/<owner>/<name>/pull/<number>
	page := run_in(dir, ['gh', 'pr', 'view', '${number}', '--repo', url, '--json', 'url', '--jq',
		'.url'])
	parts := page.split('/')
	if parts.len != 7 || parts[5] != 'pull' {
		fail('pr: gh gave no page for pull request ${number}: ${page}')
	}
	api := 'repos/${parts[3]}/${parts[4]}/pulls/${number}'
	gh := ['gh', 'api', '--hostname', parts[2]]
	mut count := gh.clone()
	count << [api, '--jq', '.commits']
	total := run_in(dir, count).int()
	mut list := gh.clone()
	list << ['--paginate', '${api}/commits?per_page=100', '--jq', '.[].sha']
	listed := run_in(dir, list).split_into_lines()
	if listed.len != total {
		fail('pr: GitHub lists ${listed.len} of the ${total} commits of pull request ${number}, and lists at most 250, so it cannot be compared')
	}
	return listed
}

// run_in runs `cmd` in `dir` and returns its trimmed output; a failure ends the
// command with what it said.
fn run_in(dir string, cmd []string) string {
	old := os.getwd()
	os.chdir(dir) or { fail('pr: cannot enter ${dir}: ${err}') }
	res := os.exec(cmd)
	os.chdir(old) or { fail('pr: cannot return to ${old}: ${err}') }
	if res.exit_code != 0 {
		fail('pr: ${cmd[0]} ${cmd[1]}: ${res.output.trim_space()}')
	}
	return res.output.trim_space()
}
