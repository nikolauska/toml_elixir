defmodule TomlElixir.Parser.Builder do
  @moduledoc false

  alias TomlElixir.Parser.ArrayTable
  alias TomlElixir.Parser.Error
  alias TomlElixir.Parser.Table

  # `table` is the table addressed by the latest header, detached from `root`. Key/value
  # lines only touch it, so they avoid rewriting every map from the root on each insert;
  # `root` has a stale copy at `current` until `close/1` writes `table` back.
  defstruct root: nil, current: [], table: []

  @type open_table :: [{String.t(), term}] | Table.t()
  @type t :: %__MODULE__{root: Table.t() | nil, current: [String.t()], table: open_table}

  @spec new() :: t
  def new, do: %__MODULE__{}

  @spec define_table(t, [String.t()]) :: t
  def define_table(%__MODULE__{} = builder, path) do
    root = builder |> close() |> ensure_table(path)
    %{builder | root: root, current: path, table: open_table(root, path)}
  end

  @spec define_array_table(t, [String.t()]) :: t
  def define_array_table(%__MODULE__{} = builder, path) do
    root = builder |> close() |> ensure_array_table(path)
    %{builder | root: root, current: path, table: []}
  end

  # New tables usually contain distinct keys. Build their map once, falling
  # back to normal lookups on a repeated prefix or before list searches get costly.
  @pair_limit 32
  defp open_table(root, path) do
    case fetch_table(root, path) do
      %Table{data: data} when map_size(data) == 0 -> []
      table -> table
    end
  end

  defp materialize([], :explicit), do: %Table{kind: :explicit}
  defp materialize(%Table{kind: kind} = table, kind), do: table
  defp materialize(%Table{} = table, kind), do: %{table | kind: kind}

  defp materialize(pairs, kind) do
    nested? = Enum.any?(pairs, fn {_, value} -> is_struct(value, Table) end)
    %Table{kind: kind, data: :maps.from_list(pairs), nested?: nested?}
  end

  @spec put_value(t, [String.t()], any) :: t
  def put_value(%__MODULE__{} = builder, path, value) do
    # Header segments were validated when the header was defined, so only the dotted
    # key segments below the open table need checking.
    %{builder | table: put_value_in(builder.table, path, value, false)}
  end

  @spec put_inline_value(open_table, [String.t()], term) :: open_table
  def put_inline_value(table, path, value), do: put_value_in(table, path, value, true)

  @spec finish_inline(open_table) :: Table.t()
  def finish_inline(table), do: materialize(table, :frozen)

  @spec to_map(t) :: map
  def to_map(%__MODULE__{} = builder) do
    builder |> close() |> Table.to_map()
  end

  defp close(%__MODULE__{root: nil, table: table}), do: materialize(table, :explicit)

  defp close(%__MODULE__{root: root, current: path, table: table}),
    do: replace_table(root, path, materialize(table, :explicit))

  # Headers resolve through the most recent entry of an array of tables, matching
  # the navigation used by `ensure_table/2` and `ensure_array_table/3`.
  defp fetch_table(%Table{} = table, []), do: table

  defp fetch_table(%Table{data: data}, [key | tail]) do
    case Map.fetch!(data, key) do
      %Table{} = child -> fetch_table(child, tail)
      %ArrayTable{items: [last | _]} -> fetch_table(last, tail)
    end
  end

  defp replace_table(%Table{}, [], table), do: table

  defp replace_table(%Table{data: data} = parent, [key | tail], table) do
    child =
      case Map.fetch!(data, key) do
        %Table{} = child -> replace_table(child, tail, table)
        %ArrayTable{items: [last | rest]} -> %ArrayTable{items: [replace_table(last, tail, table) | rest]}
      end

    %{parent | data: Map.put(data, key, child)}
  end

  defp ensure_table(%Table{} = table, []), do: table

  defp ensure_table(%Table{} = table, [key]) do
    assert_mutable!(table, false)

    case Map.fetch(table.data, key) do
      :error ->
        new_table = %Table{kind: :explicit}
        Table.put(table, key, new_table)

      {:ok, %Table{} = existing} ->
        assert_not_inline!(existing)

        if existing.kind == :dotted do
          Error.raise("Table #{Enum.join([key], ".")} already defined")
        end

        if existing.kind == :explicit do
          Error.raise("Duplicate table #{Enum.join([key], ".")}")
        else
          updated = %{existing | kind: :explicit}
          Table.put(table, key, updated)
        end

      {:ok, %ArrayTable{}} ->
        Error.raise("Table #{Enum.join([key], ".")} already defined as array")

      {:ok, _value} ->
        Error.raise("Table #{Enum.join([key], ".")} conflicts with existing value")
    end
  end

  defp ensure_table(%Table{} = table, [key | tail]) do
    assert_mutable!(table, false)

    case Map.fetch(table.data, key) do
      :error ->
        child = %Table{}
        updated_child = ensure_table(child, tail)
        Table.put(table, key, updated_child)

      {:ok, %Table{} = existing} ->
        assert_not_inline!(existing)
        updated_child = ensure_table(existing, tail)
        Table.put(table, key, updated_child)

      {:ok, %ArrayTable{} = array_table} ->
        ensure_table_in_array(table, key, array_table, tail)

      {:ok, _value} ->
        Error.raise("Key #{Enum.join([key | tail], ".")} is not a table")
    end
  end

  defp ensure_table_in_array(%Table{} = table, key, %ArrayTable{items: items}, tail) do
    case items do
      [] ->
        Error.raise("Array of tables #{key} is empty")

      [%Table{} = last | rest] ->
        assert_not_inline!(last)
        updated_last = ensure_table(last, tail)
        updated_items = [updated_last | rest]
        Table.put(table, key, %ArrayTable{items: updated_items})
    end
  end

  defp ensure_array_table(table, keys, opts \\ [])
  defp ensure_array_table(%Table{} = table, [], _opts), do: table

  defp ensure_array_table(%Table{} = table, [key], _opts) do
    assert_mutable!(table, false)

    case Map.fetch(table.data, key) do
      :error ->
        new_table = %Table{kind: :explicit}
        Table.put(table, key, %ArrayTable{items: [new_table]})

      {:ok, %ArrayTable{items: items}} ->
        new_table = %Table{kind: :explicit}
        Table.put(table, key, %ArrayTable{items: [new_table | items]})

      {:ok, %Table{}} ->
        Error.raise("Table #{key} already defined")

      {:ok, _value} ->
        Error.raise("Table #{key} conflicts with existing value")
    end
  end

  defp ensure_array_table(%Table{} = table, [key | tail], opts) do
    assert_mutable!(table, false)

    case Map.fetch(table.data, key) do
      :error ->
        child = %Table{}
        updated_child = ensure_array_table(child, tail, opts)
        Table.put(table, key, updated_child)

      {:ok, %Table{} = existing} ->
        assert_not_inline!(existing)
        updated_child = ensure_array_table(existing, tail, opts)
        Table.put(table, key, updated_child)

      {:ok, %ArrayTable{items: items}} ->
        case items do
          [] ->
            Error.raise("Array of tables #{key} is empty")

          [%Table{} = last | rest] ->
            assert_not_inline!(last)
            updated_last = ensure_array_table(last, tail, opts)
            updated_items = [updated_last | rest]
            Table.put(table, key, %ArrayTable{items: updated_items})
        end

      {:ok, _value} ->
        Error.raise("Key #{Enum.join([key | tail], ".")} is not a table")
    end
  end

  defp put_value_in(pairs, [key | tail] = path, value, inline?) when is_list(pairs) do
    if length(pairs) < @pair_limit and not List.keymember?(pairs, key, 0) do
      child = if tail == [], do: value, else: dotted_value(tail, value, inline?)
      [{key, child} | pairs]
    else
      table = materialize(pairs, if(inline?, do: :inline, else: :explicit))
      put_value_in(table, path, value, inline?)
    end
  end

  defp put_value_in(%Table{} = table, [], _value, _allow_inline?) do
    table
  end

  defp put_value_in(%Table{} = table, [key], value, allow_inline?) do
    assert_mutable!(table, allow_inline?)

    if Map.has_key?(table.data, key) do
      Error.raise("Duplicate key #{key}")
    else
      Table.put(table, key, value)
    end
  end

  # Every segment handled here is a dotted key segment: callers start at the open header
  # table or at an inline table, never above it.
  defp put_value_in(%Table{} = table, [key | tail], value, allow_inline?) do
    assert_mutable!(table, allow_inline?)

    case Map.fetch(table.data, key) do
      :error ->
        Table.put(table, key, dotted_value(tail, value, allow_inline?))

      {:ok, %Table{} = existing} ->
        assert_mutable!(existing, allow_inline?)

        if not allow_inline? and existing.kind == :explicit do
          Error.raise("Table #{key} cannot be modified via dotted keys")
        end

        updated_child = put_value_in(existing, tail, value, allow_inline?)
        Table.put(table, key, updated_child)

      {:ok, %ArrayTable{}} ->
        Error.raise("Table #{key} already defined as array")

      {:ok, _value} ->
        Error.raise("Key #{Enum.join([key | tail], ".")} is not a table")
    end
  end

  defp dotted_value(path, value, inline?) do
    child = if inline?, do: %Table{kind: :inline}, else: %Table{kind: :dotted}
    put_value_in(child, path, value, inline?)
  end

  defp assert_mutable!(%Table{kind: :frozen}, _allow_inline) do
    Error.raise("Cannot modify frozen table")
  end

  defp assert_mutable!(%Table{kind: :inline}, false) do
    Error.raise("Inline table cannot be modified")
  end

  defp assert_mutable!(%Table{}, _allow_inline), do: :ok

  defp assert_not_inline!(%Table{kind: kind}) when kind in [:inline, :frozen] do
    Error.raise("Inline table cannot be re-opened")
  end

  defp assert_not_inline!(%Table{}), do: :ok
end
