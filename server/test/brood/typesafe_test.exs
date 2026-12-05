defmodule Brood.Server.TypesafeTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Typesafe

  setup do
    dir =
      Path.join(System.tmp_dir!(), "brood-typesafe-#{System.unique_integer([:positive])}")

    restore =
      Map.new(["BROOD_STATE_DIR", "TYPESAFE_API_KEY"], fn variable ->
        {variable, System.get_env(variable)}
      end)

    System.delete_env("TYPESAFE_API_KEY")
    File.mkdir_p!(dir)
    System.put_env("BROOD_STATE_DIR", dir)

    on_exit(fn ->
      Enum.each(restore, fn
        {variable, nil} -> System.delete_env(variable)
        {variable, value} -> System.put_env(variable, value)
      end)

      File.rm_rf(dir)
    end)

    :ok
  end

  test "system_one returns every Choice answer keyed by question id" do
    System.put_env("TYPESAFE_API_KEY", "ts-key")

    questions = %{
      "decision" => %{
        "type" => "choice",
        "instructions" => "Should this proceed?",
        "criteria" => %{"approve" => nil, "deny" => nil, "unclear" => nil}
      },
      "reason" => %{
        "type" => "choice",
        "instructions" => "Why deny?",
        "criteria" => %{"destructive" => nil, "credentials" => nil}
      }
    }

    request_fun = fn request ->
      send(self(), {:typesafe_request, request})

      {:ok,
       %{
         status: 200,
         body: %{
           "model" => "jev-latest",
           "answers" => %{
             "decision" => %{
               "type" => "choice",
               "choice" => "deny",
               "probabilities" => %{"approve" => 0.1, "deny" => 0.8, "unclear" => 0.1},
               "confidence" => 0.7
             },
             "reason" => %{
               "type" => "choice",
               "choice" => "credentials",
               "probabilities" => %{"destructive" => 0.05, "credentials" => 0.95},
               "confidence" => 0.9
             }
           }
         }
       }}
    end

    assert {:ok, answers} =
             Typesafe.system_one(%{"action" => "rm"}, questions, request: request_fun)

    assert answers["decision"].choice == "deny"
    assert answers["decision"].confidence == 0.7
    assert answers["decision"].probabilities["deny"] == 0.8
    assert answers["reason"].choice == "credentials"
    assert answers["reason"].probabilities["credentials"] == 0.95
    assert_received {:typesafe_request, request}
    assert request[:url] == "https://api.typesafe.ai/v1/systemone"
    assert {"authorization", "Bearer ts-key"} in request[:headers]
    assert request[:json][:questions] == questions
  end

  test "system_one returns an error when a requested id is missing" do
    System.put_env("TYPESAFE_API_KEY", "ts-key")

    questions = %{
      "decision" => %{
        "type" => "choice",
        "instructions" => "Should this proceed?",
        "criteria" => %{"approve" => nil, "deny" => nil}
      },
      "reason" => %{
        "type" => "choice",
        "instructions" => "Why deny?",
        "criteria" => %{"destructive" => nil}
      }
    }

    request_fun = fn _request ->
      {:ok,
       %{
         status: 200,
         body: %{
           "answers" => %{
             "decision" => %{
               "type" => "choice",
               "choice" => "deny",
               "confidence" => 0.9,
               "probabilities" => %{"deny" => 0.9}
             }
           }
         }
       }}
    end

    assert {:error, reason} =
             Typesafe.system_one(%{"action" => "rm"}, questions, request: request_fun)

    assert reason != nil
  end

  test "system_one returns an error when TypeSafe rejects the key" do
    System.put_env("TYPESAFE_API_KEY", "bad-key")

    request_fun = fn _request ->
      {:ok, %{status: 401, body: %{"error" => "unauthorized"}}}
    end

    assert {:error, reason} =
             Typesafe.system_one(%{"action" => "rm"}, choice_questions(), request: request_fun)

    assert reason != nil
  end

  test "system_one returns an error when no TypeSafe key is configured" do
    assert {:error, _reason} = Typesafe.system_one(%{"action" => "rm"}, choice_questions())
  end

  defp choice_questions do
    %{
      "decision" => %{
        "type" => "choice",
        "instructions" => "Should this proceed?",
        "criteria" => %{"approve" => nil, "deny" => nil}
      }
    }
  end
end
