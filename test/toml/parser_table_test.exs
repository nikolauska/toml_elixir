defmodule TomlElixir.Parser.TableTest do
  use ExUnit.Case, async: true

  alias TomlElixir.Parser.Builder

  test "inline table duplicate errors point to the repeated key at any table size" do
    for size <- [1, 15, 16, 17, 100] do
      entries = Enum.map_join(1..size, ", ", &"k#{&1} = #{&1}")
      prefix = "x = { " <> entries <> ", "
      assert {:error, error} = TomlElixir.decode(prefix <> ~s("k1" = 0 }))
      assert error.reason == "Duplicate key k1"
      assert error.offset == byte_size(prefix)
    end
  end

  test "a dotted key still checks earlier inline entries" do
    assert {:error, %{reason: "Key a.b is not a table"}} = TomlElixir.decode("x = {a = 1, a.b = 2}")
    assert {:error, %{reason: "Cannot modify frozen table"}} = TomlElixir.decode("x = {a = {b = 1}, a.c = 2}")
  end

  test "builds a flat inline table without copying a growing map for every pair" do
    pairs = for i <- 1..8, do: {"k#{i}", i}

    pending =
      Enum.reduce(pairs, [], fn {key, value}, acc ->
        Builder.put_inline_value(acc, [key], value)
      end)

    assert is_list(pending)
    assert Builder.finish_inline(pending).data == Map.new(pairs)
  end

  test "finalizing a table of plain values reuses its map and arrays" do
    values = Enum.to_list(1..100)
    builder = Builder.put_value(Builder.new(), ["values"], values)
    result = Builder.to_map(builder)

    assert :erts_debug.same(result["values"], values)
    assert :erts_debug.same(result, builder.table.data)
  end
end
