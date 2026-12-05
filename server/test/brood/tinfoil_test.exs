defmodule Brood.Server.TinfoilTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{Credentials, Tinfoil}
  alias Brood.Server.Provider.Router

  setup do
    state =
      Path.join(System.tmp_dir!(), "brood-tinfoil-test-#{System.unique_integer([:positive])}")

    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_key = System.get_env("TINFOIL_API_KEY")

    System.put_env("BROOD_STATE_DIR", state)
    System.delete_env("TINFOIL_API_KEY")

    on_exit(fn ->
      File.rm_rf(state)
      restore_env("BROOD_STATE_DIR", previous_state)
      restore_env("TINFOIL_API_KEY", previous_key)
    end)

    :ok
  end

  test "list_models fails closed without spawning proxy when credentials are missing" do
    test_pid = self()

    assert {:error, {:credentials, _}} =
             Tinfoil.list_models(
               ensure_proxy: fn ->
                 send(test_pid, :proxy_started)
                 {:ok, "http://127.0.0.1:49999"}
               end
             )

    refute_received :proxy_started
  end

  test "list_models fails closed when enclave verification fails" do
    System.put_env("TINFOIL_API_KEY", "tf-test-key")

    assert {:error, {:proxy, "sev-snp measurement mismatch"}} =
             Tinfoil.list_models(ensure_proxy: fn -> {:error, "sev-snp measurement mismatch"} end)
  end

  test "list_models queries verified proxy /v1/models, filters non-chat entries, and enriches metadata" do
    assert :ok = Credentials.put("tinfoil", "tf-stored-key")
    test_pid = self()

    http_get = fn url, headers, _opts ->
      send(test_pid, {:models_get, url, headers})

      {:ok,
       %{
         status: 200,
         body: %{
           "data" => [
             %{"id" => "kimi-k3-1-pro"},
             %{"id" => "glm-5-3"},
             %{"id" => "nomic-embed-text"},
             %{"id" => "whisper-large-v3"},
             %{"id" => "voxtral-mini-4b-realtime"},
             %{"id" => "pii-filter"},
             %{"id" => "doc-upload"},
             %{"id" => "websearch"},
             %{"id" => "custom-enclave-chat", "context_length" => 262_144}
           ]
         }
       }}
    end

    assert {:ok, %{models: models, source: :stored}} =
             Tinfoil.list_models(
               proxy_base_url: "http://127.0.0.1:45555",
               http_get: http_get
             )

    assert_received {:models_get, "http://127.0.0.1:45555/v1/models", headers}
    assert {"authorization", "Bearer tf-stored-key"} in headers

    ids = Enum.map(models, & &1.model)
    assert ids == ["custom-enclave-chat", "glm-5-3", "kimi-k3-1-pro"]

    kimi = Enum.find(models, &(&1.model == "kimi-k3-1-pro"))
    assert kimi.context_limit == 1_000_000
    assert kimi.display_name == "Kimi K3.1 Pro"

    custom = Enum.find(models, &(&1.model == "custom-enclave-chat"))
    assert custom.context_limit == 262_144
  end

  test "complete routes through verified proxy with clean OpenAI payload and streams deltas" do
    System.put_env("TINFOIL_API_KEY", "tf-env-key")
    test_pid = self()

    request = fn req ->
      send(test_pid, {:chat_post, req[:url], req[:headers], req[:json]})
      into = Keyword.fetch!(req, :into)
      resp = %{status: 200, headers: %{"content-type" => ["text/event-stream"]}}

      chunks = [
        "data: " <>
          Jason.encode!(%{
            "model" => "glm-5-3",
            "choices" => [%{"delta" => %{"reasoning_content" => "thinking..."}}]
          }) <> "\n\n",
        "data: " <>
          Jason.encode!(%{
            "model" => "glm-5-3",
            "choices" => [
              %{"delta" => %{"content" => "Verified enclave hello!"}, "finish_reason" => "stop"}
            ],
            "usage" => %{"prompt_tokens" => 100, "completion_tokens" => 12, "total_tokens" => 112}
          }) <> "\n\n",
        "data: [DONE]\n\n"
      ]

      Enum.reduce(chunks, {req, resp}, fn chunk, acc ->
        {:cont, next} = into.({:data, chunk}, acc)
        next
      end)

      {:ok, resp}
    end

    deltas = Agent.start_link(fn -> [] end) |> elem(1)

    result =
      Tinfoil.complete(
        [%{"role" => "user", "content" => "hello"}],
        nil,
        fn delta -> Agent.update(deltas, &[delta | &1]) end,
        fn _event -> :ok end,
        fn -> [] end,
        model: "glm-5-3",
        effort: "medium",
        cache_pin: "agent-123",
        proxy_base_url: "http://127.0.0.1:46666",
        request: request
      )

    assert {:ok, %{text: "Verified enclave hello!", model: "glm-5-3", context_limit: 1_000_000}} =
             result

    assert Agent.get(deltas, &Enum.reverse/1) == ["Verified enclave hello!"]

    assert_received {:chat_post, "http://127.0.0.1:46666/v1/chat/completions", headers, body}
    assert {"authorization", "Bearer tf-env-key"} in headers
    assert body.model == "glm-5-3"
    assert body.reasoning_effort == "high"
    refute Map.has_key?(body, :thinking)
    refute Map.has_key?(body, :tool_stream)
    refute Map.has_key?(body, :prompt_cache_key)
  end

  test "complete fails closed without making HTTP requests when enclave verification fails" do
    System.put_env("TINFOIL_API_KEY", "tf-env-key")
    test_pid = self()

    result =
      Tinfoil.complete(
        [%{"role" => "user", "content" => "secret prompt"}],
        nil,
        fn _ -> :ok end,
        fn _ -> :ok end,
        fn -> [] end,
        ensure_proxy: fn -> {:error, "TLS key pin rejected"} end,
        request: fn _req ->
          send(test_pid, :http_called)
          {:ok, %{status: 200}}
        end
      )

    assert {:error, msg} = result
    assert msg =~ "Tinfoil enclave verification failed"
    assert msg =~ "TLS key pin rejected"
    refute_received :http_called
  end

  test "Router maps proxy verification error to unavailable models" do
    System.put_env("TINFOIL_API_KEY", "tf-env-key")

    models =
      Router.available_models(ensure_proxy: fn -> {:error, "rekor inclusion proof invalid"} end)
      |> Enum.filter(&(&1.provider == "tinfoil"))

    assert length(models) >= 1
    assert Enum.all?(models, &(not &1.available))
    assert Enum.all?(models, &(&1.reason =~ "enclave verification failed"))
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
