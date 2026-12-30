defmodule Brood.Server.ManualTurns do
  @moduledoc """
  Single-operation admission for a sole trusted controller in an isolated VM.
  Handlers must gate all provider work; peer delivery alone grants no permit.
  `:started` means admission, not completion. `:uncertain` requires
  reconciliation, never automatic retry. Before acknowledging pause, the
  supervisor must additionally verify provider entry and settle any handoff.
  """
  @marker "manual-turns"
  @version "brood-manual-turns:1\n"
  @timeout 5_000
  @denied {:error, "manual dispatch not confirmed"}

  def install!(mode) when mode in [:new, :recover] do
    ensure!(
      Application.fetch_env(:brood_server, :manual_turns) == :error,
      "manual turns already configured"
    )

    ensure!(
      Application.get_env(:brood_server, :curator) == false and
        Application.get_env(:brood_server, :default_inference) == :forbidden,
      "disable curator and built-in inference before installing manual turns"
    )

    ensure!(
      is_nil(Process.whereis(Brood.Server.Supervisor)) and
        not List.keymember?(Application.started_applications(), :brood_server, 0),
      "install manual turns before starting brood_server"
    )

    dir = System.get_env("BROOD_STATE_DIR")

    ensure!(
      is_binary(dir) and Path.type(dir) == :absolute and
        Path.expand(dir) == dir and File.dir?(dir),
      "BROOD_STATE_DIR must name an existing absolute directory"
    )

    ensure!(
      File.lstat(Path.join(dir, "runtime.json")) == {:error, :enoent},
      "runtime.json must be absent"
    )

    marker = Path.join(dir, @marker)

    case mode do
      :new ->
        ensure!(File.ls(dir) == {:ok, []}, "new state directory must be empty")

        result =
          File.open(marker, [:write, :binary, :exclusive, :sync], fn io ->
            IO.binwrite(io, @version)
          end)

        ensure!(result == {:ok, :ok}, "cannot persist manual turns marker")

      :recover ->
        ensure!(
          File.read(marker) == {:ok, @version},
          "missing or invalid manual turns marker"
        )
    end

    Application.put_env(:brood_server, :manual_turns, {dir, self(), :held})
  end

  # A dead controller still identifies a manual instance. Keep conversations
  # passive (including replacements) until the embedding VM is restarted.
  def controller! do
    dir = Brood.Server.Paths.state_dir()
    config = Application.fetch_env(:brood_server, :manual_turns)
    marker = Path.join(dir, @marker)

    case {config, File.read(marker)} do
      {:error, {:error, :enoent}} ->
        ensure!(
          File.lstat(marker) == {:error, :enoent},
          "unreadable manual turns marker"
        )

        nil

      {{:ok, {configured, pid, _}}, {:ok, @version}} ->
        ensure!(
          configured === dir and is_binary(configured) and
            Path.type(configured) == :absolute and Path.expand(configured) == configured,
          "manual turns directory mismatch"
        )

        ensure!(
          is_pid(pid) and node(pid) == node(),
          "manual turns controller unavailable"
        )

        pid

      _ ->
        raise ArgumentError, "manual turns configuration or marker mismatch"
    end
  end

  def snapshot(server), do: GenServer.call(server, :manual_snapshot)

  # Only the controller serializes permission changes and work admissions.
  # Each boot starts held. Releasing never wakes a conversation by itself.
  def held? do
    ensure!(controller!() === self(), "only the controller may inspect permission")
    fault?() or match?({_, _, :held}, Application.fetch_env!(:brood_server, :manual_turns))
  end

  def pause do
    put_permission(:held)
    :ok
  end

  def release do
    ensure!(not fault?(), "delivery failed, reconcile and restart the VM")
    put_permission(make_ref())
  end

  # A cast has no return path to the sender. Latch failure outside the
  # recipient so replacing its process cannot make an old batch valid.
  @doc false
  def delivery_failed(owner, agent, sender, text, hops, attachments) do
    Application.put_env(:brood_server, :manual_delivery_fault, true)
    send(owner, {:manual_delivery_failed, agent, sender, text, hops, attachments})
    :ok
  end

  defp fault?, do: Application.get_env(:brood_server, :manual_delivery_fault, false)

  defp put_permission(permission) do
    ensure!(controller!() === self(), "only the controller may change permission")

    Application.put_env(
      :brood_server,
      :manual_turns,
      {Brood.Server.Paths.state_dir(), self(), permission}
    )

    permission
  end

  defp allowed?(permission) do
    {_, _, current} = Application.fetch_env!(:brood_server, :manual_turns)
    is_reference(permission) and permission == current and not fault?()
  end

  @doc """
  Admit one reviewed batch. Return `{:ok, text}` or `{:error, safe_message}`
  from the callback, using nonblank UTF-8 strings. Successful maps with
  a `:text` field contribute only that text. Keep usage and effect records
  independently. Admission does not confirm completion.
  """
  def run(server, expected, permission, fun) do
    ensure!(controller!() === self(), "only the manual controller may run work")
    ensure!(is_function(fun, 2), "manual work must have arity two")

    ensure!(
      is_list(expected) and expected != [] and peers(expected) === expected,
      "expected must be a nonempty peer snapshot"
    )

    if allowed?(permission) do
      case dispatch(server, expected, permission, fun) do
        :uncertain ->
          pause()
          :uncertain

        result ->
          result
      end
    else
      {:error, :held}
    end
  end

  defp dispatch(server, expected, permission, fun) do
    ref = make_ref()

    reply =
      try do
        GenServer.call(server, {:manual_run, expected, permission, ref}, @timeout)
      catch
        :exit, _ -> :uncertain
      end

    case reply do
      :prepared -> authorize(ref, fun)
      {:error, _} = error -> error
      _ -> :uncertain
    end
  end

  defp authorize(ref, fun) do
    receive do
      {:manual_ready, ^ref, pid} when is_pid(pid) and node(pid) == node() ->
        send(pid, {ref, fun})

        receive do
          {:manual_entered, ^ref, ^pid} -> :started
        after
          @timeout -> :uncertain
        end
    after
      @timeout -> :uncertain
    end
  end

  def inference(owner, ref, permission)
      when is_pid(owner) and node(owner) == node() and is_reference(ref) do
    fn messages, on_inbox ->
      monitor = Process.monitor(owner)
      send(owner, {:manual_ready, ref, self()})

      try do
        receive do
          {^ref, fun} when is_function(fun, 2) ->
            if Process.alive?(owner) and allowed?(permission) do
              send(owner, {:manual_entered, ref, self()})

              try do
                callback_result(fun.(messages, on_inbox))
              catch
                _, _ -> {:error, "callback failed, reconcile before continuing"}
              end
            else
              @denied
            end

          {:DOWN, ^monitor, :process, ^owner, _} ->
            @denied
        after
          @timeout -> @denied
        end
      after
        Process.demonitor(monitor, [:flush])
      end
    end
  end

  # Do not persist arbitrary provider terms or pass untrusted metadata
  # into the ordinary conversation handler. A bad result may follow an effect.
  @invalid {:error, "invalid callback result, reconcile before continuing"}

  defp callback_result({:ok, %{text: text}}) when is_binary(text),
    do: callback_result({:ok, text})

  defp callback_result({status, text} = result)
       when status in [:ok, :error] and is_binary(text) and text != "" do
    if String.valid?(text) and String.trim(text) != "", do: result, else: @invalid
  end

  defp callback_result(_), do: @invalid

  def peers(items) do
    for %{lane: "steer", id: id, sender: sender} = item <- items,
        is_binary(id) and is_binary(sender) and
          sender not in ["user", "goal", "vision", "background"],
        do: Map.drop(item, [:at, :telemetry_submitted_at])
  end

  def prepare(
        %{manual_owner: owner, task: nil, compact_task: nil, store?: true} = state,
        owner,
        permission,
        [_ | _] = expected
      )
      when is_pid(owner) do
    alias Brood.Server.{AgentMetadata, ConversationStore}

    with ^owner <- controller!(),
         true <- Process.alive?(owner) and allowed?(permission),
         true <- expected === peers(state.steer_queue),
         ids = Enum.map(expected, & &1.id),
         true <- Enum.uniq(ids) === ids,
         [] <- Brood.Server.Conversation.inflight_deliveries(self()),
         {:ok, settings} <- AgentMetadata.load_strict(state.agent_id),
         true <- settings.goal_status == "none",
         {:ok, pending} <- ConversationStore.strict_pending(state.agent_id),
         true <- peers(pending) === expected,
         receipts = Map.new(pending, &{&1.id, &1}),
         true <- map_size(receipts) == length(pending),
         true <- Enum.all?(ids, &valid_report?(receipts[&1])),
         true <- allowed?(permission) do
      # Commit the original queue entries. Rehydrate arrival time from
      # the journal after restart, preserving any live telemetry.
      {items, kept} = Enum.split_with(state.steer_queue, &(&1.id in ids))
      entries = Enum.map(items, &Map.put(&1, :at, receipts[&1.id].at))
      {:ok, %{state | settings: settings, steer_queue: kept}, entries}
    else
      _ -> {:error, :reconcile}
    end
  end

  def prepare(_, _, _, _), do: {:error, :unavailable}

  # Peer messages project text only. Never silently discard richer input.
  defp valid_report?(%{at: at} = item) when is_binary(at) and at != "" do
    not Map.has_key?(item, :attachments) and not Map.has_key?(item, :mention_context)
  end

  defp valid_report?(_), do: false

  defp ensure!(true, _message), do: :ok
  defp ensure!(_, message), do: raise(ArgumentError, message)
end
