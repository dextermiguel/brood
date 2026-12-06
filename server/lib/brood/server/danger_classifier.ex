defmodule Brood.Server.DangerClassifier do
  @moduledoc false

  @safe_file_functions [
    :read,
    :read!,
    :exists?,
    :stat,
    :stat!,
    :ls,
    :ls!,
    :cwd!,
    :dir?,
    :regular?,
    :read_link,
    :read_link!
  ]

  @safe_modules MapSet.new([
                  Path,
                  Enum,
                  Map,
                  MapSet,
                  Keyword,
                  List,
                  String,
                  Integer,
                  Float,
                  Regex,
                  Jason,
                  DateTime,
                  Date,
                  Time,
                  NaiveDateTime,
                  URI,
                  Access,
                  Stream,
                  Range,
                  Tuple,
                  Bitwise
                ])

  @safe_brood MapSet.new([
                :whoami,
                :context,
                :bindings,
                :version,
                :grep,
                :read,
                :gather,
                :agents,
                :inbox,
                :templates,
                :template,
                :skills,
                :skill,
                :board,
                :board_card,
                :recall,
                :channels,
                :channel_status,
                :background_jobs,
                :repl_failures,
                :see,
                :search,
                :ask,
                :identify,
                :prune,
                :unprune
              ])

  @safe_io MapSet.new([:puts, :inspect, :iodata_to_binary])

  # 0-arity capture field access (`& &1.name`) is map/struct key read, not a
  # remote call. A short denylist keeps `& &1.halt()` / `& &1.stop()` from
  # skipping review when someone maps over module atoms.
  @unsafe_nullary MapSet.new([:halt, :stop, :exit])

  @review_locals MapSet.new([
                   :apply,
                   :spawn,
                   :spawn_link,
                   :spawn_monitor,
                   :send,
                   :exit,
                   :halt,
                   :def,
                   :defp,
                   :defmodule,
                   :defmacro,
                   :defmacrop,
                   :import,
                   :alias,
                   :require,
                   :use,
                   :quote,
                   :unquote,
                   :unquote_splicing,
                   :receive,
                   :throw
                 ])

  @secret_path ~r{(^|/)(\.env(?:\..+)?$|auth\.json$|mcp\.json$|secrets\.json$|credentials(?:\.json)?$|id_rsa$|id_ed25519$|id_ecdsa$|\.netrc$|\.npmrc$|\.pypirc$|\.aws/|\.ssh/)}i
  @blocked_modules [System, Code, Mix, Port, Node, :os, :rpc, :file, :erlang]
  @blocked_kernel_functions [:apply, :spawn, :spawn_link, :spawn_monitor, :send, :exit, :halt]
  @blocked_file_functions [
    :write,
    :write!,
    :rm,
    :rm!,
    :rm_rf,
    :rm_rf!,
    :mkdir,
    :mkdir!,
    :mkdir_p,
    :mkdir_p!,
    :cp,
    :cp!,
    :rename,
    :touch
  ]

  @type result :: %{decision: :allow | :deny, level: :low | :high, reason: String.t()}

  @hard_ban_patterns [
    {~r/secrets\.json/i, "the secret vault cannot be read or written from the REPL"},
    {~r/\bgit\s+stash\b/i, "git stash can hide shared work"},
    {~r/\bgit\s+(?:reset\s+--hard|clean(?:\s|$)|checkout\s+--)/i,
     "command can discard shared work"},
    {~r/\bgit\s+restore\b(?![^\n]*--staged\b)/i, "git restore can discard shared work"},
    {~r/\brm\b[^\n;|&]*\s-(?:[a-z]*r[a-z]*f|[a-z]*f[a-z]*r)[a-z]*(?:\s|$)/i,
     "recursive forced deletion is hard banned"},
    {~r/\brm\b[^\n;|&]*(?:\s-[a-z]*r[a-z]*|\s--recursive)\b[^\n;|&]*(?:\s-[a-z]*f[a-z]*|\s--force)\b/i,
     "recursive forced deletion is hard banned"},
    {~r/\brm\b[^\n;|&]*(?:\s-[a-z]*f[a-z]*|\s--force)\b[^\n;|&]*(?:\s-[a-z]*r[a-z]*|\s--recursive)\b/i,
     "recursive forced deletion is hard banned"},
    {~r/\bfind\b[^\n;|&]*\s-delete\b/i, "recursive deletion via find -delete is hard banned"},
    {~r/\b(?:pkill|killall)\b[^\n]*(?:brood|beam)/i, "cannot stop the Brood Agent runtime"},
    {~r/\bbrood\s+daemon\s+(?:stop|restart)\b/i,
     "cannot stop or restart the Brood Agent runtime"},
    {~r/\bSystem\.(?:halt|stop)\s*\(/, "cannot stop the Brood Agent runtime"},
    {~r/\b:init\.stop\s*\(/, "cannot stop the Brood Agent runtime"}
  ]

  @doc "Mode-independent deterministic guardrails against common destructive accidents (not a security sandbox)."
  def hard_ban(source) when is_binary(source) do
    case Enum.find(@hard_ban_patterns, fn {pattern, _reason} -> Regex.match?(pattern, source) end) do
      {_pattern, reason} -> {:deny, reason}
      nil -> :ok
    end
  end

  @doc """
  Whether a human approval or model classifier is warranted.

  Fail-closed: only a parseable expression whose every call is on the
  read/introspection allowlist can skip review. Unparseable source, dynamic
  dispatch, mutations, shell, network, and anything else require the session
  mode's gate. Hard bans still run first and still deny even when a review
  would have been skipped.
  """
  def review(source) when is_binary(source) do
    case Code.string_to_quoted(source) do
      {:ok, ast} ->
        {_ast, acc} = Macro.prewalk(ast, :skip, &inspect_review/2)

        case acc do
          :skip -> {:skip, "no review-worthy operation detected"}
          :required -> :required
        end

      {:error, _} ->
        :required
    end
  end

  def classify_elixir(source) when is_binary(source) do
    case Code.string_to_quoted(source) do
      {:ok, ast} ->
        {_ast, reasons} = Macro.prewalk(ast, [], &inspect_node/2)
        if reasons == [], do: allow(), else: deny(reasons |> Enum.uniq() |> Enum.join("; "))

      {:error, _} ->
        deny("source could not be parsed safely")
    end
  end

  defp inspect_review(node, :required), do: {node, :required}

  defp inspect_review({:/, _, [{{:., _, [module, function]}, _, _}, arity]} = node, :skip)
       when is_integer(arity) do
    if allowed_remote?(module, function, arity, []), do: {node, :skip}, else: {node, :required}
  end

  defp inspect_review({{:., _, [module, function]}, _, args} = node, :skip) when is_list(args) do
    if allowed_remote?(module, function, length(args), args),
      do: {node, :skip},
      else: {node, :required}
  end

  defp inspect_review({{:., _, [_target, _function]}, _, _args} = node, :skip),
    do: {node, :required}

  defp inspect_review({function, _, args} = node, :skip)
       when is_atom(function) and is_list(args) do
    if MapSet.member?(@review_locals, function), do: {node, :required}, else: {node, :skip}
  end

  defp inspect_review(node, acc), do: {node, acc}

  defp allowed_remote?({:&, _, [n]}, function, 0, _args)
       when is_integer(n) and is_atom(function) do
    not MapSet.member?(@unsafe_nullary, function)
  end

  defp allowed_remote?({:__aliases__, _, parts}, function, arity, args) when is_list(parts) do
    try do
      allowed_remote?(Module.concat(parts), function, arity, args)
    rescue
      ArgumentError -> false
    end
  end

  defp allowed_remote?(module, function, arity, args)
       when is_atom(module) and is_atom(function) do
    cond do
      module == File and function in @safe_file_functions -> not secret_literal?(args)
      MapSet.member?(@safe_modules, module) -> true
      module == IO -> MapSet.member?(@safe_io, function)
      module == Kernel -> not MapSet.member?(@review_locals, function)
      module == Brood and function == :mcp -> arity == 0
      module == Brood and function == :see -> not secret_literal?(args)
      module == Brood -> MapSet.member?(@safe_brood, function)
      true -> false
    end
  end

  defp allowed_remote?(_module, _function, _arity, _args), do: false

  defp secret_literal?(args) do
    {_ast, found?} =
      Macro.prewalk(args, false, fn
        literal, false when is_binary(literal) -> {literal, secret_path?(literal)}
        node, acc -> {node, acc}
      end)

    found?
  end

  defp secret_path?(path) when is_binary(path), do: Regex.match?(@secret_path, path)

  defp inspect_node({{:., _, [module, function]}, _, _args} = node, reasons),
    do: {node, block_remote_call(module, function, reasons)}

  defp inspect_node({function, _, _args} = node, reasons) when is_atom(function) do
    reasons =
      if function in @blocked_kernel_functions or function in [:def, :defp, :defmodule] do
        ["calls #{function}, which can hide or create side effects" | reasons]
      else
        reasons
      end

    {node, reasons}
  end

  defp inspect_node(node, reasons), do: {node, reasons}

  defp block_remote_call({:__aliases__, _, parts}, function, reasons),
    do: block_remote_call(Module.concat(parts), function, reasons)

  defp block_remote_call(module, function, reasons) when module in @blocked_modules,
    do: [
      "calls #{inspect(module)}.#{function}, which is not allowed in restrictive mode" | reasons
    ]

  defp block_remote_call(File, function, reasons) when function in @blocked_file_functions,
    do: ["calls File.#{function}, which mutates the filesystem" | reasons]

  defp block_remote_call(File, function, reasons) when function in @safe_file_functions,
    do: reasons

  defp block_remote_call(Brood, :mcp, reasons),
    do: ["calls Brood.mcp, which requires a separate approval policy" | reasons]

  defp block_remote_call(module, _function, reasons) when not is_atom(module),
    do: ["uses dynamic module dispatch, which cannot be classified safely" | reasons]

  defp block_remote_call(_module, _function, reasons), do: reasons

  defp allow, do: %{decision: :allow, level: :low, reason: "no restricted operation detected"}
  defp deny(reason), do: %{decision: :deny, level: :high, reason: reason}
end
