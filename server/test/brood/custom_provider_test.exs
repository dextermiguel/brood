defmodule Brood.Server.CustomProviderTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Credentials, CustomProvider}
  alias Brood.Server.Provider.Router

  setup do
    previous_state = System.get_env("BROOD_STATE_DIR")
    state = Path.join(System.tmp_dir!(), "brood-custom-#{System.unique_integer([:positive])}")
    File.mkdir_p!(state)
    System.put_env("BROOD_STATE_DIR", state)
    Router.clear_remembered_limits()

    on_exit(fn ->
      Router.clear_remembered_limits()
      File.rm_rf(state)

      if previous_state do
        System.put_env("BROOD_STATE_DIR", previous_state)
      else
        System.put_env(
          "BROOD_STATE_DIR",
          Application.fetch_env!(:brood_server, :test_state_dir)
        )
      end
    end)

    :ok
  end

  test "configure_provider probes a custom host, stores it, and leaves model selection alone" do
    parent = self()

    transport = fn request ->
      send(parent, {:probe, request})
      {:ok, %{status: 200, body: catalog_body()}}
    end

    assert {:ok, result} =
             Brood.configure_provider("acme-gateway", "https://api.acme-gateway.com",
               key: "sk-acme-test",
               label: "Acme",
               default_model: "gpt-5.6-sol",
               request: transport
             )

    assert_receive {:probe, probe}
    assert probe[:url] == "https://api.acme-gateway.com/v1/models"
    assert {"authorization", "Bearer sk-acme-test"} in probe[:headers]

    assert result.provider == "acme-gateway"
    assert result.host == "https://api.acme-gateway.com"
    assert result.default_model == "gpt-5.6-sol"
    assert Enum.any?(result.models, &(&1.model == "gpt-5.6-sol"))

    assert Router.supported?("acme-gateway")

    assert %{provider: "acme-gateway", model: "gpt-5.6-sol"} =
             Router.provider_default_model("acme-gateway")

    assert {:ok, cred} = Credentials.resolve("acme-gateway")
    assert cred.type == :openai
    assert cred.host == "https://api.acme-gateway.com"
    assert cred.key == "sk-acme-test"
    assert cred.protocol == :chat_completions
    assert cred.label == "Acme"

    report = Credentials.report()
    status = Enum.find(report.providers, &(&1.provider == "acme-gateway"))
    assert status.configured
    refute inspect(status) =~ "sk-acme-test"
    refute Jason.encode!(report) =~ "sk-acme-test"

    known = Router.known_models()
    assert Enum.any?(known, &(&1.provider == "acme-gateway" and &1.model == "gpt-5.6-sol"))
  end

  test "available_models and complete dispatch through the registered custom provider" do
    parent = self()

    assert :ok =
             Credentials.put_custom_provider("acme-gateway", "https://api.acme-gateway.com",
               key: "sk-acme-test",
               protocol: :chat_completions,
               default_model: "gpt-5.6-sol",
               label: "Acme"
             )

    catalog = fn request ->
      url = request[:url] || ""

      if String.contains?(url, "api.acme-gateway.com") do
        send(parent, {:catalog, request})
        {:ok, %{status: 200, body: catalog_body()}}
      else
        {:ok, %{status: 401, body: "skip"}}
      end
    end

    models = Router.available_models(request: catalog)
    assert_receive {:catalog, catalog_request}
    assert catalog_request[:url] == "https://api.acme-gateway.com/v1/models"

    teamo = Enum.filter(models, &(&1.provider == "acme-gateway" and &1.available))
    assert Enum.any?(teamo, &(&1.model == "claude-sonnet-5"))
    assert Enum.any?(teamo, &(&1.model == "gpt-5.6-sol" and &1.context_limit == 1_050_000))

    transport = fn request ->
      send(parent, {:complete, request})
      response = %Req.Response{status: 200}
      request[:into].({:data, final_chunk()}, {request, response})
      {:ok, response}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "hello"}} =
             Router.complete(
               "acme-gateway",
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               model: "gpt-5.6-sol"
             )

    assert_receive {:complete, complete}
    assert complete[:url] == "https://api.acme-gateway.com/v1/chat/completions"
    assert {"authorization", "Bearer sk-acme-test"} in complete[:headers]
    assert complete[:json].model == "gpt-5.6-sol"
    assert hd(complete[:json].messages)["role"] == "system"
    assert Enum.any?(complete[:json].messages, &(&1["content"] == "hi"))
    GenServer.stop(repl)
  end

  test "an unregistered custom slug is not dispatchable" do
    refute CustomProvider.known?("acme-gateway")

    assert {:error, "unsupported provider: \"acme-gateway\""} =
             Router.complete(
               "acme-gateway",
               [],
               self(),
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               []
             )
  end

  defp catalog_body do
    %{
      "data" => [
        %{"id" => "gpt-5.6-sol", "context_length" => 1_050_000},
        %{"id" => "claude-sonnet-5", "context_length" => 200_000}
      ]
    }
  end

  defp final_chunk do
    event = %{
      "model" => "gpt-5.6-sol",
      "choices" => [
        %{"index" => 0, "delta" => %{"content" => "hello"}, "finish_reason" => "stop"}
      ]
    }

    "data: #{Jason.encode!(event)}\n\n"
  end
end
