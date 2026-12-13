defmodule Brood.Server.Evaluator.Engine do
  @moduledoc """
  The eval worker: quote, evaluate, collect diagnostics, and merge an
  in-eval `Brood.eval_file/1` session back into the result.

  AgentRepl owns timeout, detach, checkpoint, and permission. This module
  does not.
  """

  @eval_file "brood_agent_repl"

  @doc """
  Evaluate `source` against `binding` and `env`.

  Returns `{:ok, value, binding, env, declarations, diagnostics}` or
  `{:error, kind, message, diagnostics, stacktrace}`, where `kind` is
  `:compile_error` or `:runtime_error`.
  """
  def run(source, binding, env, opts \\ []) when is_binary(source) and is_list(opts) do
    transform_ast = Keyword.get(opts, :transform_ast)

    {outcome, diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          quoted =
            case Keyword.get(opts, :quoted) do
              nil -> Code.string_to_quoted!(source, file: @eval_file)
              pre_quoted -> pre_quoted
            end

          eval_quoted =
            if is_function(transform_ast, 1), do: transform_ast.(quoted), else: quoted

          {value, next_binding, next_env} =
            Code.eval_quoted_with_env(eval_quoted, binding, env, file: @eval_file)

          {:ok, value, next_binding, next_env, environment_declarations(quoted)}
        rescue
          exception ->
            {:eval_raised, error_kind(exception), Exception.message(exception), __STACKTRACE__}
        end
      end)

    case outcome do
      {:ok, value, next_binding, next_env, declarations} ->
        {:ok, value, next_binding, next_env, declarations, diagnostics}

      {:eval_raised, kind, message, stacktrace} ->
        {:error, kind, message, diagnostics, stacktrace}
    end
  end

  defp error_kind(%CompileError{}), do: :compile_error
  defp error_kind(%SyntaxError{}), do: :compile_error
  defp error_kind(%TokenMissingError{}), do: :compile_error
  defp error_kind(_exception), do: :runtime_error

  # A successful Brood.eval_file evaluated the file inside the worker and
  # stashed the resulting session context; its bindings, environment, and
  # declarations persist exactly as if the script had been submitted fresh.
  # On shared names the evaluated file wins - eval_file is meant to be the
  # whole evaluation, not one branch of a larger expression.
  def merge_eval_file_session({:ok, value, binding, _env, declarations} = result) do
    case Process.get(:brood_repl_eval_file_session) do
      nil ->
        result

      %{binding: retried, env: retried_env, declarations: retried_declarations} ->
        {:ok, value, Keyword.merge(binding, retried), retried_env,
         declarations ++ retried_declarations}
    end
  end

  def environment_declarations({:__block__, _metadata, expressions}) do
    Enum.flat_map(expressions, &environment_declarations/1)
  end

  def environment_declarations({kind, _metadata, _arguments} = quoted)
      when kind in [:alias, :import, :require],
      do: [Macro.to_string(quoted)]

  def environment_declarations(_quoted), do: []
end
