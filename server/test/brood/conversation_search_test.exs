defmodule Brood.Server.ConversationSearchTest do
  # Not async: swaps BROOD_STATE_DIR.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, ConversationStore, Dispatch}

  @tag :tmp_dir
  test "search finds user/assistant hits across agents, newest first", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok = AgentMetadata.create("a1")
    :ok = AgentMetadata.update("a1", %{name: "alpha"})
    :ok = AgentMetadata.create("a2")
    :ok = AgentMetadata.update("a2", %{name: "beta"})

    :ok = ConversationStore.append_message(%{role: "user", text: "implement the widget"}, "a1")
    :ok = ConversationStore.append_message(%{role: "assistant", text: "done with widget"}, "a1")
    :ok = ConversationStore.append_message(%{role: "user", text: "unrelated"}, "a2")
    :ok = ConversationStore.append_message(%{role: "assistant", text: "later widget fix"}, "a2")

    hits = ConversationStore.search("widget")
    assert length(hits) == 3
    assert Enum.all?(hits, &String.contains?(String.downcase(&1.text), "widget"))
    assert hd(hits).agent_id == "a2"
    assert hd(hits).name == "beta"
    assert Enum.map(hits, & &1.role) == ["assistant", "assistant", "user"]
  end

  @tag :tmp_dir
  test "search can restrict agent and include tool output", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok = ConversationStore.append_message(%{role: "user", text: "run calc"}, "alpha")

    :ok =
      ConversationStore.append_message(
        %{
          role: "tool",
          tool: "elixir_repl",
          call_id: "c1",
          code: "1 + 1",
          status: "success",
          output: "special-token-xyz"
        },
        "alpha"
      )

    :ok =
      ConversationStore.append_message(
        %{role: "user", text: "special-token-xyz elsewhere"},
        "beta"
      )

    assert ConversationStore.search("special-token-xyz", agent_id: "alpha") == []

    hits =
      ConversationStore.search("special-token-xyz", agent_id: "alpha", include_tools: true)

    assert [%{agent_id: "alpha", role: "tool"}] = hits
    assert hd(hits).text =~ "special-token-xyz"
  end

  @tag :tmp_dir
  test "include_retired scans retired-agents trees", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    retired = Path.join([tmp, "retired-agents-test", "old-1"])
    File.mkdir_p!(retired)
    File.write!(Path.join(retired, "metadata.json"), ~s({"id":"old-1","name":"veteran"}\n))

    path = Path.join(retired, "conversation.jsonl")

    event =
      Jason.encode!(%{
        event: "message",
        role: "user",
        text: "ancient retired secret",
        at: "2020-01-01T00:00:00Z"
      })

    File.write!(path, event <> "\n")

    assert ConversationStore.search("ancient retired") == []

    assert [%{agent_id: "old-1", name: "veteran", text: "ancient retired secret"}] =
             ConversationStore.search("ancient retired", include_retired: true)
  end

  @tag :tmp_dir
  test "Brood.search delegates to the store", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok = ConversationStore.append_message(%{role: "user", text: "find me please"}, "z")
    assert [%{agent_id: "z", text: "find me please"}] = Brood.search("find me")
    assert Brood.search("   ") == []
  end

  @tag :tmp_dir
  test "case-insensitive search returns user and assistant hits with snippets", %{tmp_dir: tmp} do
    isolate_state!(tmp)
    {assistant_agent, user_agent} = seed_search_pair()

    assert %{results: results} =
             Dispatch.handle(%{
               "id" => "search-foo",
               "method" => "conversation.search",
               "params" => %{"query" => "foo"}
             })

    assert length(results) == 2

    assistant_hit = Enum.find(results, &(&1.agent_id == assistant_agent.id))
    user_hit = Enum.find(results, &(&1.agent_id == user_agent.id))

    assert assistant_hit.role == "assistant"
    assert assistant_hit.snippet != ""
    assert user_hit.role == "user"
    assert user_hit.snippet != ""
  end

  @tag :tmp_dir
  test "empty query returns an error", %{tmp_dir: tmp} do
    isolate_state!(tmp)

    assert %{error: "empty query"} =
             Dispatch.handle(%{
               "id" => "search-empty",
               "method" => "conversation.search",
               "params" => %{"query" => "   "}
             })
  end

  @tag :tmp_dir
  test "archived agent hits are included only when archived is requested", %{tmp_dir: tmp} do
    isolate_state!(tmp)
    {assistant_agent, user_agent} = seed_search_pair()
    {:ok, _} = Agents.update_metadata(user_agent.id, %{archived: true})

    assert %{results: active} =
             Dispatch.handle(%{
               "id" => "search-active",
               "method" => "conversation.search",
               "params" => %{"query" => "foo"}
             })

    assert Enum.map(active, & &1.agent_id) == [assistant_agent.id]

    assert %{results: with_archived} =
             Dispatch.handle(%{
               "id" => "search-archived",
               "method" => "conversation.search",
               "params" => %{"query" => "foo", "archived" => true}
             })

    assert Enum.sort(Enum.map(with_archived, & &1.agent_id)) ==
             Enum.sort([assistant_agent.id, user_agent.id])
  end

  defp isolate_state!(tmp) do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)
  end

  defp seed_search_pair do
    {:ok, assistant_agent} = Agents.create()
    {:ok, user_agent} = Agents.create()
    {:ok, _} = Agents.update_metadata(assistant_agent.id, %{name: "Alpha"})
    {:ok, _} = Agents.update_metadata(user_agent.id, %{name: "Beta"})
    :ok = ConversationStore.append_message(%{role: "user", text: "hello"}, assistant_agent.id)

    :ok =
      ConversationStore.append_message(%{role: "assistant", text: "foo bar"}, assistant_agent.id)

    :ok = ConversationStore.append_message(%{role: "user", text: "Foo Baz"}, user_agent.id)

    on_exit(fn ->
      Agents.delete(assistant_agent.id)
      Agents.delete(user_agent.id)
    end)

    {assistant_agent, user_agent}
  end
end
