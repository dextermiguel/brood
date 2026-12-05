description: Reach another machine from the agent REPL over SSH/SCP using the installed librarian library instead of shelling out to the ssh client.

# Remote hosts from the REPL

`librarian` is a declared dependency of the Brood Agent server (`server/mix.exs`:
`{:librarian, "~> 0.2"}`, commented "Managed SSH from the agent REPL"). It wraps
OTP's `:ssh`, and it is already compiled into the daemon - nothing to install.

Use it. Do NOT write `Brood.sh("ssh host '...'")`.

## The API

```elixir
{:ok, conn} = SSH.connect("some-host", user: "someone")

SSH.run(conn, "hostname; uname -a")
#=> {:ok, "the-host\nDarwin ...\n", 0}      # {:ok, output, exit_status}

SSH.send(conn, "file contents", "/tmp/remote.txt")   # SCP upload, :ok
SSH.fetch(conn, "/tmp/remote.txt")                   # SCP download, {:ok, binary}
SSH.stream(conn, "long-running-command")             # Enumerable of output chunks

SSH.close(conn)
```

Bang variants (`connect!`, `run!`, `fetch!`, `send!`) raise instead of
returning tuples. `connect/2` reads the usual client config, so a host that
works with plain `ssh` from the shell generally works here with no extra
options.

## Why this and not the shell

Quoting. `Brood.sh("ssh host " <> inspect(script))` nests three levels of
escaping - Elixir string, local shell, remote shell - and it silently mangles
the payload rather than failing. A real session lost several minutes to a
remote probe that came back as `dirname: missing operand` and
`awk: syntax error`, then worked around it by `scp`-ing a script file over.
`SSH.run/2` takes the command as data and never involves a local shell.

Beyond quoting: the return is `{:ok, output, exit_status}` (the same shape
`Brood.sh/2` gives), SCP is built in rather than a second `scp` invocation,
and `SSH.stream/2` gives incremental output for long commands.

## Gotchas

- A `conn` is a live process handle. It is NOT portable: it will not survive a
  daemon restart, and the checkpoint reports it as dropped. Re-connect after a
  restart rather than reusing a stale binding.
- Close what you open (`SSH.close/1`); a leaked connection outlives the eval.
- A long remote command still blocks the eval, which holds the per-root
  worktree lock. Wrap it in `Brood.background/2` exactly as you would a long
  local command.

## The general lesson

The system prompt lists the `Brood.*` API, skills and MCP servers - it does not
list the project's Elixir dependencies. Before shelling out for a capability,
check `server/mix.exs` for a library that already does it properly.
