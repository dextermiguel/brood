defmodule Brood.Server.Provider do
  @moduledoc false

  @callback complete(
              messages :: list(),
              repl :: pid() | nil,
              on_delta :: (String.t() -> any()),
              on_tool :: (map() -> any()),
              on_inbox :: (-> list()),
              opts :: keyword()
            ) :: {:ok, map()} | {:error, String.t()}
end
