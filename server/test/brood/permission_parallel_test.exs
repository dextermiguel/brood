defmodule Brood.Server.PermissionParallelTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Permission}

  @delay 150

  setup do
    directory =
      Path.join(System.tmp_dir!(), "brood-parallel-#{System.unique_integer([:positive])}")

    previous = System.get_env("BROOD_STATE_DIR")
    previous_key = System.get_env("TYPESAFE_API_KEY")
    System.put_env("BROOD_STATE_DIR", directory)
    System.put_env("TYPESAFE_API_KEY", "ts-test-key")

    on_exit(fn ->
      File.rm_rf!(directory)
      if previous, do: System.put_env("BROOD_STATE_DIR", previous)

      if previous_key,
        do: System.put_env("TYPESAFE_API_KEY", previous_key),
        else: System.delete_env("TYPESAFE_API_KEY")
    end)

    :ok
  end

  defp banned_source, do: "System." <> "stop()"

  defp slow_request do
    fn request ->
      Process.sleep(@delay)
      source = request[:json][:state].elixir

      if String.contains?(source, "unsafe"),
        do: typesafe_body("deny", 0.9),
        else: typesafe_body("approve", 0.9)
    end
  end

  defp gated(label), do: ~s{File.write!("/tmp/#{label}", "x")}

  test "a round of candidates is inspected concurrently and answered in order" do
    sources = for i <- 1..6, do: gated("step #{i}")

    {elapsed, verdicts} =
      :timer.tc(fn ->
        Permission.authorize_many(sources, "approve", request: slow_request())
      end)

    assert length(verdicts) == 6
    assert Enum.all?(verdicts, &match?({:allow, _}, &1))
    assert elapsed < 6 * @delay * 1_000
  end

  test "verdicts stay per-candidate and hard bans still deny inside the batch" do
    sources = [gated("safe read"), gated("unsafe write"), banned_source()]

    assert [
             {:allow, _approved},
             {:deny, :rejected, _},
             {:deny, :hard_banned, _banned}
           ] = Permission.authorize_many(sources, "approve", request: slow_request())
  end

  test "each candidate's approval events carry its own call context" do
    parent = self()
    events = fn event -> send(parent, {:event, event}) end

    candidates = [
      {gated("first"), %{tool: "elixir_repl", call_id: "call-1"}},
      {gated("second"), %{tool: "elixir_repl", call_id: "call-2"}}
    ]

    assert [{:allow, _}, {:allow, _}] =
             Permission.authorize_many(candidates, "approve",
               request: slow_request(),
               on_event: events
             )

    assert_received {:event, %{event: "permission.approval.started", call_id: "call-1"}}
    assert_received {:event, %{event: "permission.approval.completed", call_id: "call-2"}}
  end

  test "a REPL session pre-classifies with its own mode and TypeSafe request" do
    {:ok, repl} = AgentRepl.start_link(permission_mode: "approve", request: slow_request())

    candidates = [{gated("safe one"), %{call_id: "a"}}, {gated("unsafe two"), %{call_id: "b"}}]

    {elapsed, verdicts} = :timer.tc(fn -> AgentRepl.pre_classify(repl, candidates) end)

    assert [{:allow, _}, {:deny, :rejected, _}] = verdicts
    assert elapsed < 2 * @delay * 1_000
    GenServer.stop(repl)
  end

  test "allow_all denies nothing review-worthy without calling TypeSafe" do
    {:ok, repl} =
      AgentRepl.start_link(
        permission_mode: "allow_all",
        request: fn _ -> flunk("TypeSafe must not run") end
      )

    assert [{:allow, _}, {:allow, _}] =
             AgentRepl.pre_classify(repl, [{gated("a"), %{}}, {gated("b"), %{}}])

    GenServer.stop(repl)
  end

  test "a mixed batch calls TypeSafe only for review-worthy candidates" do
    parent = self()

    request = fn request ->
      source = request[:json][:state].elixir
      send(parent, {:typesafe, source})
      typesafe_body("approve", 0.9)
    end

    write = gated("mixed")

    assert [
             {:allow, skip_reason},
             {:allow, _},
             {:deny, :hard_banned, _}
           ] =
             Permission.authorize_many(["1 + 1", write, banned_source()], "approve",
               request: request
             )

    assert skip_reason =~ "no review-worthy operation"
    assert_received {:typesafe, ^write}
    refute_received {:typesafe, "1 + 1"}
  end

  test "allow_all allows inspection that does not warrant review" do
    {:ok, repl} =
      AgentRepl.start_link(
        permission_mode: "allow_all",
        request: fn _ -> flunk("TypeSafe must not run") end
      )

    assert [{:allow, reason}, {:allow, _}] =
             AgentRepl.pre_classify(repl, [{"1 + 1", %{}}, {~S|File.read!("mix.exs")|, %{}}])

    assert reason =~ "no review-worthy operation"
    GenServer.stop(repl)
  end

  test "a pre-authorized eval skips TypeSafe but not the hard bans" do
    parent = self()

    counting = fn request ->
      send(parent, {:typesafe, request[:json][:state].elixir})
      typesafe_body("approve", 0.9)
    end

    {:ok, repl} = AgentRepl.start_link(permission_mode: "approve", request: counting)

    assert {:ok, output} =
             AgentRepl.eval(repl, "1 + 1", fn _ -> :ok end, pre_authorized: "already reviewed")

    assert output =~ "2"
    refute_received {:typesafe, _source}

    assert {:error, reason} =
             AgentRepl.eval(repl, banned_source(), fn _ -> :ok end,
               pre_authorized: "already reviewed"
             )

    assert reason =~ "hard_banned"
    refute_received {:typesafe, _source}

    write = gated("preauth")
    assert {:ok, _} = AgentRepl.eval(repl, write)
    assert_received {:typesafe, ^write}

    GenServer.stop(repl)
  end

  defp typesafe_body(choice, confidence) do
    {:ok,
     %{
       status: 200,
       body: %{
         "answers" => %{
           "decision" => %{
             "type" => "choice",
             "choice" => choice,
             "confidence" => confidence,
             "probabilities" => %{choice => confidence}
           },
           "reason" => %{
             "type" => "choice",
             "choice" => "unrelated",
             "confidence" => 0.9,
             "probabilities" => %{"unrelated" => 0.9}
           }
         }
       }
     }}
  end
end
