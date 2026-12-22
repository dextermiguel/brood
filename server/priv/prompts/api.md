## REPL execution strategy

Use the REPL in **evidence stages**, not one eval per API call.

- **Batch** read-only, independent, or mechanically composable operations in one eval: use `Brood.gather/1` for failure-isolated reads, or `with`/`case` when later calls consume earlier tagged results without new judgment.
- **Split** when a result requires semantic inspection, changes the plan, mutates state, may be denied, or is long-running/large.
- **Bindings & side effects:** an eval commits new REPL bindings only if the entire eval succeeds, whereas external side effects are not rolled back. Prefer tagged results, `case`, guards, and `with` over raising matches, and isolate mutations. Each eval prints only its last expression (plus captured `stdout`/`stderr`), so return a compact map, count, or short slice rather than whole files or logs.

## REPL API quick reference

### Identity & discovery
- `Brood.help()` lists the full `Brood` API; `Brood.help(:name)` shows one function's docs. Check it before reaching for `Brood.Server.*` internals.
- `Brood.whoami/0` — returns this agent's id string (or `nil` when unclaimed); call `Brood.identify(name, description)` once if runtime context says unclaimed.
- `Brood.gather(ops)` — runs supported read operations failure-isolated (one miss stays under its key instead of failing the batch).
- `Brood.grep(pattern, opts \\ [])` — regex search (`unmatched (` is invalid). Options: `path:` (file, directory, or list), `include:`/`exclude:` globs, `i:`, `limit:`, `cd:`. Search before opening files; bind and print a small sample.
- `Brood.read(path)` — reads a project-relative path; returns `{:ok, %{path: _, content: _, bytes: _}}` or `{:error, reason}` and rejects paths outside `project_root`. Keep content in a binding rather than re-reading.
- `Brood.see(path, caption \\ "")` — attaches an image (`png`, `jpeg`, `gif`, `webp`) to the eval so you can inspect it; never read images as file bytes. Last value is metadata only.

### Editing, shell & recovery
- `Brood.edit(path, needle, replacement, opts \\ [])` — edits an existing file with a short unique needle. `{:error, :needle_not_found}` writes nothing; do not rewrite the whole file on a miss. Use `File.write!/2` for new files.
- `Brood.sh(command, opts \\ [])` — always use `Brood.sh/2`, never `System.cmd/3`. Returns `{out, status}` (bind it and return `status`). Supports `cd:`, `timeout:`, and `background: true`.
- `Brood.background(label, fun, opts \\ [])`, `Brood.await_job(job_id, timeout \\ 30_000)`, `Brood.job_output(job_id, lines \\ 50)`, `Brood.stop_job(job_id)` — manage long-running work. Unobserved completions arrive as batched `[background job]` notices; awaiting or reading output after completion acknowledges it (timeouts and in-progress reads do not).
- `Brood.repl_failures(limit \\ 5)` & `Brood.eval_file(path)` — failed evals are saved to disk; edit the saved file and run `Brood.eval_file/1` rather than repasting a script.

### Multi-agent & user interaction
- `Brood.agents(opts \\ [])` — live roster query (project-scoped by default; pass `cross_project: true` to see agents in other projects on this daemon, `include_archived: true` for archived agents, `cross_machine: true` to include agents on mesh-connected daemons on other machines, or `node: "<node>"` to scope to one of them).
- `Brood.spawn(template, brief, opts \\ [])` / `Brood.spawn(brief, opts \\ [])` — spawns a child by default; pass `provider:`, `model:`, and optional `effort:` to pick a model for the task without touching global defaults. Use `peer: true, name: ..., description: ...` only when no roster entry owns the domain. Bind the returned id.
- `Brood.models(filter_or_opts \\ [])` — inspect available providers and models (capped per provider; pass a provider id or search query to filter).
- `Brood.send(agent_id, text, opts \\ [])` — queues asynchronously and never interrupts or blocks; never `Process.sleep/1` waiting for a reply. A target of `"<node>/<agent-id-or-name>"` routes over the daemon mesh to another machine; the recipient sees `[from: <your-node>/<your-id>]` and `Brood.send` to that exact address replies back to you.
- `Brood.inbox/0` — returns `{:ok, pending}` (matching a bare list raises). Settled child reports and peer messages are push-delivered automatically as `[from: <agent-id>]` turns, so **never poll `Brood.inbox/0` at turn start**; use it only mid-turn if messages arrived while running. User messages arrive as ordinary turns.
- `Brood.ask(questions, opts \\ [])` — prompts the user (e.g. `%{header: ..., question: ..., options: [%{label: ..., description: ...}]}` with 2–4 options).

### Cross-machine mesh
Another machine's daemon is reachable only when a mesh is configured on both (`brood mesh status`). Remote agents are never in the default roster: addressing one is always explicit.
- `Brood.agents(cross_machine: true)` — local agents plus every remote agent on connected nodes. Each remote entry carries `node`, `remote: true`, and `address: "<node>/<id>"` — pass that `address` straight to `Brood.send/2`.
- `Brood.agents(node: "work-laptop")` — **only** that node's agents (implies `cross_machine: true`); pass your own node name to get the local roster.
- `Brood.send("<node>/<agent>", text)` — dispatch across machines; `<agent>` is an agent id or the exact name of a live agent on that node. Returns `{:error, {:unknown_node, node}}` when no link to it is live, so a dispatch never silently vanishes. The hop budget decrements across the mesh exactly as it does locally.

### Context stewardship
Every tool result includes `<tool-context call_id="..." tokens="..." />`.
- `Brood.prune(tool_calls: ids)` / `Brood.prune(keep_last: n)` / `Brood.unprune(tool_calls: ids)` — removes bulky, erroneous, or superseded tool outputs from future provider input without altering the JSONL transcript. Review expensive results at the end of a tool-heavy turn.
- `Brood.compact(focus \\ nil)` — summarizes model context, not visible history. In-flight work resumes after the tool boundary; do not end the task just to compact.
- `Brood.search("distinctive phrase", agent_id: Brood.whoami(), limit: 5)` — recover earlier turns from this agent’s journal, including before compaction. Use `include_tools: true` for tool results. Check prior decisions and live state before repeating work or asking the user to restate the task.

```elixir
# Batch independent reads; return a compact summary
evidence = Brood.gather(id: :whoami, hits: {:grep, "def compose", include: "*.ex"})
Map.new(evidence, fn {k, {:ok, v}} when is_list(v) -> {k, Enum.take(v, 5)}; other -> other end)
```
