defmodule TomlElixir.Parser.Table do
  @moduledoc false

  alias TomlElixir.Parser.ArrayTable

  defstruct data: %{}, kind: :implicit, nested?: false

  @type kind :: :implicit | :explicit | :dotted | :inline | :frozen
  @type t :: %__MODULE__{data: map, kind: kind, nested?: boolean}

  def new(kind \\ :implicit), do: %__MODULE__{kind: kind}
  def freeze(table), do: %{table | kind: :frozen}

  # Only child tables need unwrapping. Leaf maps can become the result unchanged.
  def put(table, key, value) do
    nested? = table.nested? or is_struct(value, __MODULE__) or is_struct(value, ArrayTable)
    %{table | data: Map.put(table.data, key, value), nested?: nested?}
  end

  @spec to_map(t) :: map
  def to_map(%__MODULE__{nested?: false, data: data}), do: data

  def to_map(%__MODULE__{data: data}) do
    # Keys are unchanged, so mapping values in place avoids rebuilding each map from a list.
    :maps.map(fn _key, value -> normalize_value(value) end, data)
  end

  defp normalize_value(%__MODULE__{} = table), do: to_map(table)

  defp normalize_value(%ArrayTable{} = array_table) do
    array_table
    |> ArrayTable.to_list()
    |> Enum.map(&normalize_value/1)
  end

  defp normalize_value(value), do: value
end
