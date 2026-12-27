defmodule TomlElixir.Parser.TableTest do
  use ExUnit.Case, async: true

  alias TomlElixir.Parser.Builder

  test "finalizing a table of plain values reuses its map and arrays" do
    values = Enum.to_list(1..100)
    builder = Builder.put_value(Builder.new(), ["values"], values)
    result = Builder.to_map(builder)

    assert :erts_debug.same(result["values"], values)
    assert :erts_debug.same(result, builder.table.data)
  end
end
