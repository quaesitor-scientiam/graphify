---
name: graphify
description: Navigate or understand this codebase via the graphify code graph instead of grepping or reading whole files — find where things are defined, what calls/references/embeds what, how pieces connect, and fetch single declarations by name.
---

# graphify — query the graph, don't read files

For structural questions ("where is X", "what calls/references X", "how do A and
B connect", "what's in here"), use the graph instead of Grep/Glob/Read. Every
result carries `file:line`, so drill in with a targeted read — never load a whole
file to find one thing.

Tools (MCP `graphify`, or `bin/graphify <cmd>` — `bin/graphify.exe` on Windows — via Bash):

The MCP server is shared by Claude Code and Codex. Claude Code uses the
project `.mcp.json`; Codex uses its global or trusted project-scoped
`config.toml`. Both should point at the graph extracted from the V-language
repository.

- `overview` / `skeleton <path>` — body-less map of the codebase
- `query_graph(text)` / `query` — token-bounded traversal from matching symbols
- `get_node(node)` / `explain` — a symbol + its relationships (defines, references, embeds, calls; for a field, who changes and who reads it), each with `file:line` (a defining module with the file that declares the symbol, where the graph has it, and no line)
- `get_body(node)` / `body` — the source of ONE declaration (instead of reading its file); each one of a `C.` function, or `type C.x = …` alias, that several files declare
- `shortest_path(a, b)` / `path` — how two symbols connect

Each MCP tool also takes `folder`, the full path of another tree, such as a git
worktree: the answer is from that tree's graph and its first line says so.

Workflow: map with `overview`/`query` → inspect with `get_node` → read only what
you need with `get_body`. Refresh after code changes: `graphify extract .` or
`/graphify`. Covers V (`.v`) files.

Symbol ids are module-qualified (e.g. `mymod.Struct.method`, not just
`Struct.method` or `method`) — if `get_node`/`explain` reports no match on a
guessed id, that means the id is wrong, not that the symbol is absent; get the
exact id from a `query`/`query_graph` result first.
