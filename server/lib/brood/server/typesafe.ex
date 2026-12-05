defmodule Brood.Server.Typesafe do
  @moduledoc false

  alias Brood.Server.Credentials

  @endpoint "https://api.typesafe.ai/v1/systemone"
  @model "jev-latest"

  def system_one(state, questions, opts \\ []) when is_map(questions) do
    with {:ok, key} <- api_key(),
         {:ok, body} <- post(state, questions, key, opts) do
      choice_answers(body, questions)
    end
  end

  defp api_key do
    case Credentials.resolve("typesafe") do
      {:ok, %{key: key}} when is_binary(key) and key != "" -> {:ok, key}
      {:error, reason} -> {:error, reason}
    end
  end

  defp post(state, questions, key, opts) do
    request = [
      url: @endpoint,
      headers: [
        {"authorization", "Bearer #{key}"},
        {"content-type", "application/json"}
      ],
      json: %{state: state, model: @model, questions: questions}
    ]

    result =
      case Keyword.get(opts, :request) do
        fun when is_function(fun, 1) -> fun.(request)
        _ -> Req.post(request)
      end

    case result do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        decode_body(body)

      {:ok, %{status: status, body: body}} ->
        {:error, http_error(status, body)}

      {:ok, %{status: status}} ->
        {:error, "HTTP #{status}"}

      {:error, %{reason: :timeout}} ->
        {:error, :timeout}

      {:error, :timeout} ->
        {:error, :timeout}

      {:error, reason} ->
        {:error, exception_message(reason)}
    end
  end

  defp choice_answers(body, questions) when is_map(body) and is_map(questions) do
    answers = body["answers"]

    if is_map(answers) do
      Enum.reduce_while(Map.keys(questions), {:ok, %{}}, fn id, {:ok, acc} ->
        case parse_choice(answers[id] || answers[to_string(id)]) do
          {:ok, answer} -> {:cont, {:ok, Map.put(acc, id, answer)}}
          :error -> {:halt, {:error, "malformed TypeSafe response"}}
        end
      end)
    else
      {:error, "malformed TypeSafe response"}
    end
  end

  defp choice_answers(_body, _questions), do: {:error, "malformed TypeSafe response"}

  defp parse_choice(%{
         "type" => "choice",
         "choice" => choice,
         "confidence" => confidence,
         "probabilities" => probabilities
       })
       when is_binary(choice) and is_number(confidence) and is_map(probabilities) do
    {:ok, %{choice: choice, confidence: confidence, probabilities: probabilities}}
  end

  defp parse_choice(_), do: :error

  defp decode_body(body) when is_map(body), do: {:ok, body}

  defp decode_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      {:ok, _} -> {:error, "JSON response was not an object"}
      {:error, _} -> {:error, "invalid JSON response"}
    end
  end

  defp decode_body(_), do: {:error, "unexpected response body"}

  defp http_error(status, body) when is_binary(body),
    do: "HTTP #{status}: #{String.slice(body, 0, 500)}"

  defp http_error(status, body), do: "HTTP #{status}: #{inspect(body, limit: 20)}"

  defp exception_message(%{message: message}) when is_binary(message), do: message
  defp exception_message(reason) when is_exception(reason), do: Exception.message(reason)
  defp exception_message(reason) when is_binary(reason), do: reason
  defp exception_message(reason) when is_atom(reason), do: reason
  defp exception_message(reason), do: inspect(reason)
end
