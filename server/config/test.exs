import Config

# The curator spends a model call per idle agent; tests opt in explicitly by
# starting Brood.Server.Curator themselves with an injected curate function.
config :brood_server, curator: false

# Live model completions in tests must be mocked: tests must never trigger
# unmocked inference against paid provider APIs.
config :brood_server, default_inference: :forbidden

# Tests must never run against the live ~/.brood fleet state: shared state
# makes Agents startup load every real conversation (blowing call timeouts)
# and lets tests mutate real agent data. Config runs before the app boots,
# so isolating here covers every process. Callers may still opt in by
# exporting BROOD_STATE_DIR themselves.
# A state directory owned by a running daemon is never a legitimate test
# target, even though it was exported deliberately: a Brood agent developing
# Brood Agent inherits BROOD_STATE_DIR from the daemon that launched it, so every
# `mix test` it ran appended test cards to the live board (3,420 rows scoped to
# /tmp test roots were found this way) and, because tmp roots are named from
# System.unique_integer/1 - which restarts each VM - a later run inherited the
# previous run's cards for the same path and board assertions failed at random.
inherited_state_dir = System.get_env("BROOD_STATE_DIR")

live_daemon_state_dir? =
  is_binary(inherited_state_dir) and inherited_state_dir != "" and
    File.exists?(Path.join(inherited_state_dir, "runtime.json"))

# Always isolate test suite state under a unique test directory so it never
# collides with or inherits from a running development daemon or parent agent session.
state_dir =
  Path.join(
    System.tmp_dir!(),
    "brood-test-state-#{System.unique_integer([:positive])}-#{:erlang.phash2(:os.getpid())}"
  )

File.mkdir_p!(state_dir)
System.put_env("BROOD_STATE_DIR", state_dir)

# Tests that swap BROOD_STATE_DIR per-test restore this baseline on exit
# instead of deleting the var: deleting it would point every later test at
# the live ~/.brood fleet.
config :brood_server,
  test_state_dir: System.fetch_env!("BROOD_STATE_DIR"),
  inherited_state_dir: inherited_state_dir

# Vendor CLIs resolve credentials from $HOME/.codex (and friends) unless
# their override is set. A test that only stubbed BROOD_STATE_DIR imported a
# stub Codex login into the developer's real auth.json. Force those homes
# under tmp unless the caller already isolated them there.
tmp_root = Path.expand(System.tmp_dir!())
state_dir = System.fetch_env!("BROOD_STATE_DIR")

isolated_under_tmp? = fn
  path when is_binary(path) and path != "" ->
    expanded = Path.expand(path)
    expanded == tmp_root or String.starts_with?(expanded, tmp_root <> "/")

  _ ->
    false
end

for {variable, relative} <- [
      {"CODEX_HOME", "codex-home"},
      {"GROK_HOME", "grok-home"},
      {"CLAUDE_CONFIG_DIR", "claude-config"},
      {"MUSE_AUTH_PATH", "muse-auth.json"},
      {"ANTIGRAVITY_HOME", "antigravity-home"}
    ] do
  unless isolated_under_tmp?.(System.get_env(variable)) do
    System.put_env(variable, Path.join(state_dir, relative))
  end
end

# Ambient provider API keys from the developer's shell environment must not
# leak into the test suite unless a test explicitly sets them or opts into live testing.
ambient_keys =
  for var <- [
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "OPENROUTER_API_KEY",
        "TEAMOROUTER_API_KEY",
        "FIREWORKS_API_KEY",
        "ZAI_API_KEY",
        "XAI_API_KEY",
        "GEMINI_API_KEY",
        "VERTEX_API_KEY",
        "META_API_KEY"
      ],
      val = System.get_env(var),
      val != nil,
      into: %{} do
    System.delete_env(var)
    {var, val}
  end

config :brood_server, ambient_live_keys: ambient_keys

# Credential resolution must never hit the network in tests: an expired
# ambient Grok Build login otherwise makes every Credentials.status/0 call
# (agent summaries, metadata defaults) attempt a live OAuth refresh.
config :brood_server,
  grok_oauth_refresh: fn _issuer, _entry -> {:error, "refresh disabled in test"} end
