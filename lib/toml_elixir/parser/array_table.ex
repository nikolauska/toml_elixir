defmodule TomlElixir.Parser.ArrayTable do
  @moduledoc false

  defstruct items: []

  @type t :: %__MODULE__{items: list}

  def new, do: %__MODULE__{items: []}
end
