defmodule Brood.Server.ToolDescriptionTest do
  use ExUnit.Case, async: true

  alias Brood.Server.ToolDescription

  test "extracts model-authored descriptions from partial streamed JSON" do
    assert ToolDescription.streaming(~S({"code":"File.read!","description":"Reading the repo)) ==
             "Reading the repo"

    assert ToolDescription.streaming(~S({"description":"Inspecting project files","code":"x"})) ==
             "Inspecting project files"
  end
end
