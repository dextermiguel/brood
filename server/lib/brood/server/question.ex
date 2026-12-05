defmodule Brood.Server.Question do
  @moduledoc """
  Validation and rendering for `Brood.ask/2` clarifying questions.

  The schema mirrors Claude Code's AskUserQuestion tool: 1–4 questions per
  ask, each with 2–4 options (`label` + optional `description`), an optional
  short `header`, and a `multi_select` flag. "Recommended" is a labeling
  convention (first option, "(Recommended)" suffix), not a schema field.
  """

  @max_questions 4
  @max_options 4
  # A header is the question's title: the terminal panel shows it above the
  # question and the answer is reported back as "Header: label". 16 characters
  # could not hold an ordinary title like "Authentication strategy", so authors
  # pushed that context into the question text and every surface got denser.
  @max_header 48

  @doc """
  Normalizes and validates an ask payload.

  Accepts a single question map or a list of question maps with `:question`,
  `:options` (each `%{label: ..., description: ...}`), and optional
  `:header` / `:multi_select`. Returns `{:ok, %{questions: [...]}}` or
  `{:error, reason}`.
  """
  def normalize(questions) when is_list(questions) do
    cond do
      questions == [] ->
        {:error, "ask needs at least one question"}

      length(questions) > @max_questions ->
        {:error, "ask supports at most #{@max_questions} questions"}

      true ->
        questions
        |> Enum.reduce_while({:ok, []}, fn question, {:ok, acc} ->
          case normalize_question(question) do
            {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
            {:error, _} = error -> {:halt, error}
          end
        end)
        |> case do
          {:ok, normalized} -> {:ok, %{questions: Enum.reverse(normalized)}}
          {:error, _} = error -> error
        end
    end
  end

  def normalize(question) when is_map(question), do: normalize([question])
  def normalize(_other), do: {:error, "ask takes a question map or a list of question maps"}

  defp normalize_question(%{} = question) do
    text = field(question, :question)
    header = field(question, :header)
    options = field(question, :options) || []
    multi = field(question, :multi_select) == true

    cond do
      not is_binary(text) or String.trim(text) == "" ->
        {:error, "each question needs :question text"}

      not is_list(options) or length(options) < 2 or length(options) > @max_options ->
        {:error, "each question needs 2 to #{@max_options} options"}

      is_binary(header) and String.length(header) > @max_header ->
        {:error, "question headers must be at most #{@max_header} characters"}

      true ->
        options
        |> Enum.reduce_while({:ok, []}, fn option, {:ok, acc} ->
          case normalize_option(option) do
            {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
            {:error, _} = error -> {:halt, error}
          end
        end)
        |> case do
          {:ok, normalized} ->
            {:ok,
             %{
               question: String.trim(text),
               header: if(is_binary(header), do: String.trim(header), else: nil),
               options: Enum.reverse(normalized),
               multi_select: multi
             }}

          {:error, _} = error ->
            error
        end
    end
  end

  defp normalize_question(_other), do: {:error, "each question must be a map"}

  defp normalize_option(%{} = option) do
    label = field(option, :label)
    description = field(option, :description)

    if is_binary(label) and String.trim(label) != "" do
      {:ok,
       %{
         label: String.trim(label),
         description: if(is_binary(description), do: String.trim(description), else: nil)
       }}
    else
      {:error, "each option needs a :label"}
    end
  end

  defp normalize_option(_other), do: {:error, "each option must be a map"}

  @doc """
  Renders the questions as transcript prose. The rendered form is the durable
  assistant message: it survives restarts, replays into the model's context,
  and counts toward the terminal's unread marker.
  """
  def render(%{questions: questions}) do
    questions
    |> Enum.map(&render_question/1)
    |> Enum.join("\n\n")
  end

  defp render_question(question) do
    hint =
      if question.multi_select,
        do: "(pick any that apply, or reply in your own words)",
        else: "(pick one, or reply in your own words)"

    options =
      question.options
      |> Enum.with_index(1)
      |> Enum.map(fn {option, index} ->
        case option.description do
          nil -> "  #{index}. #{option.label}"
          description -> "  #{index}. #{option.label} — #{description}"
        end
      end)

    # The header is a title line above the question, matching the terminal
    # panel: every surface carries it, or the durable prose loses context the
    # picker showed.
    title = if question.header in [nil, ""], do: [], else: [question.header]

    Enum.join(title ++ ["❓ #{question.question}"] ++ options ++ [hint], "\n")
  end

  # Payloads cross the JSON boundary on replay, so metadata restored from disk
  # carries string keys while fresh casts carry atoms.
  defp field(map, key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  @doc "Restores a metadata-loaded payload (string keys) to the atom-keyed shape."
  def restore(%{} = payload) do
    questions = Map.get(payload, :questions) || Map.get(payload, "questions") || []

    case normalize(questions) do
      {:ok, normalized} -> normalized
      {:error, _} -> nil
    end
  end

  def restore(_other), do: nil
end
