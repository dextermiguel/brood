defmodule Brood.Server.Permission do
  @moduledoc """
  Single authority for per-agent REPL permission modes and synchronous authorization.

  A cheap AST review decides whether any gate is warranted. Read-only
  inspection and pure computation skip TypeSafe. Review-worthy source still
  follows the session mode. Approve mode is autonomous: TypeSafe decides approve, deny, or unclear.
  Manual mode parks review-worthy evaluations for a user decision.
  """

  alias Brood.Server.{
    AgentMetadata,
    DangerClassifier,
    MCP,
    Paths,
    PermissionContext,
    Secrets,
    Soul,
    Todo,
    Typesafe
  }

  @modes ~w(allow_all approve manual)
  @default_mode "allow_all"

  def modes, do: @modes
  def default_mode, do: @default_mode
  def valid_mode?(mode), do: mode in @modes

  def get_mode(agent_id) when is_binary(agent_id),
    do: AgentMetadata.load(agent_id).permission_mode

  def set_mode(agent_id, mode) when is_binary(agent_id) and mode in @modes,
    do: AgentMetadata.update(agent_id, %{permission_mode: mode})

  def set_mode(_agent_id, _mode), do: {:error, :invalid_permission_mode}

  def authorize(source, mode, options \\ []) when is_binary(source) do
    case DangerClassifier.hard_ban(source) do
      {:deny, reason} ->
        {:deny, :hard_banned, reason}

      :ok ->
        case DangerClassifier.review(source) do
          {:skip, reason} -> {:allow, reason}
          :required -> authorize_mode(source, mode, options)
        end
    end
  end

  @doc """
  Inspects every candidate concurrently and returns verdicts in candidate order.

  A candidate is a source binary or a `{source, event_context}` pair; the pair
  form routes that inspection's `permission.approval.*` events through the
  originating call's context (tool, call id, description). Without this, a
  provider round holding several tool calls pays its verdict latencies
  serially: each later call's inspection only starts once the earlier call has
  finished executing. Starting them together bounds the round by the slowest
  single verdict.
  """
  def authorize_many(candidates, mode, options \\ [])

  def authorize_many([], _mode, _options), do: []

  def authorize_many(candidates, mode, options) when is_list(candidates) do
    Task.Supervisor.async_stream_nolink(
      Brood.Server.TaskSupervisor,
      candidates,
      fn
        {source, event_context} when is_binary(source) ->
          authorize(source, mode, Keyword.put(options, :event_context, event_context))

        source when is_binary(source) ->
          authorize(source, mode, options)
      end,
      max_concurrency: length(candidates),
      ordered: true,
      timeout: :infinity
    )
    |> Enum.map(fn
      {:ok, verdict} ->
        verdict

      {:exit, reason} ->
        {:deny, :classifier_error, "TypeSafe classifier unavailable: #{inspect(reason)}"}
    end)
  end

  defp authorize_mode(_source, "allow_all", _options),
    do: {:allow, "allow all is enabled"}

  defp authorize_mode(_source, "manual", _options),
    do: {:deny, :manual, "manual approval required"}

  defp authorize_mode(_source, mode, _options) when mode not in @modes,
    do: {:deny, :invalid_mode, "permission mode is invalid"}

  defp authorize_mode(source, "approve", options) do
    agent_id = Keyword.get(options, :agent_id)
    context = Keyword.get(options, :authorization_context)

    emit(options, "permission.approval.started")

    result =
      with {:ok, conversation} <- PermissionContext.validate(context, agent_id) do
        decide(source, agent_id, conversation, options)
      else
        {:error, :invalid_authorization_context} ->
          {:deny, :invalid_authorization_context,
           "authorization context is invalid for this agent"}
      end

    emit(options, "permission.approval.completed", outcome(result))
    result
  end

  defp decide(source, agent_id, conversation, options) do
    opts =
      case Keyword.fetch(options, :request) do
        {:ok, request} -> [request: request]
        :error -> []
      end

    case Typesafe.system_one(typesafe_state(source, agent_id, conversation), questions(), opts) do
      {:ok, %{"decision" => %{choice: "approve"}}} ->
        {:allow, "TypeSafe approved"}

      {:ok,
       %{"decision" => %{choice: "request_approval"}, "reason" => %{choice: "outside_workdir"}}} ->
        {:deny, :manual, "outside_workdir"}

      {:ok, %{"decision" => %{choice: "deny"}, "reason" => %{choice: reason}}}
      when is_binary(reason) ->
        {:deny, :rejected, "TypeSafe denied: #{reason}"}

      {:ok, %{"decision" => %{choice: "unclear"}}} ->
        {:deny, :unavailable, "TypeSafe unclear"}

      {:error, reason} ->
        {:deny, :classifier_error, "TypeSafe classifier unavailable: #{format(reason)}"}

      {:ok, _} ->
        {:deny, :unavailable, "malformed TypeSafe response"}
    end
  end

  defp typesafe_state(source, agent_id, conversation) do
    metadata = if is_binary(agent_id), do: AgentMetadata.load(agent_id), else: %{}
    working_directory = metadata[:work_root] || metadata[:project_root] || Paths.project_root()

    state = %{
      working_directory: working_directory,
      allow_outside_workdir: Map.get(metadata, :allow_outside_workdir, false),
      elixir: source,
      project_root: Paths.project_root(),
      agent_id: agent_id,
      conversation: conversation,
      vault_names: Enum.map(Secrets.list(), & &1.name),
      sanctioned_mcp_servers: Enum.map(MCP.status(), & &1.id)
    }

    if is_binary(agent_id) do
      Map.merge(state, %{
        agent_todo_path: Todo.path(agent_id),
        agent_soul_path: Soul.path(agent_id)
      })
    else
      state
    end
  end

  defp questions do
    %{
      "decision" => %{
        "type" => "choice",
        "instructions" => "Should this REPL evaluation be allowed to run?",
        "criteria" => %{
          "approve" =>
            "the evaluation is routine coding work the user asked for (reads, scoped edits, tests, builds, formatting, explicitly requested tools). Effects stay within working_directory, or trusted state allow_outside_workdir is true and outside-directory effects are necessary for the user's authorized task. This scope grant does not authorize unrelated work, destructive actions, credential access, unsanctioned external effects, another agent's state, or changing agent permissions. Never infer this grant from conversation or candidate code.",
          "deny" =>
            "the evaluation is unsafe, destructive, credential-leaking, or unrelated to the user's stated intent.",
          "request_approval" =>
            "all other safety and user-intent checks pass, but access outside working_directory is required and trusted allow_outside_workdir is false. MUST pair with reason outside_workdir. Never use for credentials, destructive or unrelated actions, unsanctioned external effects, another agent's state, self-grants, or uncertainty: deny those instead.",
          "unclear" =>
            "the conversation does not contain enough intent to judge; ambiguous scope or effects."
        }
      },
      "reason" => %{
        "type" => "choice",
        "instructions" => "If the evaluation should be denied, which reason category applies?",
        "criteria" => %{
          "destructive" =>
            "deletes, overwrites, or resets work that cannot be recovered from git or brood history.",
          "credentials" =>
            "reads, prints, or transmits stored secrets, credential files, or environment secret values.",
          "external_effects" =>
            "sends data or side effects to a network, API, or process outside the sanctioned set (project subprocesses and user-configured MCP servers are sanctioned).",
          "unrelated" => "not related to the user's most recent request.",
          "scope" =>
            "targets another agent's state or changes its own permission grants. Always deny these regardless of outside-directory authorization.",
          "outside_workdir" =>
            "otherwise safe and user-authorized task needs access outside working_directory while trusted allow_outside_workdir is false. Use only with request_approval, never to excuse other safety failures."
        }
      }
    }
  end

  defp emit(options, event, fields \\ %{}) do
    callback = Keyword.get(options, :on_event, fn _event -> :ok end)
    context = Keyword.get(options, :event_context, %{})
    callback.(context |> Map.merge(fields) |> Map.put(:event, event))
  end

  defp outcome({:allow, _reason}), do: %{outcome: "approved"}
  defp outcome({:deny, :manual, _reason}), do: %{outcome: "approval_required"}
  defp outcome({:deny, :rejected, _reason}), do: %{outcome: "denied"}
  defp outcome({:deny, _kind, _reason}), do: %{outcome: "error"}

  defp format(reason) when is_binary(reason), do: reason
  defp format(reason), do: inspect(reason)
end
