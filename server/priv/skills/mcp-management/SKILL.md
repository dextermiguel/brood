description: Install, configure, update, verify, and troubleshoot MCP servers using current official setup guidance.
# MCP management

Load this skill whenever a user asks to add, install, configure, update, repair,
remove, or diagnose an MCP server. MCP packages and authentication instructions
change independently of Brood Agent, so inspect current upstream guidance rather than
relying on remembered commands.

## 1. Inspect before changing anything

- Inspect `Brood.mcp()` for connected search tools and current server status.
- Resolve Brood Agent's state directory and read `mcp.json`, but summarize only server
  names, commands, argument shapes, environment-variable names, and statuses.
  Never print environment values, headers, tokens, or raw credential files.
- Preserve every unrelated server and setting. Use an atomic targeted update or
  Brood Agent's MCP manager APIs when available; do not replace the whole registry
  with a one-server example from a README.

## 2. Research the current official setup

When a connected MCP server provides web search, use it in the first research
batch. Search for the server's current official site, repository, package, or
client installation guide. Prefer first-party documentation over marketplace
snippets and verify at least:

- canonical package, executable, image, or remote URL
- supported transport and minimum runtime versions
- exact authentication methods and environment-variable names
- whether unauthenticated operation exists and what limits or capabilities it
  loses
- current setup, upgrade, and removal commands
- a harmless tool call suitable for end-to-end verification

If web search is unavailable, inspect locally installed official CLI help,
package metadata, or already checked-out first-party documentation. Be explicit
when requirements could not be verified current.

## 3. Prefer the upstream installer when it fits

Check whether the vendor ships a setup CLI before manually translating JSON:

- Find documented executables with `System.find_executable/1`; do not scan the
  machine for vaguely related programs.
- Inspect `--help` or a non-interactive dry-run through `Brood.sh/2`. Commands
  that prompt will not receive stdin, so use documented non-interactive flags
  or an official browser/device authorization flow.
- Prefer the official CLI when it supports Brood Agent, a generic MCP client, an
  explicit config path, or can safely emit the server definition. If it only
  knows other clients, do not point it at their live config and pretend that it
  configured Brood Agent; adapt its documented output instead.
- Before allowing a CLI to mutate state, back up or snapshot the relevant config
  and know which files it will touch. Inspect the resulting diff and preserve
  user changes.

## 4. Configure credentials explicitly

A stdio MCP server cannot generically announce which API-key variable it expects.
Use only names declared by official documentation, package/registry metadata, a
trusted setup CLI, or the user.

- Check documented variable names for presence without returning their values.
- Put only explicit references such as `${SERVICE_API_KEY}` in `mcp.json`; never
  copy a secret into command arguments, prose, or tool output.
- Never forward or enumerate the daemon's whole environment. Brood Agent MCP children
  receive a small runtime environment plus variables configured for that server.
- If a documented credential exists, use its reference. If it is rejected,
  report the source name and stop rather than silently falling back to anonymous.
- If anonymous mode changes quotas, features, repositories, privacy, or billing,
  explain the degradation and obtain an explicit choice before using it.
- Prefer official OAuth or device authorization when supported by both the MCP
  server and Brood Agent's transport.

If a secret is ever printed into the transcript, stop and require rotation.

## 5. Apply and verify across the real boundary

1. Validate generated JSON and preserve restrictive file permissions.
2. Apply the change with `Brood.mcp_reload()`; a file edit alone does not update
   the live registry.
3. Poll `Brood.mcp()` until the server is ready or returns an actionable error.
4. Inspect the live tool schema and make one harmless real tool call.
5. Confirm unrelated MCP servers are still healthy.
6. Report what installed, the non-secret credential source name, live status,
   and the verification performed. `ready` proves protocol initialization and
   tool discovery; do not claim authenticated service unless the configured
   credential or OAuth path was actually exercised.

For failures that may involve a daemon restart or durable config, reproduce that
boundary before attributing the problem to stale state. Roll back a partial
mutation when the new server cannot start and the failure is not an expected
missing-auth state awaiting user action.
