# graphify

To navigate graphify's own code, use the graphify MCP tools of a server that serves graphify's
graph. Which server that is depends on the machine's own setup (`.mcp.json` is gitignored):

- Where there is a `graphify-self` server, use it. On the Windows machine it comes from
  `.mcp.json` and serves `S:/graph_data/graphify/graph.json`.
- Otherwise use a `graphify` server that was given graphify's graph, or one started with
  `--projects <store>`, where the store holds it (on the Mac, `~/graph_data`). The latter serves
  this repo, and its worktrees, from that graph with vlang's `vlib` under it.
- A `graphify` server serving only the vlang graph, with no `--projects`, can't help here: it
  has none of graphify's code (a name `vlib` also uses answers with `vlib`'s declarations) and
  refuses a `folder` of this repo.
