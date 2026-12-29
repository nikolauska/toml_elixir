defmodule TomlElixir.Parser.Table do
  @moduledoc false

  alias TomlElixir.Parser.ArrayTable

  defstruct data: %{}, kind: :implicit, nested?: false

  @type kind :: :implicit | :explicit | :dotted | :inline | :frozen
  @type t :: %__MODULE__{data: map, kind: kind, nested?: boolean}

  # A dotted key often defines the only value below its prefix. Keep the
  # original path until another key or header needs to extend that branch.
  def path([], value, _kind), do: value
  def path(keys, value, kind), do: {:path, kind, keys, value}

  def fetch(table, key) do
    case Map.fetch(table.data, key) do
      {:ok, {:path, kind, [first | rest], value}} ->
        {:ok, put(%__MODULE__{kind: kind}, first, path(rest, value, kind))}

      result ->
        result
    end
  end

  def nested?({:path, _, _, _}), do: true
  def nested?(%__MODULE__{}), do: true
  def nested?(%ArrayTable{}), do: true
  def nested?(_), do: false

  # Only child tables need unwrapping. Leaf maps can become the result unchanged.
  def put(table, key, value) do
    nested? = table.nested? or nested?(value)
    %{table | data: Map.put(table.data, key, value), nested?: nested?}
  end

  @spec to_map(t) :: map
  def to_map(%__MODULE__{nested?: false, data: data}), do: data

  def to_map(%__MODULE__{data: data}) do
    # Keys are unchanged, so mapping values in place avoids rebuilding each map from a list.
    :maps.map(fn _key, value -> normalize_value(value) end, data)
  end

  defp normalize_value({:path, _, keys, value}), do: nest(keys, normalize_value(value))
  defp normalize_value(%__MODULE__{} = table), do: to_map(table)

  defp normalize_value(%ArrayTable{items: items}) do
    # Entries are stored newest first, so prepending restores source order.
    Enum.reduce(items, [], fn table, acc -> [to_map(table) | acc] end)
  end

  defp normalize_value(value), do: value

  defp nest([], value), do: value
  defp nest([key | rest], value), do: %{key => nest(rest, value)}
end
