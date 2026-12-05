defmodule Brood.Server.AttachmentReadTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{Attachments, Dispatch}

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
       )

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-attach-read-#{System.unique_integer([:positive])}")

    previous = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", state_dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      File.rm_rf(state_dir)
    end)

    %{state: state_dir}
  end

  test "attachment.read returns the stored bytes as base64 with the detected media type" do
    {:ok, stored} = Attachments.store(@png, "image/png", "read-agent")

    assert %{data: data, media_type: "image/png", bytes: bytes} =
             Dispatch.handle(%{
               "id" => "read-1",
               "method" => "attachment.read",
               "params" => %{"agent_id" => "read-agent", "sha256" => stored.sha256}
             })

    assert data == Base.encode64(@png)
    assert bytes == byte_size(@png)
    assert Base.decode64!(data) == @png
  end

  test "attachment.read returns an error for a nonexistent sha without leaking a path" do
    sha256 = :crypto.hash(:sha256, "missing") |> Base.encode16(case: :lower)

    assert %{error: error} =
             Dispatch.handle(%{
               "id" => "read-2",
               "method" => "attachment.read",
               "params" => %{"agent_id" => "read-agent", "sha256" => sha256}
             })

    assert is_binary(error)
    refute error =~ "/"
    refute error =~ "attachments"
    refute error =~ sha256
  end

  test "attachment.read rejects a path-traversal sha" do
    assert %{error: error} =
             Dispatch.handle(%{
               "id" => "read-3",
               "method" => "attachment.read",
               "params" => %{"agent_id" => "read-agent", "sha256" => "../whatever"}
             })

    assert is_binary(error)
    refute error =~ "/"
    refute error =~ "whatever"
    refute error =~ ".."
  end
end
