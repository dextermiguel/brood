defmodule Brood.Server.PermissionTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, AgentRepl, DangerClassifier, Permission}

  setup do
    previous = System.get_env("BROOD_STATE_DIR")
    previous_key = System.get_env("TYPESAFE_API_KEY")

    directory =
      Path.join(System.tmp_dir!(), "brood-permission-#{System.unique_integer([:positive])}")

    System.put_env("BROOD_STATE_DIR", directory)
    System.put_env("TYPESAFE_API_KEY", "ts-test-key")

    on_exit(fn ->
      File.rm_rf!(directory)

      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else: System.delete_env("BROOD_STATE_DIR")

      if previous_key,
        do: System.put_env("TYPESAFE_API_KEY", previous_key),
        else: System.delete_env("TYPESAFE_API_KEY")
    end)

    %{directory: directory}
  end

  test "allow_all authorizes review-required source without calling TypeSafe" do
    request = fn _request ->
      flunk("TypeSafe must not run in allow_all")
    end

    assert {:allow, _} =
             Permission.authorize(~S{Brood.sh("mix test")}, "allow_all", request: request)
  end

  test "approve plus TypeSafe approve runs a review-required eval" do
    path =
      Path.join(System.tmp_dir!(), "permission-approved-#{System.unique_integer([:positive])}")

    {:ok, repl} =
      AgentRepl.start_link(
        permission_mode: "approve",
        request: typesafe_verdict("approve", "destructive")
      )

    assert {:ok, ":ok"} = AgentRepl.eval(repl, ~s{File.write!(#{inspect(path)}, "ran")})
    assert File.read!(path) == "ran"
  end

  test "approve plus TypeSafe deny rejects with the reason category and does not evaluate" do
    path =
      Path.join(System.tmp_dir!(), "permission-denied-#{System.unique_integer([:positive])}")

    {:ok, repl} =
      AgentRepl.start_link(
        permission_mode: "approve",
        request: typesafe_verdict("deny", "credentials")
      )

    assert {:error, reason} = AgentRepl.eval(repl, ~s{File.write!(#{inspect(path)}, "ran")})
    assert reason =~ "rejected"
    assert reason =~ "TypeSafe denied: credentials"
    refute File.exists?(path)
  end

  test "TypeSafe deny surfaces the reason category" do
    assert {:deny, :rejected, "TypeSafe denied: destructive"} =
             Permission.authorize(~S{Brood.sh("mix test")}, "approve",
               request: typesafe_verdict("deny", "destructive")
             )
  end

  test "TypeSafe unclear is unavailable and does not say denied" do
    path =
      Path.join(System.tmp_dir!(), "permission-unclear-#{System.unique_integer([:positive])}")

    source = ~s{File.write!(#{inspect(path)}, "ran")}

    assert {:deny, :unavailable, message} =
             Permission.authorize(source, "approve",
               request: typesafe_verdict("unclear", "scope")
             )

    assert message == "TypeSafe unclear"
    refute message =~ "denied"

    {:ok, repl} =
      AgentRepl.start_link(
        permission_mode: "approve",
        request: typesafe_verdict("unclear", "scope")
      )

    assert {:error, reason} = AgentRepl.eval(repl, source)
    assert reason =~ "unavailable"
    assert reason =~ "TypeSafe unclear"
    refute reason =~ "TypeSafe denied"
    refute File.exists?(path)
  end

  test "approve plus TypeSafe HTTP 401 denies without evaluating" do
    path =
      Path.join(System.tmp_dir!(), "permission-http-#{System.unique_integer([:positive])}")

    source = ~s{File.write!(#{inspect(path)}, "ran")}

    assert {:deny, :classifier_error, _message} =
             Permission.authorize(source, "approve",
               request: fn _ -> {:ok, %{status: 401, body: "unauthorized"}} end
             )

    {:ok, repl} =
      AgentRepl.start_link(
        permission_mode: "approve",
        request: fn _ -> {:ok, %{status: 401, body: "unauthorized"}} end
      )

    assert {:error, reason} = AgentRepl.eval(repl, source)
    assert reason =~ "classifier_error"
    assert reason =~ "401"
    refute File.exists?(path)
  end

  test "approve plus missing TypeSafe key denies without evaluating" do
    previous_key = System.get_env("TYPESAFE_API_KEY")
    System.delete_env("TYPESAFE_API_KEY")

    on_exit(fn ->
      if previous_key,
        do: System.put_env("TYPESAFE_API_KEY", previous_key),
        else: System.delete_env("TYPESAFE_API_KEY")
    end)

    path =
      Path.join(System.tmp_dir!(), "permission-nokey-#{System.unique_integer([:positive])}")

    source = ~s{File.write!(#{inspect(path)}, "ran")}

    {:ok, repl} = AgentRepl.start_link(permission_mode: "approve")

    assert {:error, reason} = AgentRepl.eval(repl, source)
    assert reason =~ "unavailable"
    assert reason =~ "TYPESAFE_API_KEY" or reason =~ "typesafe"
    refute File.exists?(path)
  end

  test "approve plus TypeSafe timeout or malformed body denies without evaluating" do
    path =
      Path.join(System.tmp_dir!(), "permission-failed-#{System.unique_integer([:positive])}")

    source = ~s{File.write!(#{inspect(path)}, "ran")}

    for request <- [
          fn _ -> {:error, :timeout} end,
          fn _ -> {:ok, %{status: 200, body: %{"answers" => %{}}}} end
        ] do
      {:ok, repl} = AgentRepl.start_link(permission_mode: "approve", request: request)
      assert {:error, reason} = AgentRepl.eval(repl, source)
      assert reason =~ "unavailable"
      refute File.exists?(path)
      GenServer.stop(repl)
    end
  end

  test "hard bans deny under allow_all" do
    assert {:deny, :hard_banned, _} = Permission.authorize("git stash", "allow_all")

    {:ok, repl} = AgentRepl.start_link(permission_mode: "allow_all")

    assert {:error, reason} =
             AgentRepl.eval(repl, ~s{System.cmd("sh", ["-lc", "git reset --hard"])})

    assert reason =~ "hard_banned"
  end

  test "legacy stored modes load as manual", %{directory: directory} do
    for {id, stored} <- [
          {"old-auto", %{"permission_mode" => "auto"}},
          {"old-danger", %{"permission_mode" => "dangerously_approve_all"}},
          {"old-restrictive", %{"restrictive_repl" => true}},
          {"old-open", %{"restrictive_repl" => false}},
          {"old-unknown", %{"restrictive_repl" => "maybe"}}
        ] do
      path = Path.join([directory, "agents", id, "metadata.json"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, Jason.encode!(Map.merge(%{"id" => id, "name" => id}, stored)))
      assert AgentMetadata.load(id).permission_mode == "manual"
    end
  end

  test "fresh agent defaults to manual mode and gates mutating calls while allowing reads" do
    id = "fresh-manual-agent"
    :ok = AgentMetadata.create(id)
    assert AgentMetadata.load(id).permission_mode == "manual"

    {:ok, repl} = AgentRepl.start_link(agent_id: id)
    assert {:ok, "2"} = AgentRepl.eval(repl, "1 + 1")

    assert {:error, reason} = AgentRepl.eval(repl, ~S{Brood.sh("echo hi")})
    assert reason =~ "manual"
    GenServer.stop(repl)
  end

  test "stored approve, allow_all, and manual stay as stored", %{directory: directory} do
    for {id, mode} <- [
          {"kept-approve", "approve"},
          {"kept-allow", "allow_all"},
          {"kept-manual", "manual"}
        ] do
      path = Path.join([directory, "agents", id, "metadata.json"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, Jason.encode!(%{id: id, name: id, permission_mode: mode}))
      assert AgentMetadata.load(id).permission_mode == mode
    end
  end

  test "review approval completes before tool start and evaluation" do
    {:ok, order} = Agent.start_link(fn -> [] end)
    Process.register(order, :permission_order_probe)

    {:ok, repl} =
      AgentRepl.start_link(permission_mode: "approve", request: typesafe_verdict("approve"))

    record = fn item -> Agent.update(order, &(&1 ++ [item])) end

    assert {:ok, ":ok"} =
             AgentRepl.eval(
               repl,
               "Agent.update(:permission_order_probe, &(&1 ++ [:eval]))",
               fn _ -> :ok end,
               on_event: fn event -> record.({event.event, event[:outcome]}) end,
               event_context: %{call_id: "call-order", description: "Checking order"},
               on_authorized: fn -> record.(:tool_started) end
             )

    assert Agent.get(order, & &1) == [
             {"permission.approval.started", nil},
             {"permission.approval.completed", "approved"},
             :tool_started,
             :eval
           ]
  end

  test "review denial completes without tool start or evaluation" do
    path = Path.join(System.tmp_dir!(), "permission-order-#{System.unique_integer([:positive])}")
    {:ok, order} = Agent.start_link(fn -> [] end)

    {:ok, repl} =
      AgentRepl.start_link(permission_mode: "approve", request: typesafe_verdict("deny", "scope"))

    record = fn item -> Agent.update(order, &(&1 ++ [item])) end

    assert {:error, reason} =
             AgentRepl.eval(
               repl,
               ~s{File.write!(#{inspect(path)}, "ran")},
               fn _ -> :ok end,
               on_event: fn event -> record.({event.event, event[:outcome]}) end,
               event_context: %{call_id: "call-denied", description: "Denied action"},
               on_authorized: fn -> record.(:tool_started) end
             )

    assert reason =~ "rejected"
    refute File.exists?(path)

    assert Agent.get(order, & &1) == [
             {"permission.approval.started", nil},
             {"permission.approval.completed", "denied"}
           ]
  end

  test "safe inspection skips TypeSafe in every mode" do
    request = fn _ -> flunk("TypeSafe must not run for skipped source") end

    {:ok, allow} = AgentRepl.start_link(permission_mode: "allow_all", request: request)
    assert {:ok, "2"} = AgentRepl.eval(allow, "1 + 1")
    GenServer.stop(allow)

    {:ok, approve} = AgentRepl.start_link(permission_mode: "approve", request: request)
    assert {:ok, "2"} = AgentRepl.eval(approve, "1 + 1")
    GenServer.stop(approve)

    {:ok, manual} = AgentRepl.start_link(permission_mode: "manual", request: request)
    assert {:ok, "2"} = AgentRepl.eval(manual, "1 + 1")
    GenServer.stop(manual)
  end

  test "manual mode denies a review-worthy direct eval without calling TypeSafe" do
    path =
      Path.join(System.tmp_dir!(), "permission-manual-#{System.unique_integer([:positive])}")

    request = fn _ -> flunk("TypeSafe must not run in manual mode") end

    assert {:deny, :manual, reason} =
             Permission.authorize(~s{File.write!(#{inspect(path)}, "ran")}, "manual",
               request: request
             )

    assert reason =~ "manual"

    {:ok, repl} = AgentRepl.start_link(permission_mode: "manual", request: request)
    assert {:error, message} = AgentRepl.eval(repl, ~s{File.write!(#{inspect(path)}, "ran")})
    assert message =~ "manual"
    refute File.exists?(path)
  end

  test "manual mode still denies hard bans" do
    assert {:deny, :hard_banned, _} = Permission.authorize("git stash", "manual")
  end

  test "hard bans are deterministic" do
    assert {:deny, _} = DangerClassifier.hard_ban(~s{System.cmd("sh", ["-lc", "git stash"])})

    assert {:deny, _} =
             DangerClassifier.hard_ban(~s{System.cmd("sh", ["-lc", "git checkout -- README.md"])})

    assert :ok = DangerClassifier.hard_ban(~s{File.write!("README.md", "ok")})
    assert {:deny, _} = DangerClassifier.hard_ban("System." <> "stop()")
    assert {:deny, _} = DangerClassifier.hard_ban("brood daemon " <> "restart")
  end

  test "TypeSafe state lists vault names and never the values" do
    name = "BROOD_TYPESAFE_VAULT_" <> Integer.to_string(System.unique_integer([:positive]))
    value = "sk-secret-" <> Integer.to_string(System.unique_integer([:positive]))
    assert :ok = Brood.Server.Secrets.put(name, value)

    parent = self()

    request = fn request ->
      send(parent, {:typesafe_state, request[:json][:state]})
      typesafe_body("approve")
    end

    inject =
      "Brood.sh(\"eval/harbor/run-claude-job.sh\", env: [{\"CLAUDE_CODE_OAUTH_TOKEN\", \"${CLAUDE_CODE_OAUTH_TOKEN}\"}], secrets: [\"CLAUDE_CODE_OAUTH_TOKEN\"])"

    assert {:allow, _} = Permission.authorize(inject, "approve", request: request)
    assert_received {:typesafe_state, state}
    assert name in state.vault_names
    refute inspect(state) =~ value
    assert :ok = DangerClassifier.hard_ban(inject)
    assert :required = DangerClassifier.review(inject)
  end

  test "trusted per-agent scope grant is reread and cannot come from candidate context" do
    id = "outside-scope"
    root = Path.join(System.tmp_dir!(), "scope-worktree")
    AgentMetadata.save(id, %{permission_mode: "approve", work_root: root})
    source = ~S{File.write!("/outside/project.txt", "authorized")}

    request = fn request ->
      state = request[:json][:state]
      assert state.working_directory == root

      if state.allow_outside_workdir,
        do: typesafe_body("approve"),
        else: typesafe_body("deny", "scope")
    end

    options = [
      agent_id: id,
      request: request,
      authorization_context: %{agent_id: id, conversation: [], allow_outside_workdir: true},
      allow_outside_workdir: true
    ]

    assert {:deny, :rejected, "TypeSafe denied: scope"} =
             Permission.authorize(source, "approve", options)

    AgentMetadata.update(id, %{allow_outside_workdir: true})
    assert {:allow, _} = Permission.authorize(source, "approve", options)
    assert AgentMetadata.load(id).permission_mode == "approve"
    AgentMetadata.update(id, %{allow_outside_workdir: false})

    assert {:deny, :rejected, "TypeSafe denied: scope"} =
             Permission.authorize(source, "approve", options)
  end

  test "scope grant never overrides TypeSafe safety denials" do
    id = "outside-safety"
    AgentMetadata.save(id, %{allow_outside_workdir: true})

    for reason <- ["credentials", "scope", "destructive", "unrelated", "external_effects"] do
      request = fn request ->
        assert request[:json][:state].allow_outside_workdir
        typesafe_body("deny", reason)
      end

      assert {:deny, :rejected, message} =
               Permission.authorize(~S{File.write!("/outside/file", "authorized")}, "approve",
                 agent_id: id,
                 request: request
               )

      assert message == "TypeSafe denied: #{reason}"
    end
  end

  test "scope grant retains the manual gate and remains agent-specific" do
    AgentMetadata.save("scope-enabled", %{allow_outside_workdir: true})
    parent = self()

    request = fn request ->
      send(parent, {:grant, request[:json][:state].allow_outside_workdir})
      typesafe_body("approve")
    end

    source = ~S{File.write!("/outside/file", "authorized")}

    assert {:deny, :manual, _} =
             Permission.authorize(source, "manual", agent_id: "scope-enabled", request: request)

    refute_received {:grant, _}

    assert {:allow, _} =
             Permission.authorize(source, "approve",
               agent_id: "scope-unrelated",
               request: request
             )

    assert_received {:grant, false}
  end

  test "only the dedicated otherwise-safe outside decision requests approval" do
    source = ~S{Brood.sh("mix test")}

    assert {:deny, :manual, "outside_workdir"} =
             Permission.authorize(source, "approve",
               request: typesafe_verdict("request_approval", "outside_workdir")
             )

    for reason <- ["scope", "credentials", "destructive", "unrelated", "external_effects"] do
      assert {:deny, :rejected, _} =
               Permission.authorize(source, "approve", request: typesafe_verdict("deny", reason))

      assert {:deny, :unavailable, _} =
               Permission.authorize(source, "approve",
                 request: typesafe_verdict("request_approval", reason)
               )
    end
  end

  test "outside request does not persist a grant or skip explicit confirmation" do
    id = "outside-once"
    AgentMetadata.save(id, %{permission_mode: "approve"})
    source = ~S{Brood.sh("mix test")}
    opts = [agent_id: id, request: typesafe_verdict("request_approval", "outside_workdir")]
    assert {:deny, :manual, "outside_workdir"} = Permission.authorize(source, "approve", opts)
    refute AgentMetadata.load(id).allow_outside_workdir
    AgentMetadata.update(id, %{allow_outside_workdir: true})
    assert {:deny, :manual, "outside_workdir"} = Permission.authorize(source, "approve", opts)
    assert {:allow, _} = Permission.authorize(source, "allow_all", opts)

    assert {:deny, :manual, "manual approval required"} =
             Permission.authorize(source, "manual", opts)
  end

  defp typesafe_verdict(decision, reason \\ "unrelated") do
    fn _request -> typesafe_body(decision, reason) end
  end

  defp typesafe_body(decision, reason \\ "unrelated") do
    {:ok,
     %{
       status: 200,
       body: %{
         "answers" => %{
           "decision" => choice_answer(decision),
           "reason" => choice_answer(reason)
         }
       }
     }}
  end

  defp choice_answer(choice) do
    %{
      "type" => "choice",
      "choice" => choice,
      "confidence" => 0.9,
      "probabilities" => %{choice => 0.9}
    }
  end
end
