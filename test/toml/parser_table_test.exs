defmodule TomlElixir.Parser.TableTest do
  use ExUnit.Case, async: true

  alias TomlElixir.Parser.Builder

  test "dotted assignments preserve empty, quoted and long path segments in order" do
    for size <- 1..12 do
      keys = Enum.take(["", "a.b" | Enum.map(1..10, &"k#{&1}")], size)
      path = Enum.map_join(keys, " . ", &inspect/1)
      expected = Enum.reduce(Enum.reverse(keys), 1, fn key, value -> %{key => value} end)
      assert TomlElixir.decode!(path <> " = 1") == expected
      assert TomlElixir.decode!("x = {" <> path <> " = 1}") == %{"x" => expected}
    end
  end

  test "single keys and dotted paths use the same duplicate checks" do
    table = Builder.put_value([], "server", 1)

    assert_raise TomlElixir.Parser.Error, ~r/Duplicate key server/, fn ->
      Builder.put_value(table, ["server"], 2)
    end

    assert Builder.to_map(Builder.new(), table) == %{"server" => 1}
  end

  test "headers can extend a dotted path without redefining its tables" do
    source = "a.b.c = 1\n[a.b.child]\nx = 2\n[[a.b.items]]\ny = 3"
    assert TomlElixir.decode!(source) == %{"a" => %{"b" => %{"c" => 1, "child" => %{"x" => 2}, "items" => [%{"y" => 3}]}}}
    assert {:error, %{reason: "Table b already defined"}} = TomlElixir.decode("a.b.c = 1\n[a.b]")
  end

  test "a dotted path keeps its tail intact until a sibling needs the same table" do
    tail = String.split("http.limits.requests", ".")
    table = Builder.put_value([], ["server" | tail], 10)
    assert [{"server", {:path, :dotted, ^tail, 10}}] = table

    table = Builder.put_value(table, ["server", "http", "port"], 80)

    assert Builder.to_map(Builder.new(), table) ==
             %{"server" => %{"http" => %{"limits" => %{"requests" => 10}, "port" => 80}}}
  end

  test "an open header collects distinct keys before building the map" do
    {builder, table} = Builder.open(Builder.new(), [], :table, ["server"])

    table =
      table
      |> Builder.put_value(["name"], "test")
      |> Builder.put_value(["http", "port"], 80)

    assert is_list(table)
    assert Builder.to_map(builder, table) == %{"server" => %{"name" => "test", "http" => %{"port" => 80}}}
  end

  test "repeated paths and later headers see all earlier entries" do
    for size <- [1, 16, 31, 32, 33, 100] do
      entries = Enum.map_join(1..size, "", &"k#{&1} = #{&1}\n")
      source = "[a]\nb.x = 1\n" <> entries
      assert {:error, error} = TomlElixir.decode(source <> "k1 = 2")
      assert error.reason == "Duplicate key k1"
      assert error.offset == byte_size(source)
      data = TomlElixir.decode!(source <> "b.y = 2\n[a.c]\nz = 3")
      assert data["a"]["b"] == %{"x" => 1, "y" => 2}
      assert data["a"]["c"] == %{"z" => 3}
      assert map_size(data["a"]) == size + 2
    end
  end

  test "inline table duplicate errors point to the repeated key at any table size" do
    for size <- [1, 31, 32, 33, 100] do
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
    table = Enum.reduce(1..33, [], fn i, table -> Builder.put_value(table, ["k#{i}"], i) end)
    table = Builder.put_value(table, ["values"], values)
    result = Builder.to_map(Builder.new(), table)

    assert :erts_debug.same(result["values"], values)
    assert :erts_debug.same(result, table.data)
  end
end
