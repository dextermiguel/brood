defmodule Brood.Extension do
  @moduledoc """
  Behaviour for Brood Agent userland Elixir extensions.

  Userland extensions live as `.ex` files in `$BROOD_STATE_DIR/extensions/`
  (harness-wide) or `<project_root>/.agents/extensions/` (project-local) and
  are compiled and loaded dynamically by `Brood.Server.Extensions`.

  An extension module must `use Brood.Extension` and implement `info/0`.
  """

  @type info_map :: %{
          required(:name) => String.t(),
          required(:description) => String.t(),
          optional(:exports) => [String.t()]
        }

  @callback info() :: info_map()
  @callback child_spec(term()) :: Supervisor.child_spec()
  @callback on_load() :: :ok | {:error, term()}
  @callback on_unload() :: :ok

  @optional_callbacks child_spec: 1, on_load: 0, on_unload: 0

  defmacro __using__(_opts) do
    quote do
      @behaviour Brood.Extension
    end
  end
end
