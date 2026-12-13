defmodule Brood.Server.AgentWorker do
  @moduledoc """
  Per-agent supervisor: Conversation and its AgentRepl are siblings under one
  restart budget so a flapping agent cannot exhaust the fleet-wide
  AgentSupervisor intensity and take every other agent down with it.

  Tree shape:

      AgentSupervisor (DynamicSupervisor)
        └── AgentWorker (this module, :rest_for_one)
              ├── AgentRepl   (permanent)
              └── Conversation (permanent)

  The curator stays a separate temporary child of AgentSupervisor so a bad
  curation run never charges this agent's budget.
  """

  use Supervisor

  require Logger

  alias Brood.Server.{AgentMetadata, AgentRepl, Conversation}

  @registry Brood.Server.AgentRegistry

  def start_link(options) when is_list(options) do
    agent_id = Keyword.fetch!(options, :agent_id)

    Supervisor.start_link(__MODULE__, options, name: worker_name(agent_id))
  end

  def child_spec(options) when is_list(options) do
    agent_id = Keyword.fetch!(options, :agent_id)

    %{
      id: {:agent_worker, agent_id},
      start: {__MODULE__, :start_link, [options]},
      type: :supervisor,
      restart: :permanent,
      shutdown: :infinity
    }
  end

  @doc "Registry via-tuple for this agent's worker supervisor."
  def worker_name(agent_id) when is_binary(agent_id),
    do: {:via, Registry, {@registry, {:worker, agent_id}}}

  @doc "Registry via-tuple for this agent's REPL."
  def repl_name(agent_id) when is_binary(agent_id),
    do: {:via, Registry, {@registry, {:repl, agent_id}}}

  @doc "Registry via-tuple for this agent's Conversation (same key Agents already uses)."
  def conversation_name(agent_id) when is_binary(agent_id),
    do: {:via, Registry, {@registry, agent_id}}

  @doc "Pid of the worker supervisor, or nil."
  def whereis(agent_id) when is_binary(agent_id) do
    case Registry.lookup(@registry, {:worker, agent_id}) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  @doc "Pid of the agent REPL, or nil."
  def repl_pid(agent_id) when is_binary(agent_id) do
    case Registry.lookup(@registry, {:repl, agent_id}) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  @doc "Pid of the agent Conversation, or nil."
  def conversation_pid(agent_id) when is_binary(agent_id) do
    case Registry.lookup(@registry, agent_id) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  @impl true
  def init(options) do
    agent_id = Keyword.fetch!(options, :agent_id)
    store? = Keyword.get(options, :store, true)

    case load_worker_settings(agent_id, store?) do
      {:ok, settings} ->
        permission_mode =
          Map.get(settings, :permission_mode, Brood.Server.Permission.default_mode())

        children = [
          %{
            id: AgentRepl,
            start:
              {AgentRepl, :start_link,
               [
                 [
                   agent_id: agent_id,
                   permission_mode: permission_mode,
                   checkpoint?: store?,
                   name: repl_name(agent_id)
                 ]
               ]},
            restart: :permanent,
            type: :worker,
            shutdown: 5_000
          },
          %{
            id: Conversation,
            start:
              {Conversation, :start_link,
               [
                 conversation_opts(options, agent_id, store?)
               ]},
            restart: :permanent,
            type: :worker,
            shutdown: 10_000
          }
        ]

        # REPL first, Conversation second: a REPL crash restarts Conversation with
        # a fresh sibling handle (clean rebind via init). Intensity stays local to
        # this worker so peers under AgentSupervisor are unaffected.
        Supervisor.init(children, strategy: :rest_for_one)

      {:error, reason} ->
        Logger.warning(
          "AgentWorker refusing to start for #{agent_id}: #{AgentMetadata.format_error(reason)}"
        )

        :ignore
    end
  end

  defp load_worker_settings(agent_id, store?) do
    case AgentMetadata.load_strict(agent_id) do
      {:ok, settings} -> {:ok, settings}
      {:error, :enoent} when not store? -> {:ok, AgentMetadata.load(agent_id)}
      {:error, _} = error -> error
    end
  end

  defp conversation_opts(options, agent_id, store?) do
    [
      name: conversation_name(agent_id),
      agent_id: agent_id,
      store: store?,
      # Pass the via-tuple so Conversation never owns start_link of the REPL.
      repl: repl_name(agent_id),
      register?: Keyword.get(options, :register?, true),
      inference: Keyword.get(options, :inference)
    ]
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
  end
end
