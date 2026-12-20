defmodule Brood.Server.TelegramTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Telegram.{Bot, Client, Config, Store}

  defmodule FakeAgents do
    def subscribe(_subscriber), do: :ok

    def create(options) do
      send(Process.whereis(:telegram_test_observer), :agent_created)
      send(Process.whereis(:telegram_test_observer), {:agent_create_options, options})
      {:ok, %{id: "telegram-agent"}}
    end

    def snapshot("telegram-agent"),
      do:
        {:ok,
         %{
           status: "running",
           provider: "codex",
           model: "gpt-5.6-luna",
           permission_mode: "allow_all",
           messages: [
             %{role: "user", text: "how's it going?"},
             %{role: "assistant", text: "All green — nothing outstanding."},
             %{role: "reasoning", text: "internal scratch, must not surface"}
           ]
         }}

    def snapshot(_id), do: {:error, "unknown agent"}

    def context("telegram-agent"),
      do: %{used: 68_400, limit: 200_000, used_pct: 34.2, headroom: 131_600, source: :estimated}

    def context(_id), do: {:error, "unknown agent"}

    def steer(id, text) do
      send(Process.whereis(:telegram_test_observer), {:steered, id, text})
      {:ok, %{status: "running"}}
    end

    def steer(id, text, attachments) do
      send(
        Process.whereis(:telegram_test_observer),
        {:steered_with_attachments, id, text, attachments}
      )

      {:ok, %{status: "running"}}
    end

    def cancel(id) do
      send(Process.whereis(:telegram_test_observer), {:cancelled, id})
      {:ok, %{status: "idle"}}
    end

    def list, do: [%{id: "telegram-agent", name: "telegram", archived: false}]

    def compact(id, focus \\ nil) do
      send(Process.whereis(:telegram_test_observer), {:compact_requested, id, focus})
      {:ok, %{status: "compacting"}}
    end

    def update_metadata(id, changes) do
      send(Process.whereis(:telegram_test_observer), {:metadata_updated, id, changes})

      {:ok,
       %{
         id: id,
         provider: Map.get(changes, :provider, "codex"),
         model: Map.get(changes, :model, "gpt-5.6-luna"),
         permission_mode: Map.get(changes, :permission_mode, "allow_all")
       }}
    end
  end

  defmodule SecretAgents do
    def subscribe(_subscriber), do: :ok

    def create(_options), do: {:ok, %{id: "telegram-agent"}}

    def snapshot("telegram-agent") do
      {:ok,
       %{
         status: "idle",
         pending_secret: %{
           name: "EXA_API_KEY",
           prompt: "Enter the Exa API key",
           hint: "Starts with exa-"
         }
       }}
    end

    def store_secret(id, value) do
      send(Process.whereis(:telegram_test_observer), {:secret_stored, id, value})
      :ok
    end

    def cancel_secret(id) do
      send(Process.whereis(:telegram_test_observer), {:secret_cancelled, id})
      :ok
    end

    def steer(id, text) do
      send(Process.whereis(:telegram_test_observer), {:steered, id, text})
      {:ok, %{status: "running"}}
    end
  end

  defmodule SnapshotExitAgents do
    def subscribe(_subscriber), do: :ok
    def snapshot(_id), do: exit(:snapshot_unavailable)
  end

  defmodule AttachAgents do
    def subscribe(_subscriber), do: :ok

    def steer(id, text) do
      send(Process.whereis(:telegram_test_observer), {:steered, id, text})
      {:ok, %{status: "running"}}
    end

    def list,
      do: [
        %{
          id: "telegram-agent",
          name: "telegram",
          status: "idle",
          preview: "Brood controls",
          channel_owner: "telegram",
          last_active_at: "2026-01-01T00:00:00Z",
          archived: false
        },
        %{
          id: "terminal-agent",
          name: "checkout-flow",
          status: "running",
          preview: "Reworking the payment form",
          project_root: "/home/user/checkout",
          channel_owner: nil,
          last_active_at: "2026-02-01T00:00:00Z",
          archived: false
        }
      ]
  end

  defmodule DaemonAgents do
    def subscribe(_subscriber), do: :ok

    def list,
      do: [
        %{id: "w1", name: "worker", status: "running", archived: false},
        %{id: "i1", name: "idle-one", status: "idle", archived: false},
        %{id: "i2", name: "idle-two", status: "idle", archived: false},
        %{id: "old", name: "retired", status: "inactive", archived: true}
      ]
  end

  setup do
    Process.register(self(), :telegram_test_observer)

    previous_rich_drafts =
      Application.get_env(:brood_server, :telegram_rich_drafts_enabled, :missing)

    Application.put_env(:brood_server, :telegram_rich_drafts_enabled, true)

    on_exit(fn ->
      case previous_rich_drafts do
        :missing -> Application.delete_env(:brood_server, :telegram_rich_drafts_enabled)
        value -> Application.put_env(:brood_server, :telegram_rich_drafts_enabled, value)
      end
    end)

    # Unique across VM runs, not just within one: a bot's final poll write can
    # recreate this directory after on_exit cleanup, and a later mix test run's
    # unique_integer counter restarts and would collide with the stale dir.
    directory =
      Path.join(
        System.tmp_dir!(),
        "brood-telegram-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn ->
      if Process.whereis(:telegram_test_observer), do: Process.unregister(:telegram_test_observer)
      # Bots trap exits, so their terminate/2 (and any in-flight poll task) can
      # still write into the state dir while it is being removed, which makes
      # rm_rf race against directory recreation. Kill them first and wait.
      kill_bots()
      remove_directory(directory)
    end)

    %{directory: directory}
  end

  defp kill_bots do
    for pid <- Process.list(),
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary) || :none],
        {Bot, :init, 1} == Keyword.get(dictionary, :"$initial_call") do
      reference = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^reference, :process, ^pid, _reason} -> :ok
      after
        1_000 -> :ok
      end
    end

    :ok
  end

  defp remove_directory(directory, attempts \\ 20) do
    case File.rm_rf(directory) do
      {:ok, _} ->
        :ok

      {:error, _reason, _path} when attempts > 1 ->
        Process.sleep(10)
        remove_directory(directory, attempts - 1)

      {:error, _reason, _path} ->
        :ok
    end
  end

  test "store persists channel state with owner-only permissions", %{directory: directory} do
    store = Store.new(Path.join(directory, "offset.json"))

    assert {:ok, 0} = Store.load(store, "next_update_id", 0)
    assert :ok = Store.save(store, %{"next_update_id" => 42})
    assert {:ok, 42} = Store.load(store, "next_update_id", 0)
    assert File.stat!(store.path).mode |> Bitwise.band(0o777) == 0o600
  end

  test "persistent config enables Telegram without shell environment", %{directory: directory} do
    previous =
      Map.new(
        ["BROOD_STATE_DIR", "BROOD_TELEGRAM_ENABLED", "BROOD_TELEGRAM_ALLOWED_USER_ID"],
        &{&1, System.get_env(&1)}
      )

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    System.put_env("BROOD_STATE_DIR", directory)
    System.delete_env("BROOD_TELEGRAM_ENABLED")
    System.delete_env("BROOD_TELEGRAM_ALLOWED_USER_ID")
    File.mkdir_p!(Path.join(directory, "credentials"))
    File.mkdir_p!(Path.join(directory, "telegram"))
    File.write!(Path.join([directory, "credentials", "telegram-token"]), "test-token\n")

    File.write!(
      Path.join([directory, "telegram", "config.json"]),
      Jason.encode!(%{enabled: true, allowed_user_id: 123})
    )

    assert {:ok, options} = Config.load()
    assert options[:token] == "test-token"
    assert options[:allowed_user_ids] == [123]
  end

  test "multiple allowed users are accepted while an outsider is ignored", %{directory: directory} do
    client =
      fake_client([
        %{
          "update_id" => 1,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "first allowed"
          }
        },
        %{
          "update_id" => 2,
          "message" => %{
            "from" => %{"id" => 456},
            "chat" => %{"id" => 789},
            "text" => "second allowed"
          }
        },
        %{
          "update_id" => 3,
          "message" => %{
            "from" => %{"id" => 999},
            "chat" => %{"id" => 999},
            "text" => "outsider"
          }
        }
      ])

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_ids: [123, 456],
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive :agent_created
    assert_receive {:steered, "telegram-agent", "first allowed"}
    assert_receive {:steered, "telegram-agent", "second allowed"}
    refute_receive {:steered, "telegram-agent", "outsider"}, 50
  end

  test "/compact reports compacting start and replaced summary marker", %{directory: directory} do
    :ok =
      Store.save(Store.new(Path.join(directory, "binding.json")), %{
        "binding" => %{"agent_id" => "telegram-agent", "chat_id" => 456}
      })

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client:
          fake_client([
            %{
              "update_id" => 10,
              "message" => %{
                "chat" => %{"id" => 456},
                "from" => %{"id" => 123},
                "text" => "/compact keep auth notes"
              }
            }
          ]),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)
    assert_receive {:compact_requested, "telegram-agent", "keep auth notes"}

    send(
      bot,
      {:conversation_event, %{event: "conversation.compacting", agent_id: "telegram-agent"}}
    )

    assert_receive {:telegram_request, "sendMessage", %{chat_id: 456, text: start_text}}
    assert start_text =~ "Compacting"

    send(bot, {
      :conversation_event,
      %{
        event: "conversation.replaced",
        agent_id: "telegram-agent",
        conversation: %{
          messages: [
            %{role: "system", kind: "compaction", text: "✂ Context compacted · older"},
            %{role: "user", kind: "summary", text: "## Compacted conversation summary"},
            %{
              role: "system",
              kind: "compaction",
              text: "✂ Context compacted · 92% → 12% · summarized 14 messages"
            }
          ]
        }
      }
    })

    assert_receive {:telegram_request, "sendMessage", %{chat_id: 456, text: done_text}}
    assert done_text =~ "92% → 12%"
    assert :sys.get_state(bot).pending_compaction_agent_id == nil
  end

  test "compaction failure surfaces error message to Telegram user", %{directory: directory} do
    :ok =
      Store.save(Store.new(Path.join(directory, "binding.json")), %{
        "binding" => %{"agent_id" => "telegram-agent", "chat_id" => 456}
      })

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client:
          fake_client([
            %{
              "update_id" => 11,
              "message" => %{
                "chat" => %{"id" => 456},
                "from" => %{"id" => 123},
                "text" => "/compact"
              }
            }
          ]),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)
    assert_receive {:compact_requested, "telegram-agent", nil}

    send(bot, {
      :conversation_event,
      %{
        event: "conversation.compact_skipped",
        agent_id: "telegram-agent",
        reason: "summarizer failed: HTTP 503"
      }
    })

    assert_receive {:telegram_request, "sendMessage", %{chat_id: 456, text: text}}
    assert text =~ "Could not compact"
    assert text =~ "HTTP 503"
    assert :sys.get_state(bot).pending_compaction_agent_id == nil
  end

  test "pending secret text is stored without steering or echoing and its source is deleted", %{
    directory: directory
  } do
    secret = "exa-super-secret"

    :ok =
      Store.save(Store.new(Path.join(directory, "binding.json")), %{
        "binding" => %{"agent_id" => "telegram-agent", "chat_id" => 456}
      })

    update = %{
      "update_id" => 1,
      "message" => %{
        "message_id" => 77,
        "from" => %{"id" => 123},
        "chat" => %{"id" => 456, "type" => "private"},
        "text" => secret
      }
    }

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client([update]),
        allowed_user_id: 123,
        state_dir: directory,
        agents: SecretAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive {:telegram_request, "deleteMessage", %{chat_id: 456, message_id: 77}}
    assert_receive {:secret_stored, "telegram-agent", ^secret}
    refute_receive {:steered, "telegram-agent", _text}, 50
    refute_receive {:telegram_request, "sendMessage", %{text: ^secret}}, 50
  end

  test "pending secret fails closed when Telegram cannot delete the source", %{
    directory: directory
  } do
    secret = "must-not-be-stored"

    :ok =
      Store.save(Store.new(Path.join(directory, "binding.json")), %{
        "binding" => %{"agent_id" => "telegram-agent", "chat_id" => 456}
      })

    update = %{
      "update_id" => 1,
      "message" => %{
        "message_id" => 79,
        "from" => %{"id" => 123},
        "chat" => %{"id" => 456, "type" => "private"},
        "text" => secret
      }
    }

    client =
      Client.new(
        token: "test-token",
        request: fn options ->
          method = options[:url] |> String.split("/") |> List.last()

          send(
            Process.whereis(:telegram_test_observer),
            {:telegram_request, method, options[:form]}
          )

          case method do
            "getUpdates" ->
              {:ok, %{status: 200, body: %{"ok" => true, "result" => [update]}}}

            "deleteMessage" ->
              {:ok, %{status: 400, body: %{"ok" => false, "description" => "cannot delete"}}}

            "sendMessage" ->
              {:ok, %{status: 200, body: %{"ok" => true, "result" => %{"message_id" => 101}}}}

            _ ->
              {:ok, %{status: 200, body: %{"ok" => true, "result" => true}}}
          end
        end
      )

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: SecretAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive {:telegram_request, "deleteMessage", _}
    assert_receive {:telegram_request, "sendMessage", %{text: warning}}
    assert warning =~ "was not stored"
    refute warning =~ secret
    refute_receive {:secret_stored, _, _}, 50
    refute_receive {:steered, _, _}, 50
  end

  test "/cancel declines a pending secret instead of steering it", %{directory: directory} do
    :ok =
      Store.save(Store.new(Path.join(directory, "binding.json")), %{
        "binding" => %{"agent_id" => "telegram-agent", "chat_id" => 456}
      })

    update = %{
      "update_id" => 1,
      "message" => %{
        "message_id" => 78,
        "from" => %{"id" => 123},
        "chat" => %{"id" => 456},
        "text" => "/cancel"
      }
    }

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client([update]),
        allowed_user_id: 123,
        state_dir: directory,
        agents: SecretAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive {:secret_cancelled, "telegram-agent"}
    refute_receive {:secret_stored, _, _}, 50
    refute_receive {:steered, "telegram-agent", _text}, 50
  end

  test "secret lifecycle events render safe Telegram guidance", %{directory: directory} do
    update = %{
      "update_id" => 1,
      "message" => %{
        "from" => %{"id" => 123},
        "chat" => %{"id" => 456},
        "text" => "bind this chat"
      }
    }

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client([update]),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "bind this chat"}

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "secret.pending",
        secret: %{
          name: "EXA_API_KEY",
          prompt: "Enter the Exa API key",
          hint: "Starts with exa-"
        }
      }
    })

    assert_receive {:telegram_request, "sendMessage", %{text: pending_text}}
    assert pending_text =~ "EXA_API_KEY"
    assert pending_text =~ "Enter the Exa API key"
    assert pending_text =~ "Telegram receives it"
    assert pending_text =~ "/cancel"

    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "secret.cleared"}})

    assert_receive {:telegram_request, "sendMessage", %{text: "🔐 Secret request cleared."}}
  end

  test "permission command and inline control use the shared Agents authority", %{
    directory: directory
  } do
    client =
      fake_client([
        %{
          "update_id" => 1,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "/permission"
          }
        },
        %{
          "update_id" => 2,
          "callback_query" => %{
            "id" => "permission-callback",
            "from" => %{"id" => 123},
            "data" => "brood:permission:approve",
            "message" => %{"message_id" => 9, "chat" => %{"id" => 456}}
          }
        }
      ])

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive :agent_created
    assert_receive {:metadata_updated, "telegram-agent", %{permission_mode: "approve"}}

    assert_receive {:telegram_request, "answerCallbackQuery",
                    %{callback_query_id: "permission-callback"}}

    # Completing the workflow retires the inline permission menu.
    assert_receive {:telegram_request, "editMessageReplyMarkup",
                    %{chat_id: 456, message_id: 9, reply_markup: empty}}

    assert Jason.decode!(empty) == %{"inline_keyboard" => []}
  end

  test "/model walks provider then model, switching through the shared Agents authority", %{
    directory: directory
  } do
    client =
      fake_client([
        %{
          "update_id" => 1,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "/model"
          }
        },
        %{
          "update_id" => 2,
          "callback_query" => %{
            "id" => "provider-callback",
            "from" => %{"id" => 123},
            "data" => "brood:model-provider:anthropic",
            "message" => %{"message_id" => 9, "chat" => %{"id" => 456}}
          }
        },
        %{
          "update_id" => 3,
          "callback_query" => %{
            "id" => "model-callback",
            "from" => %{"id" => 123},
            "data" => "brood:model:anthropic/claude-opus-5",
            "message" => %{"message_id" => 10, "chat" => %{"id" => 456}}
          }
        },
        %{
          "update_id" => 4,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "/model gpt-5.6-sol"
          }
        }
      ])

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        models: fn ->
          [
            %{provider: "codex", model: "gpt-5.6-luna", available: true},
            %{provider: "anthropic", model: "claude-opus-5", available: true},
            %{provider: "openai", model: "gpt-5.2", available: false}
          ]
        end,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive :agent_created

    # /model replies with the current model and a picker of available
    # providers, marked with the current provider and model counts.
    assert_receive {:telegram_request, "sendMessage", %{text: text, reply_markup: markup}}
    assert text =~ "Current model: codex/gpt-5.6-luna"
    keyboard = Jason.decode!(markup)["inline_keyboard"]
    labels = for row <- keyboard, button <- row, do: {button["text"], button["callback_data"]}
    assert {"✓ codex (1)", "brood:model-provider:codex"} in labels
    assert {"anthropic (1)", "brood:model-provider:anthropic"} in labels
    assert {"Cancel", "brood:model-cancel"} in labels
    refute Enum.any?(labels, fn {label, _} -> label =~ "openai" end)

    # Choosing a provider edits the same message in place with that
    # provider's models; the chat gains no extra messages.
    assert_receive {:telegram_request, "editMessageText",
                    %{message_id: 9, text: provider_text, reply_markup: provider_markup}}

    assert provider_text =~ "Choose a anthropic model:"
    provider_keyboard = Jason.decode!(provider_markup)["inline_keyboard"]

    provider_labels =
      for row <- provider_keyboard, button <- row, do: {button["text"], button["callback_data"]}

    assert {"claude-opus-5", "brood:model:anthropic/claude-opus-5"} in provider_labels
    assert {"← Providers", "brood:model"} in provider_labels
    assert {"Cancel", "brood:model-cancel"} in provider_labels
    refute Enum.any?(provider_labels, fn {label, _} -> label =~ "gpt-5.6-luna" end)

    assert_receive {:telegram_request, "answerCallbackQuery",
                    %{callback_query_id: "provider-callback"}}

    # Choosing a model switches provider and model through Agents.update_metadata
    # and settles the menu message in place.
    assert_receive {:metadata_updated, "telegram-agent",
                    %{provider: "anthropic", model: "claude-opus-5"}}

    assert_receive {:telegram_request, "editMessageText", %{message_id: 10, text: switched_text}}

    assert switched_text =~ "Model changed to anthropic/claude-opus-5."

    assert_receive {:telegram_request, "answerCallbackQuery",
                    %{callback_query_id: "model-callback"}}

    # A bare model name keeps the agent's current provider.
    assert_receive {:metadata_updated, "telegram-agent",
                    %{provider: "codex", model: "gpt-5.6-sol"}}
  end

  test "switching a non-empty conversation to Claude Code offers continue or cancel",
       %{directory: directory} do
    defmodule ClaudeChoiceAgents do
      def subscribe(_subscriber), do: :ok
      def create(_options), do: {:ok, %{id: "telegram-agent"}}
      def list, do: [%{id: "telegram-agent", name: "telegram", archived: false}]

      def snapshot("telegram-agent"),
        do:
          {:ok,
           %{
             status: "idle",
             provider: "codex",
             model: "gpt-5.6-luna",
             messages: [%{role: "user", text: "hello"}],
             claude_session_compatible: false,
             claude_session_model: nil
           }}

      def snapshot(_id), do: {:error, "unknown agent"}

      def update_metadata(id, changes) do
        send(Process.whereis(:telegram_test_observer), {:metadata_updated, id, changes})
        {:ok, %{id: id}}
      end
    end

    client =
      fake_client([
        %{
          "update_id" => 1,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "/model claude_code/claude-opus-5"
          }
        },
        %{
          "update_id" => 2,
          "callback_query" => %{
            "id" => "continue-callback",
            "from" => %{"id" => 123},
            "data" => "brood:model-continue:claude_code/claude-opus-5",
            "message" => %{"message_id" => 9, "chat" => %{"id" => 456}}
          }
        },
        %{
          "update_id" => 3,
          "callback_query" => %{
            "id" => "cancel-callback",
            "from" => %{"id" => 123},
            "data" => "brood:model-cancel",
            "message" => %{"message_id" => 11, "chat" => %{"id" => 456}}
          }
        }
      ])

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: ClaudeChoiceAgents,
        models: fn -> [%{provider: "claude_code", model: "claude-opus-5", available: true}] end,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive {:telegram_request, "sendMessage", %{text: text, reply_markup: markup}}
    assert text =~ "No compatible Claude Code session exists for claude-opus-5"
    keyboard = Jason.decode!(markup)["inline_keyboard"]
    labels = for row <- keyboard, button <- row, do: {button["text"], button["callback_data"]}
    assert {"Continue", "brood:model-continue:claude_code/claude-opus-5"} in labels
    refute Enum.any?(labels, fn {label, _} -> label == "Create new conversation" end)
    assert {"Cancel", "brood:model-cancel"} in labels

    assert_receive {:metadata_updated, "telegram-agent",
                    %{provider: "claude_code", model: "claude-opus-5"}}

    assert_receive {:telegram_request, "editMessageText", %{message_id: 9, text: continue_text}}
    assert continue_text =~ "Model changed to claude_code/claude-opus-5."

    assert_receive {:telegram_request, "editMessageText", %{message_id: 11, text: cancel_text}}
    assert cancel_text =~ "Model switch cancelled."
    assert Process.alive?(bot)
  end

  test "a pending question renders buttons, collects the pick, and answers the agent", %{
    directory: directory
  } do
    batches = [
      [
        %{
          "update_id" => 1,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "/status"
          }
        }
      ],
      [
        %{
          "update_id" => 2,
          "callback_query" => %{
            "id" => "qa-pick",
            "from" => %{"id" => 123},
            "data" => "brood:qa:pick:0",
            "message" => %{"message_id" => 101, "chat" => %{"id" => 456}}
          }
        }
      ]
    ]

    {:ok, bot} = start_question_bot(directory, batches)

    send(bot, :poll)
    assert_receive :agent_created
    assert_receive {:telegram_request, "sendMessage", %{text: "Active agent" <> _}}

    send(bot, {:conversation_event, single_question_event()})

    assert_receive {:telegram_request, "sendMessage", %{text: text, reply_markup: markup}}
    assert text =~ "HTTP\n❓ Which HTTP client should we use?"
    assert text =~ "1. Req (Recommended) — Modern, built on Finch"
    keyboard = Jason.decode!(markup)["inline_keyboard"]
    labels = for row <- keyboard, button <- row, do: {button["text"], button["callback_data"]}
    assert {"Req (Recommended)", "brood:qa:pick:0"} in labels
    assert {"Tesla", "brood:qa:pick:1"} in labels
    assert {"✍️ Other", "brood:qa:other"} in labels
    assert {"Dismiss", "brood:qa:dismiss"} in labels

    send(bot, :poll)

    assert_receive {:steered, "telegram-agent", "HTTP: Req (Recommended)"}

    assert_receive {:telegram_request, "editMessageText", %{message_id: 101, text: settled}}
    assert settled =~ "✅ HTTP: Req (Recommended)"
    assert Process.alive?(bot)
  end

  test "multiselect questions toggle in place and submit the combined answer", %{
    directory: directory
  } do
    batches = [
      [
        %{
          "update_id" => 1,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "/status"
          }
        }
      ],
      [
        %{
          "update_id" => 2,
          "callback_query" => %{
            "id" => "qa-toggle-1",
            "from" => %{"id" => 123},
            "data" => "brood:qa:toggle:0",
            "message" => %{"message_id" => 101, "chat" => %{"id" => 456}}
          }
        },
        %{
          "update_id" => 3,
          "callback_query" => %{
            "id" => "qa-toggle-2",
            "from" => %{"id" => 123},
            "data" => "brood:qa:toggle:1",
            "message" => %{"message_id" => 101, "chat" => %{"id" => 456}}
          }
        },
        %{
          "update_id" => 4,
          "callback_query" => %{
            "id" => "qa-done",
            "from" => %{"id" => 123},
            "data" => "brood:qa:done",
            "message" => %{"message_id" => 101, "chat" => %{"id" => 456}}
          }
        }
      ]
    ]

    {:ok, bot} = start_question_bot(directory, batches)

    send(bot, :poll)
    assert_receive :agent_created
    assert_receive {:telegram_request, "sendMessage", %{text: "Active agent" <> _}}

    send(
      bot,
      {:conversation_event,
       %{
         agent_id: "telegram-agent",
         event: "question.pending",
         question: %{
           questions: [
             %{
               question: "Which sections should I include?",
               header: "Sections",
               options: [
                 %{label: "Introduction", description: nil},
                 %{label: "Conclusion", description: nil}
               ],
               multi_select: true
             }
           ]
         }
       }}
    )

    assert_receive {:telegram_request, "sendMessage", %{text: text, reply_markup: markup}}
    assert text =~ "Toggle options, then press Done"
    keyboard = Jason.decode!(markup)["inline_keyboard"]
    labels = for row <- keyboard, button <- row, do: {button["text"], button["callback_data"]}
    assert {"☐ Introduction", "brood:qa:toggle:0"} in labels
    assert {"Done", "brood:qa:done"} in labels

    send(bot, :poll)

    # First toggle re-renders with a checked box.
    assert_receive {:telegram_request, "editMessageText", %{message_id: 101, reply_markup: m1}}
    k1 = Jason.decode!(m1)["inline_keyboard"]
    l1 = for row <- k1, button <- row, do: button["text"]
    assert "☑ Introduction" in l1

    assert_receive {:telegram_request, "editMessageText", %{message_id: 101}}

    assert_receive {:steered, "telegram-agent", "Sections: Introduction, Conclusion"}

    assert_receive {:telegram_request, "editMessageText", %{message_id: 101, text: settled}}
    assert settled =~ "✅ Sections: Introduction, Conclusion"
  end

  test "a question answered elsewhere retires the Telegram keyboard", %{directory: directory} do
    {:ok, bot} =
      start_question_bot(directory, [
        [
          %{
            "update_id" => 1,
            "message" => %{
              "from" => %{"id" => 123},
              "chat" => %{"id" => 456},
              "text" => "/status"
            }
          }
        ]
      ])

    send(bot, :poll)
    assert_receive :agent_created
    assert_receive {:telegram_request, "sendMessage", %{text: "Active agent" <> _}}

    send(bot, {:conversation_event, single_question_event()})
    assert_receive {:telegram_request, "sendMessage", %{reply_markup: _}}

    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "question.cleared"}})

    assert_receive {:telegram_request, "editMessageText", %{message_id: 101, text: text}}
    assert text =~ "✅ Question answered."
  end

  defp single_question_event do
    %{
      agent_id: "telegram-agent",
      event: "question.pending",
      question: %{
        questions: [
          %{
            question: "Which HTTP client should we use?",
            header: "HTTP",
            options: [
              %{label: "Req (Recommended)", description: "Modern, built on Finch"},
              %{label: "Tesla", description: "Middleware-based"}
            ],
            multi_select: false
          }
        ]
      }
    }
  end

  defp start_question_bot(directory, batches) do
    {:ok, queue} = Agent.start_link(fn -> batches end)

    client =
      Client.new(
        token: "test-token",
        request: fn options ->
          method = options[:url] |> String.split("/") |> List.last()

          send(
            Process.whereis(:telegram_test_observer),
            {:telegram_request, method, options[:form]}
          )

          result =
            cond do
              method == "getUpdates" ->
                Agent.get_and_update(queue, fn
                  [] -> {[], []}
                  [batch | rest] -> {batch, rest}
                end)

              method == "sendMessage" ->
                %{"message_id" => 101}

              method == "sendRichMessage" ->
                %{"message_id" => 102}

              true ->
                true
            end

          {:ok, %{status: 200, body: %{"ok" => true, "result" => result}}}
        end
      )

    Bot.start_link(
      name: nil,
      client: client,
      allowed_user_id: 123,
      state_dir: directory,
      agents: FakeAgents,
      models: fn -> [] end,
      schedule_poll: false,
      poll_timeout: 0
    )
  end

  test "/status reports model and context usage for the bound agent", %{directory: directory} do
    {:ok, bot} =
      start_question_bot(directory, [
        [
          %{
            "update_id" => 1,
            "message" => %{
              "from" => %{"id" => 123},
              "chat" => %{"id" => 456},
              "text" => "/status"
            }
          }
        ]
      ])

    send(bot, :poll)
    assert_receive :agent_created
    assert_receive {:telegram_request, "sendMessage", %{text: text}}
    assert text =~ "Active agent: telegram-agent"
    assert text =~ "Status: running"
    assert text =~ "Model: codex/gpt-5.6-luna"
    assert text =~ "Context: 34.2% (68,400/200,000 tokens)"
    assert Process.alive?(bot)
  end

  test "/tail replies with only the last assistant message, skipping reasoning and user turns",
       %{directory: directory} do
    {:ok, bot} =
      start_question_bot(directory, [
        [
          %{
            "update_id" => 1,
            "message" => %{
              "from" => %{"id" => 123},
              "chat" => %{"id" => 456},
              "text" => "/tail"
            }
          }
        ]
      ])

    send(bot, :poll)
    assert_receive :agent_created
    assert_receive {:telegram_request, "sendMessage", %{text: text}}
    assert text =~ "All green — nothing outstanding."
    refute text =~ "how's it going?"
    refute text =~ "internal scratch"
    assert Process.alive?(bot)
  end

  test "large provider catalogs paginate in place with prev/next navigation", %{
    directory: directory
  } do
    client =
      fake_client([
        %{
          "update_id" => 1,
          "callback_query" => %{
            "id" => "provider-callback",
            "from" => %{"id" => 123},
            "data" => "brood:model-provider:codex",
            "message" => %{"message_id" => 9, "chat" => %{"id" => 456}}
          }
        },
        %{
          "update_id" => 2,
          "callback_query" => %{
            "id" => "page-callback",
            "from" => %{"id" => 123},
            "data" => "brood:model-page:codex:1",
            "message" => %{"message_id" => 9, "chat" => %{"id" => 456}}
          }
        }
      ])

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        models: fn ->
          for index <- 1..10 do
            %{provider: "codex", model: "model-#{index}", available: true}
          end
        end,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive :agent_created

    # Page one shows the first eight models plus navigation.
    assert_receive {:telegram_request, "editMessageText", %{message_id: 9, reply_markup: markup}}
    keyboard = Jason.decode!(markup)["inline_keyboard"]
    labels = for row <- keyboard, button <- row, do: {button["text"], button["callback_data"]}

    model_labels =
      Enum.filter(labels, fn {_, data} -> String.starts_with?(data, "brood:model:") end)

    assert length(model_labels) == 8
    assert {"model-1", "brood:model:codex/model-1"} in labels
    assert {"1/2", "brood:model-page:codex:0"} in labels
    assert {"Next ›", "brood:model-page:codex:1"} in labels
    assert {"← Providers", "brood:model"} in labels

    # Next edits the same message to page two.
    assert_receive {:telegram_request, "editMessageText", %{message_id: 9, reply_markup: markup2}}
    keyboard2 = Jason.decode!(markup2)["inline_keyboard"]
    labels2 = for row <- keyboard2, button <- row, do: {button["text"], button["callback_data"]}

    model_labels2 =
      Enum.filter(labels2, fn {_, data} -> String.starts_with?(data, "brood:model:") end)

    assert length(model_labels2) == 2
    assert {"model-9", "brood:model:codex/model-9"} in labels2
    assert {"‹ Prev", "brood:model-page:codex:0"} in labels2
    assert {"2/2", "brood:model-page:codex:1"} in labels2
    assert Process.alive?(bot)
  end

  test "/model reports switch failures without crashing the bot", %{directory: directory} do
    defmodule RejectingAgents do
      def subscribe(_subscriber), do: :ok
      def create(_options), do: {:ok, %{id: "telegram-agent"}}
      def list, do: [%{id: "telegram-agent", name: "telegram", archived: false}]

      def snapshot("telegram-agent"),
        do: {:ok, %{status: "idle", provider: "codex", model: "gpt-5.6-luna"}}

      def snapshot(_id), do: {:error, "unknown agent"}

      def update_metadata(_id, _changes), do: {:error, "context is too large"}
    end

    client =
      fake_client([
        %{
          "update_id" => 1,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "/model anthropic/claude-opus-5"
          }
        }
      ])

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: RejectingAgents,
        models: fn -> [] end,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive {:telegram_request, "sendMessage", %{text: text}}
    assert text =~ "Could not change the model: context is too large"
    assert Process.alive?(bot)
  end

  test "client converts transport exceptions into scoped errors" do
    client = Client.new(token: "test-token", request: fn _ -> raise "network unavailable" end)

    assert {:error, "network unavailable"} = Client.send_typing(client, 456, nil)
  end

  test "authorized messages create one binding and submit to its agent", %{directory: directory} do
    client =
      fake_client([
        %{
          "update_id" => 7,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "hello from Telegram"
          }
        }
      ])

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive :agent_created
    assert_receive {:agent_create_options, [channel_owner: "telegram"]}
    assert_receive {:steered, "telegram-agent", "hello from Telegram"}

    assert_eventually(fn ->
      Store.load(Store.new(Path.join(directory, "offset.json")), "next_update_id", 0) == {:ok, 8}
    end)

    assert {:ok, %{"agent_id" => "telegram-agent"}} =
             Store.load(Store.new(Path.join(directory, "binding.json")), "binding", %{})
             |> then(fn {:ok, binding} -> {:ok, Map.take(binding, ["agent_id"])} end)
  end

  test "/new rebinds Telegram and completed replies return to the chat", %{directory: directory} do
    client =
      fake_client([
        %{
          "update_id" => 1,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "message_thread_id" => 9,
            "text" => "/new"
          }
        }
      ])

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)
    assert_receive :agent_created

    assert_receive {:telegram_request, "sendMessage", form}
    assert form.chat_id == 456
    assert form.message_thread_id == 9
    # /new confirms plainly and now surfaces the new agent's id and model.
    assert form.text =~ "Started a new Brood agent."
    assert form.text =~ "Agent: telegram-agent"
    assert form.text =~ "Model: codex/gpt-5.6-luna"
    # /new must confirm plainly; the control keyboard stays behind /menu.
    refute Map.has_key?(form, :reply_markup) and form.reply_markup not in [nil, ""]

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "assistant.completed",
        message: %{text: "finished"}
      }
    })

    assert_receive {:telegram_request, "sendRichMessage", %{rich_message: rich}}
    assert Jason.decode!(rich) == %{"markdown" => "finished"}
  end

  test "updates from other Telegram users are ignored", %{directory: directory} do
    client =
      fake_client([
        %{
          "update_id" => 3,
          "message" => %{
            "from" => %{"id" => 999},
            "chat" => %{"id" => 456},
            "text" => "not authorized"
          }
        }
      ])

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)
    refute_receive :agent_created, 50
    refute_receive {:steered, _, _}, 50

    assert {:ok, 4} =
             Store.load(Store.new(Path.join(directory, "offset.json")), "next_update_id", 0)
  end

  test "a whole turn streams inline in one draft and settles as one durable message", %{
    directory: directory
  } do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "message_thread_id" => 9,
          "text" => "hello"
        }
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        typing_interval_ms: 25,
        draft_interval_ms: 10
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "hello"}

    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})
    assert_receive {:telegram_request, "sendChatAction", %{chat_id: 456, message_thread_id: 9}}

    # The first content opens one animated draft for the whole turn.
    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: "Let me check."}
    })

    assert_receive {:telegram_request, "sendRichMessageDraft",
                    %{draft_id: draft_id, rich_message: opened}}

    assert is_integer(draft_id) and draft_id > 0
    assert Jason.decode!(opened) == %{"markdown" => "Let me check."}

    # Every later event redraws the same draft in place; nothing settles and no
    # separate tool message is ever sent mid-turn.
    step = fn event, expected ->
      send(bot, {:conversation_event, Map.put(event, :agent_id, "telegram-agent")})

      assert_receive {:telegram_request, "sendRichMessageDraft",
                      %{draft_id: ^draft_id, rich_message: rich}}

      assert Jason.decode!(rich) == %{"markdown" => expected}
      refute_receive {:telegram_request, "sendRichMessage", _}, 0
    end

    step.(
      %{event: "tool.call.delta", call_id: "call-1", code: "{\"code\": \"File.re"},
      "Let me check.\n\n✍️ Running Elixir code"
    )

    step.(
      %{event: "tool.call.delta", call_id: "call-1", code: "ad!(\"mix.exs\")\"}"},
      "Let me check.\n\n✍️ Inspecting the project"
    )

    step.(
      %{
        event: "permission.approval.started",
        call_id: "call-1",
        description: "Inspecting project files"
      },
      "Let me check.\n\n🕵️ Inspecting project files"
    )

    step.(
      %{
        event: "permission.approval.completed",
        call_id: "call-1",
        description: "Inspecting project files",
        outcome: "approved"
      },
      "Let me check.\n\n⏳ Inspecting project files"
    )

    step.(
      %{
        event: "tool.completed",
        call_id: "call-1",
        description: "Inspecting project files",
        status: "success"
      },
      "Let me check.\n\n✅ Inspecting project files"
    )

    # A denied tool joins the same tool block; its glyph never regresses to ⏳.
    step.(
      %{
        event: "permission.approval.started",
        call_id: "call-denied",
        description: "Deleting shared work"
      },
      "Let me check.\n\n✅ Inspecting project files\n\n🕵️ Deleting shared work"
    )

    step.(
      %{
        event: "permission.approval.completed",
        call_id: "call-denied",
        description: "Deleting shared work",
        outcome: "denied"
      },
      "Let me check.\n\n✅ Inspecting project files\n\n❌ Deleting shared work"
    )

    step.(
      %{
        event: "tool.completed",
        call_id: "call-denied",
        description: "Deleting shared work",
        status: "failure"
      },
      "Let me check.\n\n✅ Inspecting project files\n\n❌ Deleting shared work"
    )

    # Prose after the tools opens a new block after them in timeline order.
    step.(
      %{event: "assistant.delta", text: "Found the issue."},
      "Let me check.\n\n✅ Inspecting project files\n\n❌ Deleting shared work\n\nFound the issue."
    )

    # The authoritative message text only heals the streamed block; it does not
    # settle a separate message.
    step.(
      %{event: "message.completed", text: "Found the issue."},
      "Let me check.\n\n✅ Inspecting project files\n\n❌ Deleting shared work\n\nFound the issue."
    )

    refute_receive {:telegram_request, "sendMessage", _}, 20
    refute_receive {:telegram_request, "editMessageText", _}, 20

    # Run completion persists the whole interleaved turn as exactly one message.
    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.completed", message: nil}
    })

    assert_receive {:telegram_request, "sendRichMessage", %{rich_message: final}}

    assert Jason.decode!(final) == %{
             "markdown" =>
               "Let me check.\n\n✅ Inspecting project files\n\n❌ Deleting shared work\n\nFound the issue."
           }

    refute_receive {:telegram_request, "sendMessage", _}, 20
    refute_receive {:telegram_request, "editMessageText", _}, 20
  end

  test "a tool call truncated by the output cap leaves no phantom forming row", %{
    directory: directory
  } do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "go"}
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        typing_interval_ms: 25,
        draft_interval_ms: 10
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    step = fn event, expected ->
      send(bot, {:conversation_event, Map.put(event, :agent_id, "telegram-agent")})
      assert_receive {:telegram_request, "sendRichMessageDraft", %{rich_message: rich}}
      assert Jason.decode!(rich) == %{"markdown" => expected}
    end

    step.(%{event: "assistant.delta", text: "Writing it."}, "Writing it.")

    step.(
      %{event: "tool.call.delta", call_id: "cut-1", code: "{\"code\": \"File.wri"},
      "Writing it.\n\n✍️ Running Elixir code"
    )

    # The output cap truncates the call; it never runs and its row disappears.
    step.(%{event: "tool.discarded", call_id: "cut-1", tool: "elixir_repl"}, "Writing it.")

    # A later real call under a fresh id must not be absorbed by a stale row.
    step.(
      %{event: "tool.started", call_id: "real-2", description: "Writing the file"},
      "Writing it.\n\n⏳ Writing the file"
    )

    step.(
      %{
        event: "tool.completed",
        call_id: "real-2",
        description: "Writing the file",
        status: "success"
      },
      "Writing it.\n\n✅ Writing the file"
    )

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.completed", message: nil}
    })

    assert_receive {:telegram_request, "sendRichMessage", %{rich_message: final}}
    assert Jason.decode!(final) == %{"markdown" => "Writing it.\n\n✅ Writing the file"}
  end

  test "classifier events with mismatched call_ids do not duplicate tool entries", %{
    directory: directory
  } do
    # The Claude Code bridge generates "bridge-N" call_ids for classifier
    # events while tool.started/tool.completed use the Anthropic tool_use id.
    # Without correlation, each classifier event creates a phantom duplicate.
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "go"}
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        draft_interval_ms: 10
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}

    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    # tool.started arrives first (from claude_code.ex start_tool) with the
    # Anthropic tool_use id.
    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "tool.started",
        call_id: "toolu_abc123",
        description: "Read config file",
        code: "File.read!(\"config.exs\")"
      }
    })

    assert_receive {:telegram_request, "sendRichMessageDraft",
                    %{draft_id: draft_id, rich_message: first_draft}}

    assert Jason.decode!(first_draft) == %{"markdown" => "⏳ Read config file"}

    # Classifier events arrive from the bridge with a different call_id.
    # They should correlate with the existing entry, not create a new one.
    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "permission.approval.started",
        call_id: "bridge-1",
        description: "Read config file"
      }
    })

    assert_receive {:telegram_request, "sendRichMessageDraft",
                    %{draft_id: ^draft_id, rich_message: reviewing_draft}}

    # Should show ONE entry as reviewing, not two entries.
    assert Jason.decode!(reviewing_draft) == %{"markdown" => "🕵️ Read config file"}

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "permission.approval.completed",
        call_id: "bridge-1",
        description: "Read config file",
        outcome: "approved"
      }
    })

    assert_receive {:telegram_request, "sendRichMessageDraft",
                    %{draft_id: ^draft_id, rich_message: approved_draft}}

    # Back to running, still ONE entry.
    assert Jason.decode!(approved_draft) == %{"markdown" => "⏳ Read config file"}

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "tool.completed",
        call_id: "toolu_abc123",
        description: "Read config file",
        status: "success"
      }
    })

    assert_receive {:telegram_request, "sendRichMessageDraft",
                    %{draft_id: ^draft_id, rich_message: done_draft}}

    assert Jason.decode!(done_draft) == %{"markdown" => "✅ Read config file"}

    # Finalize — the durable message must have exactly one tool entry.
    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.completed", message: nil}
    })

    assert_receive {:telegram_request, "sendRichMessage", %{rich_message: final}}
    assert Jason.decode!(final) == %{"markdown" => "✅ Read config file"}
  end

  test "a turn beyond Telegram's 4096-unit ceiling rolls over into multiple messages", %{
    directory: directory
  } do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "go"}
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    first = String.duplicate("A", 2500)
    second = String.duplicate("B", 2500)
    big = first <> "\n" <> second

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.completed", message: %{text: big}}
    })

    # The turn exceeds 4096 UTF-16 units, so it persists as more than one
    # durable message, split on the paragraph boundary rather than mid-word.
    assert_receive {:telegram_request, "sendRichMessage", %{rich_message: page_one}}
    assert_receive {:telegram_request, "sendRichMessage", %{rich_message: page_two}}
    refute_receive {:telegram_request, "sendRichMessage", _}, 20

    md_one = Jason.decode!(page_one)["markdown"]
    md_two = Jason.decode!(page_two)["markdown"]

    # Each page fits within Telegram's ceiling.
    assert utf16_units(md_one) <= 4096
    assert utf16_units(md_two) <= 4096

    # The pages together reconstruct the whole turn.
    assert md_one == first
    assert md_two == second
  end

  defp utf16_units(binary) do
    div(byte_size(:unicode.characters_to_binary(binary, :utf8, {:utf16, :little})), 2)
  end

  test "snapshot exits do not prevent the Telegram bot from restarting", %{directory: directory} do
    binding_store = Store.new(Path.join(directory, "binding.json"))

    assert :ok =
             Store.save(binding_store, %{
               "binding" => %{
                 "agent_id" => "stale-agent",
                 "chat_id" => 456,
                 "thread_id" => 9
               }
             })

    assert {:ok, bot} =
             Bot.start_link(
               name: nil,
               client: fake_client([]),
               allowed_user_id: 123,
               state_dir: directory,
               agents: SnapshotExitAgents,
               schedule_poll: false
             )

    assert Process.alive?(bot)
    assert %{agent_id: nil, chat_id: nil, thread_id: nil} = :sys.get_state(bot)
  end

  test "restored running bindings resume typing after a bot restart", %{directory: directory} do
    binding_store = Store.new(Path.join(directory, "binding.json"))

    assert :ok =
             Store.save(binding_store, %{
               "binding" => %{
                 "agent_id" => "telegram-agent",
                 "chat_id" => 456,
                 "thread_id" => 9
               }
             })

    {:ok, _bot} =
      Bot.start_link(
        name: nil,
        client: fake_client([]),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        typing_interval_ms: 25
      )

    assert_receive {:telegram_request, "sendChatAction", %{chat_id: 456, message_thread_id: 9}}
    assert_receive {:telegram_request, "sendChatAction", %{chat_id: 456}}, 100
  end

  test "long polling does not block typing or tool descriptions", %{directory: directory} do
    parent = self()
    {:ok, polls} = Agent.start_link(fn -> 0 end)

    update = %{
      "update_id" => 10,
      "message" => %{
        "from" => %{"id" => 123},
        "chat" => %{"id" => 456},
        "text" => "hello"
      }
    }

    client =
      Client.new(
        token: "test-token",
        request: fn options ->
          method = options[:url] |> String.split("/") |> List.last()

          result =
            case method do
              "getUpdates" ->
                poll = Agent.get_and_update(polls, &{&1, &1 + 1})

                if poll == 0 do
                  [update]
                else
                  send(parent, {:poll_blocked, self()})

                  receive do
                    :release_poll -> []
                  end
                end

              "sendMessage" ->
                send(parent, {:telegram_request, method, options[:form]})
                %{"message_id" => 101}

              _ ->
                send(parent, {:telegram_request, method, options[:form]})
                true
            end

          {:ok, %{status: 200, body: %{"ok" => true, "result" => result}}}
        end
      )

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 30
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "hello"}

    send(bot, :poll)
    assert_receive {:poll_blocked, poll_task}

    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})
    assert_receive {:telegram_request, "sendChatAction", %{chat_id: 456}}

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "tool.started",
        tool: "elixir_repl",
        call_id: "live-call",
        description: "Inspecting live behavior",
        code: "1 + 1"
      }
    })

    assert_receive {:telegram_request, "sendRichMessageDraft", %{rich_message: activity}}
    assert Jason.decode!(activity) == %{"markdown" => "⏳ Inspecting live behavior"}
    send(poll_task, :release_poll)
  end

  test "/agents is an alias of /attach", %{directory: directory} do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "/agents"}
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: AttachAgents,
        schedule_poll: false
      )

    send(bot, :poll)

    assert_receive {:telegram_request, "sendMessage", %{text: listing, reply_markup: markup}}
    assert listing =~ "checkout-flow"

    labels =
      markup
      |> Jason.decode!()
      |> get_in(["inline_keyboard"])
      |> List.flatten()
      |> Enum.map(& &1["text"])

    assert "Cancel" in labels
    assert "1" in labels
  end

  test "attach renders a paginated rich menu and shifts the bound agent", %{
    directory: directory
  } do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "/attach"}
      },
      %{
        "update_id" => 2,
        "callback_query" => %{
          "id" => "attach-pick",
          "from" => %{"id" => 123},
          "data" => "brood:attach:pick:0:0",
          "message" => %{"message_id" => 77, "chat" => %{"id" => 456}}
        }
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: AttachAgents,
        schedule_poll: false
      )

    send(bot, :poll)

    assert_receive {:telegram_request, "sendMessage", %{text: listing, reply_markup: markup}}
    assert listing =~ "checkout-flow"
    assert listing =~ "telegram"
    assert listing =~ "Reworking the payment form"

    # Newest conversation (checkout-flow) must lead after the oldest-first roster
    # is flipped for the top-down menu.
    {checkout_pos, _} = :binary.match(listing, "checkout-flow")
    {telegram_pos, _} = :binary.match(listing, "telegram")
    assert checkout_pos < telegram_pos

    buttons = markup |> Jason.decode!() |> get_in(["inline_keyboard"]) |> List.flatten()
    labels = Enum.map(buttons, & &1["text"])
    assert "1" in labels
    assert "2" in labels
    assert "Cancel" in labels

    assert_receive {:telegram_request, "editMessageText", %{text: confirmation}}
    assert confirmation =~ "checkout-flow"

    assert {:ok, %{"agent_id" => "terminal-agent"}} =
             Store.load(Store.new(Path.join(directory, "binding.json")), "binding", %{})
             |> then(fn {:ok, binding} -> {:ok, Map.take(binding, ["agent_id"])} end)
  end

  test "selecting an existing agent changes only the binding", %{directory: directory} do
    updates = [
      %{
        "update_id" => 1,
        "callback_query" => %{
          "id" => "select-existing",
          "from" => %{"id" => 123},
          "data" => "brood:agent:telegram-agent",
          "message" => %{"message_id" => 77, "chat" => %{"id" => 456}}
        }
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    send(bot, :poll)

    refute_receive :agent_created, 50
    refute_receive {:metadata_updated, _, _}, 50

    assert {:ok, %{"agent_id" => "telegram-agent"}} =
             Store.load(Store.new(Path.join(directory, "binding.json")), "binding", %{})
             |> then(fn {:ok, binding} -> {:ok, Map.take(binding, ["agent_id"])} end)
  end

  test "identical-content edit rejections are benign no-ops, not delivery failures" do
    not_modified = fn _options ->
      {:ok,
       %{
         status: 400,
         body: %{
           "ok" => false,
           "description" =>
             "Bad Request: message is not modified: specified new message content and " <>
               "reply markup are exactly the same as a current content and reply markup " <>
               "of the message"
         }
       }}
    end

    client = Client.new(token: "test-token", request: not_modified)

    assert :ok = Client.edit_formatted_message(client, 456, 101, "same *content*")
    assert :ok = Client.edit_message(client, 456, 101, "same content")
    assert :ok = Client.edit_menu(client, 456, 101, "same content", nil)
  end

  test "tool activity truncation renders an omission summary without crashing" do
    calls =
      for index <- 1..21 do
        %{status: :complete, description: "Tool #{index}"}
      end

    rendered = Brood.Server.Telegram.Render.render_activity(calls)

    assert rendered =~ "… 1 earlier tool calls"
    refute rendered =~ "Tool 1\n"
    assert rendered =~ "✅ Tool 2"
    assert rendered =~ "✅ Tool 21"
  end

  test "other edit failures still surface as errors" do
    failing = fn _options ->
      {:ok,
       %{status: 400, body: %{"ok" => false, "description" => "Bad Request: chat not found"}}}
    end

    client = Client.new(token: "test-token", request: failing)

    assert {:error, message} = Client.edit_formatted_message(client, 456, 101, "text")
    assert message =~ "chat not found"
  end

  defp fake_client(updates) do
    Client.new(
      token: "test-token",
      request: fn options ->
        method = options[:url] |> String.split("/") |> List.last()

        send(
          Process.whereis(:telegram_test_observer),
          {:telegram_request, method, options[:form]}
        )

        result =
          cond do
            method == "getUpdates" -> updates
            method == "sendMessage" -> %{"message_id" => 101}
            method == "sendRichMessage" -> %{"message_id" => 102}
            true -> true
          end

        {:ok, %{status: 200, body: %{"ok" => true, "result" => result}}}
      end
    )
  end

  defp assert_eventually(callback, attempts \\ 20)

  defp assert_eventually(callback, attempts) when attempts > 0 do
    if callback.() do
      :ok
    else
      Process.sleep(10)
      assert_eventually(callback, attempts - 1)
    end
  end

  defp assert_eventually(_callback, 0), do: flunk("condition did not become true")

  test "/effort shows levels and applies a valid selection", %{directory: directory} do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "/effort"
        }
      },
      %{
        "update_id" => 2,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "/effort high"
        }
      },
      %{
        "update_id" => 3,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "/effort warp"
        }
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive {:telegram_request, "sendMessage", %{text: menu_text, reply_markup: markup}}
    assert menu_text =~ "Current effort:"

    levels =
      Jason.decode!(markup)["inline_keyboard"]
      |> List.flatten()
      |> Enum.map(& &1["callback_data"])

    assert "brood:effort:high" in levels

    assert_receive {:metadata_updated, "telegram-agent", %{effort: "high"}}
    assert_receive {:telegram_request, "sendMessage", %{text: "Effort set to high."}}

    assert_receive {:telegram_request, "sendMessage",
                    %{text: "Invalid effort. Use low, medium, high, or xhigh."}}
  end

  test "whitespace-only prose is skipped and tool activity streams inline", %{
    directory: directory
  } do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "hello"
        }
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "hello"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "tool.started",
        call_id: "first",
        description: "First call"
      }
    })

    # Tool activity streams inline in the one per-turn draft, not a separate
    # message. The first content opens the draft immediately.
    assert_receive {:telegram_request, "sendRichMessageDraft",
                    %{draft_id: draft_id, rich_message: first}}

    assert Jason.decode!(first) == %{"markdown" => "⏳ First call"}

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: "\n\n"}
    })

    # Whitespace-only prose opens no prose block, so it neither redraws the
    # draft nor injects a blank paragraph into the timeline.
    refute_receive {:telegram_request, "sendRichMessageDraft", _}, 20

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "tool.started",
        call_id: "second",
        description: "Second call"
      }
    })

    # The second tool joins the same turn draft under the same id.
    assert_receive {:telegram_request, "sendRichMessageDraft",
                    %{draft_id: ^draft_id, rich_message: second}}

    assert Jason.decode!(second) == %{"markdown" => "⏳ First call\n\n⏳ Second call"}
    refute_receive {:telegram_request, "sendMessage", %{text: "⏳ Second call"}}, 20

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.completed", message: nil}
    })

    # The whole turn persists as one durable message.
    assert_receive {:telegram_request, "sendRichMessage", %{rich_message: settled}}
    assert Jason.decode!(settled) == %{"markdown" => "⏳ First call\n\n⏳ Second call"}
    refute :sys.get_state(bot).run_active
  end

  test "tool activity and prose interleave in one per-turn draft", %{
    directory: directory
  } do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "hello"
        }
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "hello"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "tool.started",
        call_id: "pending",
        description: "Pending call"
      }
    })

    # The tool opens the one per-turn draft inline; no separate tool message.
    assert_receive {:telegram_request, "sendRichMessageDraft",
                    %{draft_id: draft_id, rich_message: tools_only}}

    assert Jason.decode!(tools_only) == %{"markdown" => "⏳ Pending call"}
    refute_receive {:telegram_request, "sendMessage", %{text: "⏳ Pending call"}}, 20

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: "Visible note"}
    })

    # Prose that follows the tool appends to the same draft, interleaved after
    # the tool activity in timeline order.
    assert_receive {:telegram_request, "sendRichMessageDraft",
                    %{draft_id: ^draft_id, rich_message: interleaved}}

    assert Jason.decode!(interleaved) == %{"markdown" => "⏳ Pending call\n\nVisible note"}
  end

  test "rich drafts are kept alive across delta-free tool gaps", %{directory: directory} do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "hello"
        }
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        draft_interval_ms: 10,
        draft_keepalive_ms: 30
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "hello"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: "thinking out loud"}
    })

    assert_receive {:telegram_request, "sendRichMessageDraft", %{draft_id: draft_id}}

    # No further deltas: the keep-alive must re-render the same draft before
    # Telegram's preview expiry.
    assert_receive {:telegram_request, "sendRichMessageDraft", %{draft_id: ^draft_id}}, 200
    assert_receive {:telegram_request, "sendRichMessageDraft", %{draft_id: ^draft_id}}, 200
  end

  test "final replies fall back to HTML when the rich send fails", %{directory: directory} do
    client =
      Client.new(
        token: "test-token",
        request: fn options ->
          method = options[:url] |> String.split("/") |> List.last()

          send(
            Process.whereis(:telegram_test_observer),
            {:telegram_request, method, options[:form]}
          )

          case method do
            "getUpdates" ->
              {:ok,
               %{
                 status: 200,
                 body: %{
                   "ok" => true,
                   "result" => [
                     %{
                       "update_id" => 1,
                       "message" => %{
                         "from" => %{"id" => 123},
                         "chat" => %{"id" => 456},
                         "text" => "hello"
                       }
                     }
                   ]
                 }
               }}

            "sendRichMessage" ->
              {:ok, %{status: 400, body: %{"ok" => false, "description" => "rich unavailable"}}}

            "sendMessage" ->
              {:ok, %{status: 200, body: %{"ok" => true, "result" => %{"message_id" => 7}}}}

            _ ->
              {:ok, %{status: 200, body: %{"ok" => true, "result" => true}}}
          end
        end
      )

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "hello"}

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "assistant.completed",
        message: %{text: "Fell **back**."}
      }
    })

    assert_receive {:telegram_request, "sendRichMessage", _}

    assert_receive {:telegram_request, "sendMessage",
                    %{parse_mode: "HTML", text: "Fell <b>back</b>."}}
  end

  test "agent crashes are announced to the bound chat", %{directory: directory} do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "hello"}
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "hello"}

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "agent.crashed",
        reason: "** (exit) killed\nlong stack trace"
      }
    })

    assert_receive {:telegram_request, "sendMessage", %{text: text}}
    assert text =~ "⚠️ The agent process crashed: ** (exit) killed"
    assert text =~ "Send any message to restart it."
  end

  test "assistant failures show the provider reason in the bound chat", %{directory: directory} do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "hello"}
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "hello"}

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "assistant.failed",
        error: "Claude Code exited with status 1: session limit reached\ninternal details"
      }
    })

    assert_receive {:telegram_request, "sendMessage", %{text: text}}

    assert text ==
             "⚠️ Brood Agent could not complete that request: Claude Code exited with status 1: session limit reached"
  end

  test "a crashed bridge announces recovery on restart", %{directory: directory} do
    File.mkdir_p!(directory)

    assert :ok =
             Store.save(Store.new(Path.join(directory, "bridge.json")), %{"clean_exit" => false})

    assert :ok =
             Store.save(Store.new(Path.join(directory, "binding.json")), %{
               "binding" => %{"agent_id" => "telegram-agent", "chat_id" => 456}
             })

    {:ok, _bot} =
      Bot.start_link(
        name: nil,
        client: fake_client([]),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    assert_receive {:telegram_request, "sendMessage", %{text: text}}
    assert text =~ "recovered from a crash"
  end

  test "an intentional daemon restart proactively announces recovery exactly once", %{
    directory: directory
  } do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "hello"}
      },
      %{
        "update_id" => 2,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "/daemon restart"
        }
      }
    ]

    parent = self()

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        daemon_restart: fn -> send(parent, :daemon_restart_requested) end,
        schedule_poll: false
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "hello"}
    assert_receive {:telegram_request, "sendMessage", %{text: "♻️ Restarting" <> _}}
    assert_receive :daemon_restart_requested, 500

    # The OS supervisor terminates the bridge during daemon shutdown. Its
    # terminate callback must preserve the pending marker written above.
    GenServer.stop(bot)

    {:ok, recovered_bot} =
      Bot.start_link(
        name: nil,
        client: fake_client([]),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    assert_receive {:telegram_request, "sendMessage", %{text: text}}
    assert text =~ "daemon restarted"
    refute_receive {:telegram_request, "sendMessage", _}, 50

    GenServer.stop(recovered_bot)

    {:ok, _bot} =
      Bot.start_link(
        name: nil,
        client: fake_client([]),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    # The boot path consumes the marker before sending, so it is one-shot.
    refute_receive {:telegram_request, "sendMessage", _}, 50
  end

  test "a cleanly stopped bridge stays silent on restart", %{directory: directory} do
    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client([]),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    GenServer.stop(bot)

    {:ok, _bot} =
      Bot.start_link(
        name: nil,
        client: fake_client([]),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    refute_receive {:telegram_request, "sendMessage", _}, 50
  end

  test "/daemon reports status with a restart control", %{directory: directory} do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "/daemon"}
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: DaemonAgents,
        schedule_poll: false
      )

    send(bot, :poll)

    assert_receive {:telegram_request, "sendMessage", %{text: text, reply_markup: markup}}
    assert text =~ "Daemon v"
    assert text =~ "Uptime:"
    # Same vocabulary as the TUI fleet summary — never "N running / M active".
    assert text =~ "Agents: 1 working · 2 idle"
    refute text =~ "running /"
    refute text =~ "active"

    buttons = Jason.decode!(markup)["inline_keyboard"] |> List.flatten()
    assert Enum.any?(buttons, &(&1["callback_data"] == "brood:daemon:restart_telegram"))
  end

  test "prose and tools interleave across segments into one turn message", %{
    directory: directory
  } do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "go"}
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "tool.call.delta",
        tool: "elixir_repl",
        call_id: "old-call",
        code: "File.read!("
      }
    })

    assert_receive {:telegram_request, "sendRichMessageDraft",
                    %{draft_id: draft_id, rich_message: streaming}}

    assert Jason.decode!(streaming) == %{"markdown" => "✍️ Inspecting the project"}

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: "Assistant segment"}
    })

    # Prose after a tool joins the same draft, after the tool in timeline order.
    assert_receive {:telegram_request, "sendRichMessageDraft",
                    %{draft_id: ^draft_id, rich_message: with_prose}}

    assert Jason.decode!(with_prose) ==
             %{"markdown" => "✍️ Inspecting the project\n\nAssistant segment"}

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "tool.started",
        tool: "elixir_repl",
        call_id: "old-call",
        description: "Reading project files"
      }
    })

    # The first tool's lifecycle update edits its block in place within the
    # timeline; the interleaved prose is untouched.
    assert_receive {:telegram_request, "sendRichMessageDraft",
                    %{draft_id: ^draft_id, rich_message: running}}

    assert Jason.decode!(running) ==
             %{"markdown" => "⏳ Reading project files\n\nAssistant segment"}

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "tool.call.delta",
        tool: "elixir_repl",
        call_id: "new-call",
        code: "System.cmd(\"mix\", [\"test\"])"
      }
    })

    # A new tool after prose opens a fresh tool block after the prose, so the
    # timeline is tool -> prose -> tool in one growing draft.
    assert_receive {:telegram_request, "sendRichMessageDraft",
                    %{draft_id: ^draft_id, rich_message: second_tool}}

    assert Jason.decode!(second_tool) ==
             %{
               "markdown" =>
                 "⏳ Reading project files\n\nAssistant segment\n\n✍️ Running server tests"
             }

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "assistant.completed",
        message: %{text: "Assistant segment"}
      }
    })

    # The whole interleaved turn persists as exactly one durable message.
    assert_receive {:telegram_request, "sendRichMessage", %{rich_message: final}}

    assert Jason.decode!(final) ==
             %{
               "markdown" =>
                 "⏳ Reading project files\n\nAssistant segment\n\n✍️ Running server tests"
             }

    refute_receive {:telegram_request, "sendMessage", %{text: "✍️ Running server tests"}}, 20
  end

  test "/fast shows and updates the per-model fast-mode preference", %{directory: directory} do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "/fast"}
      },
      %{
        "update_id" => 2,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "/fast on"}
      },
      %{
        "update_id" => 3,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "/fast warp"}
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive {:telegram_request, "sendMessage", %{text: text, reply_markup: markup}}
    assert text =~ "Fast mode: off"
    buttons = Jason.decode!(markup)["inline_keyboard"] |> List.flatten()
    assert Enum.any?(buttons, &(&1["callback_data"] == "brood:fast:on"))

    assert_receive {:metadata_updated, "telegram-agent", %{fast_mode: true}}

    assert_receive {:telegram_request, "sendMessage",
                    %{text: "Fast mode set to on for this model."}}

    assert_receive {:telegram_request, "sendMessage",
                    %{text: "Invalid fast mode. Use /fast on or /fast off."}}
  end

  defmodule LimitAgents do
    @model "telegram-limit-test-model"

    def model, do: @model

    defdelegate subscribe(subscriber), to: FakeAgents
    defdelegate list(), to: FakeAgents
    defdelegate create(options), to: FakeAgents
    defdelegate context(id), to: FakeAgents

    def snapshot("telegram-agent"),
      do: {:ok, %{status: "idle", provider: "codex", model: @model}}

    def snapshot(_id), do: {:error, "unknown agent"}

    def update_metadata(id, changes) do
      send(Process.whereis(:telegram_test_observer), {:metadata_updated, id, changes})
      {:ok, %{id: id, provider: "codex", model: @model}}
    end

    def put_context_limit(provider, model, limit) do
      send(Process.whereis(:telegram_test_observer), {:context_limit_put, provider, model, limit})
      {:ok, %{provider: provider, model: model, context_limit: limit}}
    end
  end

  defp limit_updates(texts) do
    texts
    |> Enum.with_index(1)
    |> Enum.map(fn {text, id} ->
      %{
        "update_id" => id,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => text}
      }
    end)
  end

  defp start_limit_bot(directory, texts) do
    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(limit_updates(texts)),
        allowed_user_id: 123,
        state_dir: directory,
        agents: LimitAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)
    bot
  end

  test "/limit shows the effective, catalog, and override state for the active model",
       %{directory: directory} do
    model = LimitAgents.model()
    catalog = Brood.Server.Provider.Router.context_limit("codex", model)
    assert {:ok, _} = Brood.Server.AgentMetadata.put_context_limit("codex", model, 300_000)
    on_exit(fn -> Brood.Server.AgentMetadata.put_context_limit("codex", model, nil) end)

    start_limit_bot(directory, ["/limit"])

    assert_receive {:telegram_request, "sendMessage", %{text: text}}
    assert text =~ "Context limit: 300k"
    assert text =~ "Override: active"
    assert text =~ "Model: codex/#{model}"
    assert text =~ "Catalog: " <> if(catalog, do: "#{div(catalog, 1000)}k", else: "unknown")
  end

  test "/limit without an override reports the catalog window", %{directory: directory} do
    model = LimitAgents.model()
    Brood.Server.AgentMetadata.put_context_limit("codex", model, nil)

    start_limit_bot(directory, ["/limit"])

    assert_receive {:telegram_request, "sendMessage", %{text: text}}
    assert text =~ "Override: none"
    [_, effective] = Regex.run(~r/Context limit: (\S+)/, text)
    [_, catalog] = Regex.run(~r/Catalog: (\S+)/, text)
    assert effective == catalog
  end

  test "/limit sets, suffixes, and resets the active model's override", %{directory: directory} do
    start_limit_bot(directory, [
      "/limit 300000",
      "/limit 300k",
      "/limit 1.5M",
      "/limit reset",
      "/limit default"
    ])

    assert_receive {:metadata_updated, "telegram-agent", %{context_limit: 300_000}}
    assert_receive {:telegram_request, "sendMessage", %{text: "Context limit set to 300k" <> _}}
    assert_receive {:metadata_updated, "telegram-agent", %{context_limit: 300_000}}
    assert_receive {:telegram_request, "sendMessage", %{text: "Context limit set to 300k" <> _}}
    assert_receive {:metadata_updated, "telegram-agent", %{context_limit: 1_500_000}}
    assert_receive {:telegram_request, "sendMessage", %{text: "Context limit set to 1500k" <> _}}

    for _ <- 1..2 do
      assert_receive {:metadata_updated, "telegram-agent", %{context_limit: nil}}

      assert_receive {:telegram_request, "sendMessage",
                      %{text: "Context limit restored to catalog" <> _}}
    end
  end

  test "/limit provider/model sets or clears a named model without switching",
       %{directory: directory} do
    start_limit_bot(directory, ["/limit xai/grok-4.6 200K", "/limit xai/grok-4.6 default"])

    assert_receive {:context_limit_put, "xai", "grok-4.6", 200_000}

    assert_receive {:telegram_request, "sendMessage",
                    %{text: "Context limit set to 200k for xai/grok-4.6."}}

    assert_receive {:context_limit_put, "xai", "grok-4.6", nil}

    assert_receive {:telegram_request, "sendMessage",
                    %{text: "Context limit restored to catalog for xai/grok-4.6."}}

    refute_received {:metadata_updated, _, _}
  end

  test "/limit rejects invalid and out-of-range values without changing anything",
       %{directory: directory} do
    start_limit_bot(directory, [
      "/limit lots",
      "/limit 4k",
      "/limit 20M",
      "/limit grok 200k",
      "/limit a b c"
    ])

    assert_receive {:telegram_request, "sendMessage", %{text: "Invalid context limit." <> _}}

    for _ <- 1..2 do
      assert_receive {:telegram_request, "sendMessage",
                      %{text: "Context limit must be between 8k and 10M tokens."}}
    end

    assert_receive {:telegram_request, "sendMessage",
                    %{text: "Specify the model as provider/model." <> _}}

    assert_receive {:telegram_request, "sendMessage", %{text: "Use /limit 300k" <> _}}
    refute_received {:metadata_updated, _, _}
    refute_received {:context_limit_put, _, _, _}
  end

  test "/limit accepts a tokens word, leading-dot decimals, @bot suffixes, and slashed model ids",
       %{directory: directory} do
    start_limit_bot(directory, [
      "/limit 300k tokens",
      "/limit 300000 tokens",
      "/limit .5m",
      "/limit@brood_test_bot 256K",
      "/limit openrouter/google/gemini-3.8-flash 128k"
    ])

    for _ <- 1..2 do
      assert_receive {:metadata_updated, "telegram-agent", %{context_limit: 300_000}}
    end

    assert_receive {:metadata_updated, "telegram-agent", %{context_limit: 500_000}}
    assert_receive {:metadata_updated, "telegram-agent", %{context_limit: 256_000}}
    assert_receive {:context_limit_put, "openrouter", "google/gemini-3.8-flash", 128_000}

    assert_receive {:telegram_request, "sendMessage",
                    %{text: "Context limit set to 128k for openrouter/google/gemini-3.8-flash."}}
  end

  test "/limit rejects repeated or trailing-garbage suffixes", %{directory: directory} do
    start_limit_bot(directory, [
      "/limit 300kk",
      "/limit 300kfoo",
      "/limit 1mm",
      "/limit 300ktokenstokens"
    ])

    for _ <- 1..4 do
      assert_receive {:telegram_request, "sendMessage", %{text: "Invalid context limit." <> _}}
    end

    refute_received {:metadata_updated, _, _}
  end

  defmodule FailingLimitAgents do
    defdelegate subscribe(subscriber), to: LimitAgents
    defdelegate list(), to: LimitAgents
    defdelegate create(options), to: LimitAgents
    defdelegate context(id), to: LimitAgents
    defdelegate snapshot(id), to: LimitAgents

    def update_metadata(_id, _changes), do: {:error, {:corrupt, :not_a_map}}
    def put_context_limit(_provider, _model, _limit), do: {:error, {:unexpected, %{code: 1}}}
  end

  test "/limit formats non-string failure reasons and keeps the bot alive",
       %{directory: directory} do
    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(limit_updates(["/limit 300k", "/limit xai/grok-4.6 200k", "/limit"])),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FailingLimitAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive {:telegram_request, "sendMessage",
                    %{
                      text:
                        "Could not change the context limit: corrupt metadata: expected a JSON object"
                    }}

    assert_receive {:telegram_request, "sendMessage",
                    %{text: "Could not change the context limit: {:unexpected, %{code: 1}}"}}

    assert_receive {:telegram_request, "sendMessage", %{text: "Context limit: " <> _}}
    assert Process.alive?(bot)
  end

  test "/orchestrator shows state, toggles via commands and callbacks, and surfaces in /status",
       %{directory: directory} do
    {:ok, store_pid} = Agent.start_link(fn -> %{orchestrator: false} end)
    Process.register(store_pid, :telegram_orchestrator_state)

    on_exit(fn ->
      if Process.whereis(:telegram_orchestrator_state) == store_pid do
        Process.unregister(:telegram_orchestrator_state)
      end

      if Process.alive?(store_pid), do: Agent.stop(store_pid)
    end)

    defmodule StatefulOrchestratorAgents do
      def subscribe(_subscriber), do: :ok
      def create(_options), do: {:ok, %{id: "telegram-agent"}}
      def list, do: [%{id: "telegram-agent", name: "telegram", archived: false}]

      def snapshot("telegram-agent") do
        orch = Agent.get(:telegram_orchestrator_state, & &1.orchestrator)

        {:ok,
         %{
           status: "idle",
           provider: "codex",
           model: "gpt-5.6-luna",
           orchestrator: orch,
           messages: []
         }}
      end

      def context("telegram-agent"),
        do: %{used: 1_000, limit: 200_000, used_pct: 0.5, headroom: 199_000, source: :estimated}

      def update_metadata(id, %{orchestrator: enabled} = changes) do
        Agent.update(:telegram_orchestrator_state, &Map.put(&1, :orchestrator, enabled))
        send(Process.whereis(:telegram_test_observer), {:metadata_updated, id, changes})
        {:ok, %{id: id, orchestrator: enabled}}
      end
    end

    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "/status"}
      },
      %{
        "update_id" => 2,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "/orchestrator"
        }
      },
      %{
        "update_id" => 3,
        "callback_query" => %{
          "id" => "orch-on",
          "from" => %{"id" => 123},
          "data" => "brood:orchestrator:on",
          "message" => %{"message_id" => 101, "chat" => %{"id" => 456}}
        }
      },
      %{
        "update_id" => 4,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "/status"}
      },
      %{
        "update_id" => 5,
        "callback_query" => %{
          "id" => "orch-open",
          "from" => %{"id" => 123},
          "data" => "brood:orchestrator",
          "message" => %{"message_id" => 102, "chat" => %{"id" => 456}}
        }
      },
      %{
        "update_id" => 6,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "/orchestrator OFF"
        }
      },
      %{
        "update_id" => 7,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "/orchestrator warp"
        }
      },
      %{
        "update_id" => 8,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "/orchestrator@brood_bot on"
        }
      },
      %{
        "update_id" => 9,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "/orchestrator@brood_bot off"
        }
      },
      %{
        "update_id" => 10,
        "callback_query" => %{
          "id" => "orch-garbage",
          "from" => %{"id" => 123},
          "data" => "brood:orchestrator:garbage",
          "message" => %{"message_id" => 103, "chat" => %{"id" => 456}}
        }
      },
      %{
        "update_id" => 11,
        "callback_query" => %{
          "id" => "orch-empty-target",
          "from" => %{"id" => 123},
          "data" => "brood:orchestrator:on:",
          "message" => %{"message_id" => 104, "chat" => %{"id" => 456}}
        }
      },
      %{
        "update_id" => 12,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "message_thread_id" => 9,
          "text" => "/orchestrator@brood_bot"
        }
      },
      %{
        "update_id" => 13,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "/help"}
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: StatefulOrchestratorAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :configure)

    # Command registration includes /orchestrator.
    assert_receive {:telegram_request, "setMyCommands", %{commands: commands_json}}, 1_000
    commands = Jason.decode!(commands_json)
    assert Enum.any?(commands, &(&1["command"] == "orchestrator"))

    # 1. /status omits Orchestrator line while off.
    assert_receive {:telegram_request, "sendMessage", %{text: status_off}}
    assert status_off =~ "Active agent: telegram-agent"
    refute status_off =~ "Orchestrator:"

    # 2. /orchestrator renders off state with ✓ Off and On buttons.
    assert_receive {:telegram_request, "sendMessage",
                    %{text: off_menu_text, reply_markup: off_markup}}

    assert off_menu_text == "Orchestrator mode: off"
    off_buttons = Jason.decode!(off_markup)["inline_keyboard"] |> List.flatten()

    assert Enum.any?(
             off_buttons,
             &(&1["text"] == "On" and
                 &1["callback_data"] == "brood:orchestrator:on:telegram-agent")
           )

    assert Enum.any?(
             off_buttons,
             &(&1["text"] == "✓ Off" and
                 &1["callback_data"] == "brood:orchestrator:off:telegram-agent")
           )

    # 3. Callback brood:orchestrator:on clears keyboard, updates metadata, confirms.
    assert_receive {:telegram_request, "answerCallbackQuery", %{callback_query_id: "orch-on"}}
    assert_receive {:telegram_request, "editMessageReplyMarkup", %{message_id: 101}}
    assert_receive {:metadata_updated, "telegram-agent", %{orchestrator: true}}
    assert_receive {:telegram_request, "sendMessage", %{text: "Orchestrator mode set to on."}}

    # 4. /status includes Orchestrator: on while enabled.
    assert_receive {:telegram_request, "sendMessage", %{text: status_on}}
    assert status_on =~ "Orchestrator: on"

    # 5. Callback brood:orchestrator opens menu showing ✓ On.
    assert_receive {:telegram_request, "answerCallbackQuery", %{callback_query_id: "orch-open"}}

    assert_receive {:telegram_request, "sendMessage",
                    %{text: on_menu_text, reply_markup: on_markup}}

    assert on_menu_text == "Orchestrator mode: on"
    on_buttons = Jason.decode!(on_markup)["inline_keyboard"] |> List.flatten()

    assert Enum.any?(
             on_buttons,
             &(&1["text"] == "✓ On" and
                 &1["callback_data"] == "brood:orchestrator:on:telegram-agent")
           )

    assert Enum.any?(
             on_buttons,
             &(&1["text"] == "Off" and
                 &1["callback_data"] == "brood:orchestrator:off:telegram-agent")
           )

    # 6. /orchestrator OFF disables orchestrator mode.
    assert_receive {:metadata_updated, "telegram-agent", %{orchestrator: false}}
    assert_receive {:telegram_request, "sendMessage", %{text: "Orchestrator mode set to off."}}

    # 7. Invalid argument prints usage without updating metadata.
    assert_receive {:telegram_request, "sendMessage",
                    %{
                      text:
                        "Invalid orchestrator mode. Use /orchestrator on or /orchestrator off."
                    }}

    # 8-9. Group-chat mention with arguments preserves on/off instead of dropping args.
    assert_receive {:metadata_updated, "telegram-agent", %{orchestrator: true}}
    assert_receive {:telegram_request, "sendMessage", %{text: "Orchestrator mode set to on."}}
    assert_receive {:metadata_updated, "telegram-agent", %{orchestrator: false}}
    assert_receive {:telegram_request, "sendMessage", %{text: "Orchestrator mode set to off."}}

    # 10-11. Unknown and malformed callback data clear keyboards and reject without mutating.
    assert_receive {:telegram_request, "answerCallbackQuery",
                    %{callback_query_id: "orch-garbage"}}

    assert_receive {:telegram_request, "editMessageReplyMarkup", %{message_id: 103}}

    assert_receive {:telegram_request, "sendMessage",
                    %{
                      text:
                        "Invalid orchestrator mode. Use /orchestrator on or /orchestrator off."
                    }}

    assert_receive {:telegram_request, "answerCallbackQuery",
                    %{callback_query_id: "orch-empty-target"}}

    assert_receive {:telegram_request, "editMessageReplyMarkup", %{message_id: 104}}

    assert_receive {:telegram_request, "sendMessage",
                    %{
                      text:
                        "Invalid orchestrator mode. Use /orchestrator on or /orchestrator off."
                    }}

    refute_receive {:metadata_updated, _, _}, 50

    # 12. Bare group-chat mention in a topic thread routes reply with message_thread_id.
    assert_receive {:telegram_request, "sendMessage",
                    %{
                      text: "Orchestrator mode: off",
                      message_thread_id: 9,
                      reply_markup: _
                    }}

    # 13. /help lists /orchestrator.
    assert_receive {:telegram_request, "sendMessage", %{text: help_text}}
    assert help_text =~ "/orchestrator"
  end

  test "stale /orchestrator menu buttons do not toggle a newly attached agent", %{
    directory: directory
  } do
    defmodule MultiAgentOrchestratorMock do
      def subscribe(_subscriber), do: :ok
      def create(_options), do: {:ok, %{id: "agent-a"}}

      def list do
        [
          %{id: "agent-a", name: "alpha", archived: false},
          %{id: "agent-b", name: "beta", archived: false}
        ]
      end

      def snapshot(id) when id in ["agent-a", "agent-b"] do
        {:ok,
         %{
           status: "idle",
           provider: "codex",
           model: "gpt-5.6-luna",
           orchestrator: false,
           messages: []
         }}
      end

      def update_metadata(id, changes) do
        send(Process.whereis(:telegram_test_observer), {:metadata_updated, id, changes})
        {:ok, Map.put(changes, :id, id)}
      end
    end

    updates = [
      %{
        "update_id" => 1,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "/orchestrator"
        }
      },
      %{
        "update_id" => 2,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "/attach beta"
        }
      },
      %{
        "update_id" => 3,
        "callback_query" => %{
          "id" => "stale-tap",
          "from" => %{"id" => 123},
          "data" => "brood:orchestrator:on:agent-a",
          "message" => %{"message_id" => 101, "chat" => %{"id" => 456}}
        }
      },
      %{
        "update_id" => 4,
        "callback_query" => %{
          "id" => "fresh-tap",
          "from" => %{"id" => 123},
          "data" => "brood:orchestrator:on:agent-b",
          "message" => %{"message_id" => 102, "chat" => %{"id" => 456}}
        }
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: MultiAgentOrchestratorMock,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive {:telegram_request, "sendMessage",
                    %{text: "Orchestrator mode: off", reply_markup: markup}}

    assert markup =~ "brood:orchestrator:on:agent-a"
    assert_receive {:telegram_request, "sendMessage", %{text: "Attached to beta" <> _}}

    # Tapping agent-a's old menu while bound to agent-b clears its keyboard, refuses, and leaves agent-b untouched.
    assert_receive {:telegram_request, "answerCallbackQuery", %{callback_query_id: "stale-tap"}}
    assert_receive {:telegram_request, "editMessageReplyMarkup", %{message_id: 101}}

    assert_receive {:telegram_request, "sendMessage",
                    %{
                      text:
                        "That orchestrator menu is for a different agent. Run /orchestrator for the active agent."
                    }}

    # Tapping agent-b's menu succeeds (exactly one metadata update total, targeting agent-b).
    assert_receive {:telegram_request, "answerCallbackQuery", %{callback_query_id: "fresh-tap"}}
    assert_receive {:telegram_request, "editMessageReplyMarkup", %{message_id: 102}}
    assert_receive {:metadata_updated, "agent-b", %{orchestrator: true}}
    assert_receive {:telegram_request, "sendMessage", %{text: "Orchestrator mode set to on."}}
    refute_receive {:metadata_updated, _, _}, 50
  end

  test "/orchestrator reports update errors and handles missing active agent", %{
    directory: directory
  } do
    defmodule FailingOrchestratorUpdateAgents do
      def subscribe(_subscriber), do: :ok
      def create(_options), do: {:ok, %{id: "telegram-agent"}}
      def snapshot("telegram-agent"), do: {:ok, %{status: "idle", orchestrator: false}}
      def update_metadata(_id, _changes), do: {:error, "cannot update"}
    end

    defmodule UncreatableAgents do
      def subscribe(_subscriber), do: :ok
      def create(_options), do: {:error, "agent limit reached"}
      def snapshot(_id), do: {:error, "unknown agent"}
      def update_metadata(_id, _changes), do: {:error, "unknown agent"}
    end

    {:ok, err_bot} =
      Bot.start_link(
        name: nil,
        client:
          fake_client([
            %{
              "update_id" => 1,
              "message" => %{
                "from" => %{"id" => 123},
                "chat" => %{"id" => 456},
                "text" => "/orchestrator on"
              }
            }
          ]),
        allowed_user_id: 123,
        state_dir: Path.join(directory, "err"),
        agents: FailingOrchestratorUpdateAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(err_bot, :poll)

    assert_receive {:telegram_request, "sendMessage",
                    %{text: "Could not change orchestrator mode: cannot update"}}

    {:ok, none_bot} =
      Bot.start_link(
        name: nil,
        client:
          fake_client([
            %{
              "update_id" => 1,
              "message" => %{
                "from" => %{"id" => 123},
                "chat" => %{"id" => 456},
                "text" => "/orchestrator"
              }
            },
            %{
              "update_id" => 2,
              "message" => %{
                "from" => %{"id" => 123},
                "chat" => %{"id" => 456},
                "text" => "/orchestrator on"
              }
            }
          ]),
        allowed_user_id: 123,
        state_dir: Path.join(directory, "none"),
        agents: UncreatableAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(none_bot, :poll)
    assert_receive {:telegram_request, "sendMessage", %{text: "No active agent."}}
    assert_receive {:telegram_request, "sendMessage", %{text: "No active agent."}}
  end

  test "/orchestrator persists through real Brood.Server.Agents, updates live inference, and resets on /new",
       %{directory: directory} do
    previous_state_dir = System.get_env("BROOD_STATE_DIR")
    previous_inference = Application.get_env(:brood_server, :default_inference)
    state_dir = Path.join(directory, "real-state")
    File.mkdir_p!(state_dir)
    System.put_env("BROOD_STATE_DIR", state_dir)
    before_ids = Brood.Server.Agents.list() |> MapSet.new(& &1.id)
    test_pid = self()

    Application.put_env(:brood_server, :default_inference, fn _messages, settings ->
      send(test_pid, {:real_inference_orchestrator, settings.orchestrator})
      {:ok, %{text: "ack"}}
    end)

    on_exit(fn ->
      if is_nil(previous_inference) do
        Application.delete_env(:brood_server, :default_inference)
      else
        Application.put_env(:brood_server, :default_inference, previous_inference)
      end

      for agent <- Brood.Server.Agents.list(), not MapSet.member?(before_ids, agent.id) do
        Brood.Server.Agents.delete(agent.id)
      end

      if is_nil(previous_state_dir) do
        System.delete_env("BROOD_STATE_DIR")
      else
        System.put_env("BROOD_STATE_DIR", previous_state_dir)
      end
    end)

    updates = [
      %{
        "update_id" => 1,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "/orchestrator on"
        }
      },
      %{
        "update_id" => 2,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "/status"}
      },
      %{
        "update_id" => 3,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "hello"}
      },
      %{
        "update_id" => 4,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "/orchestrator off"
        }
      },
      %{
        "update_id" => 5,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "/new"}
      },
      %{
        "update_id" => 6,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "/status"}
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: Path.join(directory, "real-bot"),
        agents: Brood.Server.Agents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive {:telegram_request, "sendMessage", %{text: "Orchestrator mode set to on."}},
                   2_000

    assert_receive {:telegram_request, "sendMessage", %{text: status_on}}, 2_000
    assert status_on =~ "Orchestrator: on"
    assert_receive {:real_inference_orchestrator, true}, 2_000

    assert_receive {:telegram_request, "sendMessage", %{text: "Orchestrator mode set to off."}},
                   2_000

    assert_receive {:telegram_request, "sendMessage", %{text: "Started a new Brood agent." <> _}},
                   2_000

    assert_receive {:telegram_request, "sendMessage", %{text: status_new}}, 2_000
    refute status_new =~ "Orchestrator:"

    [_, first_id] = Regex.run(~r/Active agent: (\S+)/, status_on)
    [_, second_id] = Regex.run(~r/Active agent: (\S+)/, status_new)
    assert first_id != second_id

    refute Brood.Server.AgentMetadata.load(first_id).orchestrator
    assert {:ok, %{orchestrator: false}} = Brood.Server.Agents.snapshot(first_id)
    refute Brood.Server.AgentMetadata.load(second_id).orchestrator
  end

  test "default streaming opens one plain preview, coalesces edits, and settles in place", %{
    directory: directory
  } do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "go"}
      }
    ]

    client =
      delivery_client([updates], fn
        "sendMessage", _form -> %{"message_id" => 501}
        _method, _form -> true
      end)

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0,
        rich_drafts_enabled: false,
        draft_interval_ms: 30
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: "Hello"}
    })

    assert_receive {:telegram_request, "sendMessage", %{text: "Hello"}}
    refute_receive {:telegram_request, "sendRichMessageDraft", _}, 20

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: " **world**"}
    })

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: "!"}
    })

    assert_receive {:telegram_request, "editMessageText",
                    %{message_id: 501, text: "Hello **world**!"}},
                   150

    refute_receive {:telegram_request, "editMessageText", %{parse_mode: nil}}, 40

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "assistant.completed",
        message: %{text: "Hello **world**!"}
      }
    })

    assert_receive {:telegram_request, "editMessageText",
                    %{message_id: 501, parse_mode: "HTML", text: "Hello <b>world</b>!"}},
                   150

    refute_receive {:telegram_request, "sendRichMessageDraft", _}, 20
    refute_receive {:telegram_request, "sendRichMessage", _}, 20
  end

  test "steering settles the current preview and streams into a new message", %{
    directory: directory
  } do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "go"}
      }
    ]

    client =
      delivery_client([updates], fn
        "sendMessage", %{text: "Before steer"} -> %{"message_id" => 501}
        "sendMessage", %{text: "After steer"} -> %{"message_id" => 502}
        _method, _form -> true
      end)

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0,
        rich_drafts_enabled: false,
        draft_interval_ms: 0
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: "Before steer"}
    })

    assert_receive {:telegram_request, "sendMessage", %{text: "Before steer"}}

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "inbox.steering", steer_count: 1}
    })

    assert_receive {:telegram_request, "editMessageText",
                    %{message_id: 501, parse_mode: "HTML", text: "Before steer"}},
                   200

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: "After steer"}
    })

    assert_receive {:telegram_request, "sendMessage", %{text: "After steer"}}

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: " with more detail"}
    })

    assert_receive {:telegram_request, "editMessageText",
                    %{message_id: 502, text: "After steer with more detail"}},
                   200

    refute_receive {:telegram_request, "editMessageText", %{message_id: 501}}, 30
  end

  test "a final queued behind preview open reuses the returned message id", %{
    directory: directory
  } do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "go"}
      }
    ]

    client =
      delivery_client([updates], fn
        "sendMessage", %{text: "Opening"} ->
          send(Process.whereis(:telegram_test_observer), {:blocked_preview_open, self()})
          receive do: (:release_preview_open -> %{"message_id" => 777})

        _method, _form ->
          true
      end)

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        rich_drafts_enabled: false
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: "Opening"}
    })

    assert_receive {:blocked_preview_open, open_task}

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "assistant.completed",
        message: %{text: "Final **answer**"}
      }
    })

    send(open_task, :release_preview_open)

    assert_receive {:telegram_request, "editMessageText",
                    %{message_id: 777, parse_mode: "HTML", text: "Final <b>answer</b>"}},
                   200

    refute_receive {:telegram_request, "sendRichMessage", _}, 20
  end

  test "a blocked preview send cannot block a second poll or stop", %{directory: directory} do
    batches = [
      [
        %{
          "update_id" => 1,
          "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "go"}
        }
      ],
      [
        %{
          "update_id" => 2,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "/stop"
          }
        }
      ]
    ]

    client =
      delivery_client(batches, fn
        "sendMessage", %{text: "Working"} ->
          send(Process.whereis(:telegram_test_observer), {:blocked_preview_send, self()})
          receive do: (:release_preview_send -> %{"message_id" => 501})

        _method, _form ->
          %{"message_id" => 900}
      end)

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0,
        rich_drafts_enabled: false
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: "Working"}
    })

    assert_receive {:blocked_preview_send, preview_task}
    monitor = Process.monitor(preview_task)
    send(bot, :poll)

    assert_receive {:cancelled, "telegram-agent"}, 200

    assert_receive {:telegram_request, "sendMessage", %{text: "Stopped the current response."}},
                   200

    assert_receive {:DOWN, ^monitor, :process, ^preview_task, _reason}, 200
    refute_receive {:telegram_request, "sendMessage", %{text: ""}}, 20
    refute_receive {:telegram_request, "sendMessage", %{text: "▌"}}, 20
  end

  test "a blocked preview edit is cancelled by stop and its visible text settles", %{
    directory: directory
  } do
    batches = [
      [
        %{
          "update_id" => 1,
          "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "go"}
        }
      ],
      [
        %{
          "update_id" => 2,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "/stop"
          }
        }
      ]
    ]

    client =
      delivery_client(batches, fn
        "editMessageText", %{text: "First second"} ->
          send(Process.whereis(:telegram_test_observer), {:blocked_preview_edit, self()})
          receive do: (:release_preview_edit -> true)

        "sendMessage", _form ->
          %{"message_id" => 501}

        _method, _form ->
          true
      end)

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0,
        rich_drafts_enabled: false,
        draft_interval_ms: 0
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: "First"}
    })

    assert_receive {:telegram_request, "sendMessage", %{text: "First"}}

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: " second"}
    })

    assert_receive {:blocked_preview_edit, edit_task}
    monitor = Process.monitor(edit_task)
    send(bot, :poll)

    assert_receive {:cancelled, "telegram-agent"}, 200
    assert_receive {:DOWN, ^monitor, :process, ^edit_task, _reason}, 200

    assert_receive {:telegram_request, "editMessageText",
                    %{message_id: 501, parse_mode: "HTML", text: "First second"}},
                   200

    assert_receive {:telegram_request, "sendMessage", %{text: "Stopped the current response."}},
                   200
  end

  test "a blocked final settle does not block stop and is not cancelled", %{directory: directory} do
    batches = [
      [
        %{
          "update_id" => 1,
          "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "go"}
        }
      ],
      [
        %{
          "update_id" => 2,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "/stop"
          }
        }
      ]
    ]

    client =
      delivery_client(batches, fn
        "editMessageText", %{parse_mode: "HTML"} ->
          send(Process.whereis(:telegram_test_observer), {:blocked_final_settle, self()})
          receive do: (:release_final_settle -> true)

        "sendMessage", _form ->
          %{"message_id" => 501}

        _method, _form ->
          true
      end)

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0,
        rich_drafts_enabled: false
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: "Answer"}
    })

    assert_receive {:telegram_request, "sendMessage", %{text: "Answer"}}

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "assistant.completed",
        message: %{text: "Final **answer**"}
      }
    })

    assert_receive {:blocked_final_settle, final_task}
    monitor = Process.monitor(final_task)
    send(bot, :poll)

    assert_receive {:cancelled, "telegram-agent"}, 200

    assert_receive {:telegram_request, "sendMessage", %{text: "Stopped the current response."}},
                   200

    assert Process.alive?(final_task)
    send(final_task, :release_final_settle)
    assert_receive {:DOWN, ^monitor, :process, ^final_task, :normal}, 200
  end

  defp delivery_client(batches, handler) do
    {:ok, queue} = Agent.start_link(fn -> batches end)

    Client.new(
      token: "test-token",
      request: fn options ->
        method = options[:url] |> String.split("/") |> List.last()
        form = options[:form]
        send(Process.whereis(:telegram_test_observer), {:telegram_request, method, form})

        result =
          if method == "getUpdates" do
            Agent.get_and_update(queue, fn
              [] -> {[], []}
              [batch | rest] -> {batch, rest}
            end)
          else
            handler.(method, form)
          end

        {:ok, %{status: 200, body: %{"ok" => true, "result" => result}}}
      end
    )
  end

  test "a blocked rich draft cannot block polling or stop and is cancelled", %{
    directory: directory
  } do
    batches = [
      [
        %{
          "update_id" => 1,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "go"
          }
        }
      ],
      [
        %{
          "update_id" => 2,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "/stop"
          }
        }
      ]
    ]

    {:ok, queue} = Agent.start_link(fn -> batches end)

    client =
      Client.new(
        token: "test-token",
        request: fn options ->
          method = options[:url] |> String.split("/") |> List.last()
          form = options[:form]
          send(Process.whereis(:telegram_test_observer), {:telegram_request, method, form})

          result =
            case method do
              "getUpdates" ->
                Agent.get_and_update(queue, fn
                  [] -> {[], []}
                  [batch | rest] -> {batch, rest}
                end)

              "sendRichMessageDraft" ->
                send(Process.whereis(:telegram_test_observer), {:blocked_draft, self()})
                receive do: (:release_draft -> true)

              "sendMessage" ->
                %{"message_id" => 101}

              _ ->
                true
            end

          {:ok, %{status: 200, body: %{"ok" => true, "result" => result}}}
        end
      )

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0,
        rich_drafts_enabled: true
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: "Working"}
    })

    assert_receive {:blocked_draft, draft_task}
    draft_monitor = Process.monitor(draft_task)

    # The next long poll and /stop are handled while the draft transport is stuck.
    send(bot, :poll)
    assert_receive {:cancelled, "telegram-agent"}, 200

    assert_receive {:telegram_request, "sendMessage", %{text: "Stopped the current response."}},
                   200

    assert_receive {:DOWN, ^draft_monitor, :process, ^draft_task, _reason}, 200
    assert Process.alive?(bot)
  end

  test "a blocked final send cannot block polling or stop and still falls back", %{
    directory: directory
  } do
    batches = [
      [
        %{
          "update_id" => 1,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "go"
          }
        }
      ],
      [
        %{
          "update_id" => 2,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "/stop"
          }
        }
      ]
    ]

    {:ok, queue} = Agent.start_link(fn -> batches end)

    client =
      Client.new(
        token: "test-token",
        request: fn options ->
          method = options[:url] |> String.split("/") |> List.last()
          form = options[:form]
          send(Process.whereis(:telegram_test_observer), {:telegram_request, method, form})

          case method do
            "getUpdates" ->
              result =
                Agent.get_and_update(queue, fn
                  [] -> {[], []}
                  [batch | rest] -> {batch, rest}
                end)

              {:ok, %{status: 200, body: %{"ok" => true, "result" => result}}}

            "sendRichMessage" ->
              send(Process.whereis(:telegram_test_observer), {:blocked_final, self()})
              receive do: (:release_final -> :ok)

              {:ok,
               %{
                 status: 400,
                 body: %{"ok" => false, "description" => "rich unavailable"}
               }}

            "sendMessage" ->
              {:ok,
               %{
                 status: 200,
                 body: %{"ok" => true, "result" => %{"message_id" => 101}}
               }}

            _ ->
              {:ok, %{status: 200, body: %{"ok" => true, "result" => true}}}
          end
        end
      )

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0,
        rich_drafts_enabled: false
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "assistant.completed",
        message: %{text: "Final **answer**"}
      }
    })

    assert_receive {:blocked_final, final_task}
    final_monitor = Process.monitor(final_task)

    # A final is durable work: /stop stays responsive but does not cancel it.
    send(bot, :poll)
    assert_receive {:cancelled, "telegram-agent"}, 200

    assert_receive {:telegram_request, "sendMessage", %{text: "Stopped the current response."}},
                   200

    assert Process.alive?(final_task)
    send(final_task, :release_final)

    assert_receive {:telegram_request, "sendMessage",
                    %{parse_mode: "HTML", text: "Final <b>answer</b>"}},
                   200

    assert_receive {:DOWN, ^final_monitor, :process, ^final_task, :normal}, 200
    assert Process.alive?(bot)
  end

  test "default Telegram turns avoid rich drafts and still accept stop while running", %{
    directory: directory
  } do
    Application.delete_env(:brood_server, :telegram_rich_drafts_enabled)

    batches = [
      [
        %{
          "update_id" => 1,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "go"
          }
        }
      ],
      [
        %{
          "update_id" => 2,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "/stop"
          }
        }
      ]
    ]

    {:ok, bot} = start_question_bot(directory, batches)

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.delta", text: "Working"}
    })

    send(bot, {
      :conversation_event,
      %{
        agent_id: "telegram-agent",
        event: "tool.started",
        call_id: "slow-call",
        description: "Long-running work"
      }
    })

    refute_receive {:telegram_request, "sendRichMessageDraft", _}, 50

    send(bot, :poll)
    assert_receive {:cancelled, "telegram-agent"}, 100

    assert_receive {:telegram_request, "sendMessage",
                    %{
                      text: "Stopped the current response."
                    }}

    send(bot, {
      :conversation_event,
      %{agent_id: "telegram-agent", event: "assistant.completed", message: nil}
    })

    assert_receive {:telegram_request, "editMessageText",
                    %{message_id: 101, parse_mode: "HTML", text: final}}

    assert final =~ "Working"
    refute_receive {:telegram_request, "sendRichMessageDraft", _}, 50
  end

  test "typing stays active while rich drafts stream", %{directory: directory} do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "go"}
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        typing_interval_ms: 25
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})
    assert_receive {:telegram_request, "sendChatAction", _}

    send(
      bot,
      {:conversation_event,
       %{agent_id: "telegram-agent", event: "assistant.delta", text: "Streaming"}}
    )

    assert_receive {:telegram_request, "sendRichMessageDraft", _}
    assert_receive {:telegram_request, "sendChatAction", _}, 100
  end

  test "tool deltas coalesce into throttled draft updates", %{directory: directory} do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "go"}
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        draft_interval_ms: 40
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}

    for code <- ["File.", "read!", "(\"mix.exs\")"] do
      send(
        bot,
        {:conversation_event,
         %{agent_id: "telegram-agent", event: "tool.call.delta", call_id: "call-1", code: code}}
      )
    end

    # The first delta opens the turn draft immediately.
    assert_receive {:telegram_request, "sendRichMessageDraft", %{draft_id: draft_id}}, 100

    # The two later deltas within the same interval collapse into a single
    # throttled draft update rather than one send each.
    assert_receive {:telegram_request, "sendRichMessageDraft",
                    %{draft_id: ^draft_id, rich_message: coalesced}},
                   100

    assert Jason.decode!(coalesced) == %{"markdown" => "✍️ Inspecting the project"}

    refute_receive {:telegram_request, "sendRichMessageDraft", _}, 60
    refute_receive {:telegram_request, "sendMessage", _}, 10
    refute_receive {:telegram_request, "editMessageText", _}, 10
  end

  test "a rate-limited draft is dropped silently and the turn still delivers", %{
    directory: directory
  } do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "go"}
      }
    ]

    client =
      Client.new(
        token: "test-token",
        request: fn options ->
          method = options[:url] |> String.split("/") |> List.last()
          form = options[:form]
          send(Process.whereis(:telegram_test_observer), {:telegram_request, method, form})

          cond do
            method == "getUpdates" ->
              {:ok, %{status: 200, body: %{"ok" => true, "result" => updates}}}

            # Every ephemeral draft is rate-limited.
            method == "sendRichMessageDraft" ->
              {:ok,
               %{
                 status: 429,
                 body: %{
                   "ok" => false,
                   "description" => "Too Many Requests",
                   "parameters" => %{"retry_after" => 1}
                 }
               }}

            method == "sendRichMessage" ->
              {:ok, %{status: 200, body: %{"ok" => true, "result" => %{"message_id" => 101}}}}

            true ->
              {:ok, %{status: 200, body: %{"ok" => true, "result" => true}}}
          end
        end
      )

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}
    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    send(
      bot,
      {:conversation_event,
       %{agent_id: "telegram-agent", event: "tool.call.delta", call_id: "call-1", code: "File."}}
    )

    # The draft attempt is refused; a preview is best-effort, so nothing is
    # reported to the chat and drafting is quietly disabled.
    assert_receive {:telegram_request, "sendRichMessageDraft", _}, 100
    refute_receive {:telegram_request, "sendMessage", _}, 300

    send(
      bot,
      {:conversation_event,
       %{
         agent_id: "telegram-agent",
         event: "assistant.completed",
         message: %{text: "Answer ready"}
       }}
    )

    # The durable per-turn message is still delivered.
    assert_receive {:telegram_request, "sendRichMessage", %{rich_message: rich}}
    assert Jason.decode!(rich)["markdown"] =~ "Answer ready"
    refute_receive {:telegram_request, "sendMessage", _}, 100
  end

  test "a rate-limited final response is retained until durable delivery", %{directory: directory} do
    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "go"}
      }
    ]

    client =
      Client.new(
        token: "test-token",
        request: fn options ->
          method = options[:url] |> String.split("/") |> List.last()
          form = options[:form]
          send(Process.whereis(:telegram_test_observer), {:telegram_request, method, form})

          case method do
            "getUpdates" ->
              {:ok, %{status: 200, body: %{"ok" => true, "result" => updates}}}

            "sendRichMessage" ->
              {:ok,
               %{
                 status: 429,
                 body: %{
                   "ok" => false,
                   "description" => "Too Many Requests",
                   "parameters" => %{"retry_after" => 1}
                 }
               }}

            "sendMessage" ->
              {:ok, %{status: 200, body: %{"ok" => true, "result" => %{"message_id" => 101}}}}

            _ ->
              {:ok, %{status: 200, body: %{"ok" => true, "result" => true}}}
          end
        end
      )

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "go"}

    send(bot, {:conversation_event, %{agent_id: "telegram-agent", event: "run.started"}})

    send(
      bot,
      {:conversation_event,
       %{agent_id: "telegram-agent", event: "assistant.delta", text: "Durable answer"}}
    )

    assert_receive {:telegram_request, "sendRichMessageDraft", %{rich_message: draft}}
    assert Jason.decode!(draft) == %{"markdown" => "Durable answer"}

    send(
      bot,
      {:conversation_event,
       %{
         agent_id: "telegram-agent",
         event: "assistant.completed",
         message: %{text: "Durable answer"}
       }}
    )

    assert_receive {:telegram_request, "sendRichMessage", _}
    refute_receive {:telegram_request, "sendRichMessageDraft", %{rich_message: _}}, 100

    assert_receive {:telegram_request, "sendMessage", %{text: delayed}}, 1_100
    assert delayed =~ "Durable answer"
    assert delayed =~ "rate-limited"
  end

  defp photo_update(overrides \\ %{}) do
    message =
      Map.merge(
        %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "caption" => "what is this?",
          "photo" => [
            %{"file_id" => "photo-small", "width" => 90, "height" => 60},
            %{"file_id" => "photo-big", "width" => 900, "height" => 600}
          ]
        },
        overrides
      )

    [%{"update_id" => 1, "message" => message}]
  end

  defp media_bot(directory, client) do
    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0,
        attachments_base: directory
      )

    send(bot, :poll)
    bot
  end

  test "photo update downloads the largest size and steers with an attachment", %{
    directory: directory
  } do
    bytes = "fake-image-bytes"
    bot = media_bot(directory, fake_media_client(photo_update(), file_body: bytes))

    assert_receive :agent_created
    assert_receive {:telegram_request, "getFile", %{file_id: "photo-big"}}
    assert_receive {:telegram_download, url}
    assert url == "https://api.telegram.org/file/bottest-token/files/photo-big.bin"

    assert_receive {:steered_with_attachments, "telegram-agent", "what is this?", [attachment]}
    sha256 = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    assert attachment.media_type == "image/jpeg"
    assert attachment.sha256 == sha256

    assert attachment.path ==
             Path.join([directory, "attachments", "telegram-agent", sha256 <> ".jpg"])

    assert File.read!(attachment.path) == bytes
    GenServer.stop(bot)
  end

  test "image documents steer with their own media type", %{directory: directory} do
    updates =
      photo_update(%{
        "photo" => nil,
        "caption" => "diagram",
        "document" => %{"file_id" => "doc-1", "mime_type" => "image/png"}
      })
      |> update_in([Access.at(0), "message"], &Map.delete(&1, "photo"))

    bot = media_bot(directory, fake_media_client(updates, file_body: "png-bytes"))

    assert_receive {:telegram_request, "getFile", %{file_id: "doc-1"}}
    assert_receive {:steered_with_attachments, "telegram-agent", "diagram", [attachment]}
    assert attachment.media_type == "image/png"
    assert String.ends_with?(attachment.path, ".png")
    GenServer.stop(bot)
  end

  test "oversize photos are rejected with a clear message instead of dropped", %{
    directory: directory
  } do
    client = fake_media_client(photo_update(), file_size: 25 * 1024 * 1024)
    bot = media_bot(directory, client)

    assert_receive {:telegram_request, "getFile", %{file_id: "photo-big"}}
    assert_receive {:telegram_request, "sendMessage", %{text: text}}
    assert text =~ "could not receive that image"
    assert text =~ "20 MB"
    refute_receive {:steered_with_attachments, _id, _text, _attachments}
    GenServer.stop(bot)
  end

  test "photo download failures are reported to the chat", %{directory: directory} do
    client = fake_media_client(photo_update(), download_status: 404)
    bot = media_bot(directory, client)

    assert_receive {:telegram_download, _url}
    assert_receive {:telegram_request, "sendMessage", %{text: text}}
    assert text =~ "could not receive that image"
    assert text =~ "HTTP 404"
    refute_receive {:steered_with_attachments, _id, _text, _attachments}
    GenServer.stop(bot)
  end

  test "non-image documents are answered, not silently dropped", %{directory: directory} do
    updates =
      photo_update(%{
        "document" => %{"file_id" => "doc-2", "mime_type" => "application/pdf"}
      })
      |> update_in([Access.at(0), "message"], &Map.delete(&1, "photo"))

    bot = media_bot(directory, fake_media_client(updates, []))

    assert_receive {:telegram_request, "sendMessage", %{text: text}}
    assert text =~ "only receive image attachments"
    refute_receive {:telegram_request, "getFile", _form}
    refute_receive {:steered_with_attachments, _id, _text, _attachments}
    GenServer.stop(bot)
  end

  defp fake_media_client(updates, opts) do
    file_body = Keyword.get(opts, :file_body, "bytes")
    file_size = Keyword.get(opts, :file_size, byte_size(file_body))
    download_status = Keyword.get(opts, :download_status, 200)

    Client.new(
      token: "test-token",
      request: fn options ->
        method = options[:url] |> String.split("/") |> List.last()

        send(
          Process.whereis(:telegram_test_observer),
          {:telegram_request, method, options[:form]}
        )

        result =
          cond do
            method == "getUpdates" ->
              updates

            method == "sendMessage" ->
              %{"message_id" => 101}

            method == "getFile" ->
              %{
                "file_id" => options[:form][:file_id],
                "file_size" => file_size,
                "file_path" => "files/#{options[:form][:file_id]}.bin"
              }

            true ->
              true
          end

        {:ok, %{status: 200, body: %{"ok" => true, "result" => result}}}
      end,
      download: fn options ->
        send(Process.whereis(:telegram_test_observer), {:telegram_download, options[:url]})
        {:ok, %{status: download_status, body: file_body}}
      end
    )
  end

  test "/start greets instead of reporting an unknown command", %{directory: directory} do
    client =
      fake_client([
        %{
          "update_id" => 1,
          "message" => %{
            "from" => %{"id" => 123},
            "chat" => %{"id" => 456},
            "text" => "/start"
          }
        }
      ])

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false,
        poll_timeout: 0
      )

    send(bot, :poll)

    assert_receive {:telegram_request, "sendMessage", form}
    assert form.text =~ "Brood Agent"
    refute form.text =~ "Unknown command"
    refute form.text =~ "I'm Brood,"
    # /start greets plainly; the control keyboard stays behind /menu.
    refute Map.has_key?(form, :reply_markup) and form.reply_markup not in [nil, ""]
    assert Process.alive?(bot)
  end

  test "delivery recovery logs correlated diagnostics and warns once per cooldown window", %{
    directory: directory
  } do
    client =
      Client.new(
        token: "test-token",
        request: fn options ->
          method = options[:url] |> String.split("/") |> List.last()

          send(
            Process.whereis(:telegram_test_observer),
            {:telegram_request, method, options[:form]}
          )

          case method do
            "getUpdates" -> {:ok, %{status: 200, body: %{"ok" => true, "result" => []}}}
            _ -> {:ok, %{status: 200, body: %{"ok" => true, "result" => %{"message_id" => 7}}}}
          end
        end
      )

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: client,
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        # First transient send failure: the user gets a reference that ties the
        # visible warning to the local failure and recovery log entries.
        send(bot, {:telegram_delivery_error, "final response", :timeout})
        assert_receive {:telegram_request, "sendMessage", form}, 2_000
        assert form[:text] =~ "delivery error"
        assert [diagnostic] = Regex.run(~r/tg-[a-z0-9]+-[a-z0-9]+/, form[:text])
        :sys.get_state(bot)

        send(Process.whereis(:telegram_test_observer), {:diagnostic, diagnostic})

        # Second failure inside the cooldown window: log-only, no chat warning.
        send(bot, {:telegram_delivery_error, "final response", :timeout})
        refute_receive {:telegram_request, "sendMessage", _}, 1_600
        :sys.get_state(bot)
      end)

    assert_receive {:diagnostic, diagnostic}
    assert log =~ "Telegram chat delivery failed; pausing delivery"
    assert log =~ "Telegram chat delivery resumed"
    assert log =~ "diagnostic=#{diagnostic}"
    assert log =~ ~s(operation="final response")
    assert log =~ "retry_in_ms=1000"
    assert log =~ "elapsed_ms="
    assert log =~ "attempts=1"
    assert log =~ "reason=:timeout"
  end

  test "a getUpdates conflict names the other poller once and does not pause the chat", %{
    directory: directory
  } do
    File.mkdir_p!(directory)

    File.write!(
      Path.join(directory, "binding.json"),
      Jason.encode!(%{
        "binding" => %{"agent_id" => "telegram-agent", "chat_id" => 456, "thread_id" => nil}
      })
    )

    {:ok, polls} = Agent.start_link(fn -> 0 end)

    client =
      Client.new(
        token: "test-token",
        request: fn options ->
          method = options[:url] |> String.split("/") |> List.last()

          send(
            Process.whereis(:telegram_test_observer),
            {:telegram_request, method, options[:form]}
          )

          cond do
            method == "getUpdates" and Agent.get_and_update(polls, &{&1, &1 + 1}) < 2 ->
              {:ok,
               %{
                 status: 409,
                 body: %{
                   "ok" => false,
                   "description" =>
                     "Conflict: terminated by other getUpdates request; make sure that only one bot instance is running"
                 }
               }}

            method == "getUpdates" ->
              {:ok, %{status: 200, body: %{"ok" => true, "result" => []}}}

            method == "sendMessage" ->
              {:ok, %{status: 200, body: %{"ok" => true, "result" => %{"message_id" => 101}}}}

            true ->
              {:ok, %{status: 200, body: %{"ok" => true, "result" => true}}}
          end
        end
      )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        {:ok, bot} =
          Bot.start_link(
            name: nil,
            client: client,
            allowed_user_id: 123,
            state_dir: directory,
            agents: FakeAgents,
            schedule_poll: false,
            tool_publish_interval_ms: 10
          )

        send(bot, :poll)
        assert_receive {:telegram_request, "getUpdates", _}, 500

        # First 409 names the other getUpdates client. Later collisions stay
        # in the log so a stuck second poller does not page every retry.
        assert_receive {:telegram_request, "sendMessage", form}, 2_000
        assert form[:text] =~ "already polling this Telegram bot"
        assert form[:text] =~ "getUpdates"
        refute form[:text] =~ "delivery error"

        send(bot, :poll)
        assert_receive {:telegram_request, "getUpdates", _}, 500
        refute_receive {:telegram_request, "sendMessage", _}, 1_600

        send(bot, {:telegram_delivery_error, "polling", "Telegram HTTP 409: Conflict"})
        send(bot, {:telegram_delivery_error, "webhook cleanup", "Telegram HTTP 409: Conflict"})
        refute_receive {:telegram_request, "sendMessage", _}, 1_600

        send(
          bot,
          {:conversation_event,
           %{
             agent_id: "telegram-agent",
             event: "tool.call.delta",
             call_id: "call-1",
             code: "File."
           }}
        )

        assert_receive {:telegram_request, "sendRichMessageDraft", %{rich_message: activity}}, 200
        text = Jason.decode!(activity)["markdown"]
        assert text =~ "Running Elixir"
        refute text =~ "delivery error"
      end)

    assert log =~ "polling"
    assert log =~ "409"
  end

  test "default Bot state holds no local function captures that break on code reload", %{
    directory: directory
  } do
    {:ok, bot} =
      Bot.start_link(
        name: nil,
        token: "test-token",
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        schedule_poll: false
      )

    assert local_funs(:sys.get_state(bot)) == []
    GenServer.stop(bot)
  end

  defmodule ExternalModels do
    def available do
      [%{provider: "codex", model: "gpt-5.6-luna", available: true}]
    end
  end

  test "default /daemon restart dispatches via Application env and /model works without local closures in state",
       %{directory: directory} do
    previous_restart = Application.fetch_env(:brood_server, :daemon_restart)

    on_exit(fn ->
      case previous_restart do
        {:ok, value} -> Application.put_env(:brood_server, :daemon_restart, value)
        :error -> Application.delete_env(:brood_server, :daemon_restart)
      end
    end)

    parent = self()

    Application.put_env(:brood_server, :daemon_restart, fn ->
      send(parent, :default_daemon_restart_requested)
    end)

    updates = [
      %{
        "update_id" => 1,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "hello"}
      },
      %{
        "update_id" => 2,
        "message" => %{"from" => %{"id" => 123}, "chat" => %{"id" => 456}, "text" => "/model"}
      },
      %{
        "update_id" => 3,
        "message" => %{
          "from" => %{"id" => 123},
          "chat" => %{"id" => 456},
          "text" => "/daemon restart"
        }
      }
    ]

    {:ok, bot} =
      Bot.start_link(
        name: nil,
        client: fake_client(updates),
        allowed_user_id: 123,
        state_dir: directory,
        agents: FakeAgents,
        models: &ExternalModels.available/0,
        schedule_poll: false
      )

    # Excluding the test's fake_client transport, Bot state holds zero local
    # closures (daemon_restart defaults to nil; models is an external MFA).
    assert bot |> :sys.get_state() |> Map.delete(:client) |> local_funs() == []

    send(bot, :poll)
    assert_receive {:steered, "telegram-agent", "hello"}, 1_000

    assert_receive {:telegram_request, "sendMessage",
                    %{text: "Current model:" <> _, reply_markup: markup}},
                   1_000

    assert Jason.decode!(markup)["inline_keyboard"]
           |> List.flatten()
           |> Enum.any?(&(&1["callback_data"] == "brood:model-provider:codex"))

    assert_receive {:telegram_request, "sendMessage", %{text: "♻️ Restarting" <> _}}, 1_000
    assert_receive :default_daemon_restart_requested, 1_000
    assert Process.alive?(bot)
    GenServer.stop(bot)
  end

  defp local_funs(term), do: collect_local_funs(term, [])

  defp collect_local_funs(fun, acc) when is_function(fun) do
    if :erlang.fun_info(fun, :type) == {:type, :local}, do: [fun | acc], else: acc
  end

  defp collect_local_funs(map, acc) when is_map(map) do
    Enum.reduce(Map.to_list(map), acc, fn {k, v}, acc ->
      acc = collect_local_funs(k, acc)
      collect_local_funs(v, acc)
    end)
  end

  defp collect_local_funs(tuple, acc) when is_tuple(tuple) do
    tuple
    |> Tuple.to_list()
    |> Enum.reduce(acc, &collect_local_funs/2)
  end

  defp collect_local_funs([head | tail], acc) do
    acc = collect_local_funs(head, acc)
    collect_local_funs(tail, acc)
  end

  defp collect_local_funs(_other, acc), do: acc
end
