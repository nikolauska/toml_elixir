defmodule TomlElixir.Parser.Document do
  @moduledoc false

  alias TomlElixir.Parser.Builder
  alias TomlElixir.Parser.Error
  alias TomlElixir.Parser.State
  alias TomlElixir.Parser.Strings
  alias TomlElixir.Parser.Table
  alias TomlElixir.Parser.Value

  @spec decode(binary, atom) :: map
  def decode(input, spec \\ :"1.1.0") do
    parse_document(State.new(input, spec), 0, Builder.new(), [], nil)
  end

  def decode_with_items(input, spec) do
    parse_document(State.new(input, spec), 0, Builder.new(), [], [])
  end

  # A nil accumulator keeps ordinary decoding free of source slices. Whole blank and
  # comment lines belong to trivia, while indentation belongs to the next statement.
  defp parse_document(state, pos, builder, table, items) do
    parse_lines(state, pos, pos, builder, table, items)
  end

  defp parse_lines(state, start, line, builder, table, items) do
    pos = skip_spaces(state, line)

    case State.peek_byte(state, pos) do
      ?# -> parse_lines(state, start, skip_comment(state, pos), builder, table, items)
      ?\n -> parse_lines(state, start, pos + 1, builder, table, items)
      ?\r -> parse_lines(state, start, crlf_end(state, pos), builder, table, items)
      nil when is_nil(items) -> Builder.to_map(builder, table)
      nil -> {Builder.to_map(builder, table), Enum.reverse(trivia(state, start, pos, items))}
      ?[ -> parse_header(state, pos, builder, table, line, trivia(state, start, line, items))
      _ -> parse_pair(state, pos, builder, table, line, trivia(state, start, line, items))
    end
  end

  defp trivia(_state, start, line, items) when is_nil(items) or start == line, do: items
  defp trivia(state, start, line, items), do: [{:trivia, slice(state, start, line)} | items]

  defp slice(state, start, stop), do: binary_part(state.input, start, stop - start)

  defp parse_header(state, start, builder, table, line, items) do
    {pos, type, path} = parse_table_header(state, start)

    {builder, table} =
      try do
        Builder.open(builder, table, type, path)
      rescue
        error in Error -> Error.reraise_at(error, start, __STACKTRACE__)
      end

    stop = consume_line_end(state, pos)
    items = if items, do: [{:header, type, path, slice(state, line, stop)} | items]
    parse_document(state, stop, builder, table, items)
  end

  defp parse_pair(state, start, builder, table, line, items) do
    {pos, key} = parse_key_part(state, start)
    pos = expect_char(state, pos, ?=)
    pos = skip_spaces(state, pos)
    value_start = pos
    {pos, value} = parse_value(state, pos)

    table =
      try do
        Builder.put_value(table, key, value)
      rescue
        error in Error -> Error.reraise_at(error, start, __STACKTRACE__)
      end

    stop = consume_line_end(state, pos)

    items =
      if items do
        raw = slice(state, value_start, pos)
        node = if :binary.first(raw) in [?[, ?{], do: {:collection, raw, state.spec}, else: {:raw, raw}
        [{:pair, List.wrap(key), slice(state, line, value_start), node, slice(state, pos, stop)} | items]
      end

    parse_document(state, stop, builder, table, items)
  end

  defp parse_table_header(%State{} = state, pos) do
    cond do
      State.peek_prefix?(state, pos, "[[") ->
        {pos, path} = parse_key(state, pos + 2)
        pos = expect_prefix(state, pos, "]]")
        {pos, :array_table, path}

      State.peek_prefix?(state, pos, "[") ->
        {pos, path} = parse_key(state, pos + 1)
        pos = expect_prefix(state, pos, "]")
        {pos, :table, path}

      true ->
        Error.raise("Invalid table header", pos)
    end
  end

  # `parse_key/2`, `skip_spaces/2`, `skip_comment/2`, and `scalar_end/2` are shared
  # with `TomlElixir.Document.Parser` so the lossless parser accepts exactly the same keys,
  # comments, and scalar spans as decoding.
  @doc false
  def parse_key(%State{} = state, pos) do
    {pos, key} = parse_key_part(state, skip_spaces(state, pos))
    {pos, List.wrap(key)}
  end

  # Most dotted keys have two or three segments. Keep their prefix in
  # arguments so only longer paths need a temporary reversed list.
  defp parse_key_tail(state, pos, part, first, second, rest) do
    pos = skip_spaces(state, pos)

    case State.peek_byte(state, pos) do
      ?. ->
        next = skip_spaces(state, pos + 1)

        cond do
          is_nil(first) -> parse_key_part(state, next, part, nil, [])
          is_nil(second) -> parse_key_part(state, next, first, part, [])
          true -> parse_key_part(state, next, first, second, [part | rest])
        end

      _ when is_nil(first) ->
        {pos, part}

      _ when is_nil(second) ->
        {pos, [first, part]}

      _ when rest == [] ->
        {pos, [first, second, part]}

      _ ->
        {pos, [first, second | :lists.reverse(rest, [part])]}
    end
  end

  defp parse_key_part(state, pos), do: parse_key_part(state, pos, nil, nil, [])

  defp parse_key_part(%State{input: input} = state, pos, first, second, rest) do
    case State.peek_byte(state, pos) do
      quote when quote in [?", ?'] ->
        {pos, value} = Strings.parse(state, pos, quote, :key)
        parse_key_tail(state, pos, value, first, second, rest)

      _ ->
        stop = bare_key_end(input, pos)

        if stop == pos do
          Error.raise("Invalid key", pos)
        end

        token = input |> :binary.part(pos, stop - pos) |> State.detach()
        parse_key_tail(state, stop, token, first, second, rest)
    end
  end

  @scalar_delimiters [?\s, ?\t, ?\n, ?\r, ?,, ?], ?}, ?#]

  defp parse_value(%State{} = state, pos) do
    case State.peek_byte(state, pos) do
      quote when quote in [?", ?'] ->
        Strings.parse(state, pos, quote, :value)

      ?[ ->
        parse_array(state, pos)

      ?{ ->
        parse_inline_table(state, pos)

      digit when digit in ?0..?9 ->
        decimal(state, pos, pos + 1, digit - ?0, 1)

      sign when sign in [?+, ?-] ->
        case State.peek_byte(state, pos + 1) do
          digit when digit in ?0..?9 -> decimal(state, pos, pos + 2, digit - ?0, if(sign == ?-, do: -1, else: 1))
          _ -> parse_scalar(state, pos, pos)
        end

      _ ->
        parse_scalar(state, pos, pos)
    end
  end

  # Simple integers need no token binary. Resume scanning at the first
  # non-digit for dates and floats, keeping the original start for errors.
  defp decimal(state, start, pos, value, sign) do
    case State.peek_byte(state, pos) do
      char when char in @scalar_delimiters or is_nil(char) ->
        {pos, value * sign}

      digit when digit in ?0..?9 and value != 0 and pos - start < 18 ->
        decimal(state, start, pos + 1, value * 10 + (digit - ?0), sign)

      _ ->
        parse_scalar(state, start, pos)
    end
  end

  defp parse_scalar(state, start, cursor) do
    pos = scalar_end(state, start, cursor)

    if pos == start do
      Error.raise("Invalid value", pos)
    end

    value =
      try do
        Value.parse_scalar(slice(state, start, pos), state.spec)
      rescue
        error in Error -> Error.reraise_at(error, start, __STACKTRACE__)
      end

    {pos, value}
  end

  @doc false
  def scalar_end(state, start), do: scalar_end(state, start, start)

  defp scalar_end(%State{input: input} = state, start, cursor) do
    pos = value_end(input, cursor)

    # A space only belongs to the token when it separates a date and a time.
    # Check offsets before slicing so a datetime needs just one binary.
    if pos - start == 10 and :binary.at(input, start + 4) == ?- and :binary.at(input, start + 7) == ?- and
         State.peek_byte(state, pos) == ?\s and State.peek_byte(state, pos + 1) in ?0..?9 and
         State.peek_byte(state, pos + 3) == ?: do
      stop = value_end(input, pos + 1)
      if stop >= pos + 6, do: stop, else: pos
    else
      pos
    end
  end

  # parse_value already matched the opening delimiter. Finish each collection
  # at the closing byte so whitespace and delimiters are only checked once.
  defp parse_array(state, pos) do
    pos = skip_array_ws(state, pos + 1)
    if State.peek_byte(state, pos) == ?], do: {pos + 1, []}, else: parse_array_values(state, pos, [])
  end

  defp parse_array_values(%State{} = state, pos, acc) do
    {pos, value} = parse_value(state, pos)
    # Array elements cannot be extended by later keys, so discard table metadata now.
    value = if is_struct(value, Table), do: Table.to_map(value), else: value
    pos = skip_array_ws(state, pos)

    case State.peek_byte(state, pos) do
      ?, ->
        pos = skip_array_ws(state, pos + 1)

        if State.peek_byte(state, pos) == ?] do
          {pos + 1, :lists.reverse(acc, [value])}
        else
          parse_array_values(state, pos, [value | acc])
        end

      ?] ->
        {pos + 1, :lists.reverse(acc, [value])}

      _ ->
        Error.raise("Expected ]", pos)
    end
  end

  defp parse_inline_table(%State{} = state, pos) do
    pos = skip_inline_ws(state, pos + 1)

    if State.peek_byte(state, pos) == ?} do
      {pos + 1, %Table{kind: :inline}}
    else
      parse_inline_table_pairs(state, pos, [])
    end
  end

  defp parse_inline_table_pairs(%State{} = state, start, table) do
    {pos, key} = parse_key_part(state, start)
    pos = skip_inline_ws(state, pos)
    pos = expect_char(state, pos, ?=)
    pos = skip_inline_ws(state, pos)
    {pos, value} = parse_value(state, pos)

    table =
      try do
        Builder.put_inline_value(table, key, value)
      rescue
        error in Error -> Error.reraise_at(error, start, __STACKTRACE__)
      end

    pos = skip_inline_ws(state, pos)

    case State.peek_byte(state, pos) do
      ?, ->
        pos = skip_inline_ws(state, pos + 1)

        if State.peek_byte(state, pos) == ?} do
          if state.spec == :"1.1.0" do
            {pos + 1, Builder.finish_inline(table)}
          else
            Error.raise("Trailing comma in inline table", pos)
          end
        else
          parse_inline_table_pairs(state, pos, table)
        end

      ?} ->
        {pos + 1, Builder.finish_inline(table)}

      _ ->
        Error.raise("Expected }", pos)
    end
  end

  @doc false
  def skip_spaces(%State{input: input}, pos), do: skip_space_index(input, pos)

  defp skip_space_index(input, pos) when pos < byte_size(input) do
    if :binary.at(input, pos) in [?\s, ?\t], do: skip_space_index(input, pos + 1), else: pos
  end

  defp skip_space_index(_input, pos), do: pos

  defp skip_array_ws(%State{} = state, pos) do
    pos = skip_spaces(state, pos)

    case State.peek_byte(state, pos) do
      ?\n -> skip_array_ws(state, pos + 1)
      ?\r -> skip_array_ws(state, crlf_end(state, pos))
      ?# -> skip_array_ws(state, skip_comment(state, pos))
      _ -> pos
    end
  end

  defp skip_inline_ws(%State{} = state, pos) do
    pos = skip_spaces(state, pos)

    case State.peek_byte(state, pos) do
      ?# when state.spec == :"1.1.0" -> skip_inline_ws(state, skip_comment(state, pos))
      ?\n when state.spec == :"1.1.0" -> skip_inline_ws(state, pos + 1)
      ?\r when state.spec == :"1.1.0" -> skip_inline_ws(state, crlf_end(state, pos))
      _ -> pos
    end
  end

  @doc false
  def skip_comment(%State{input: input} = state, pos) do
    pos = expect_char(state, pos, ?#)
    <<_::binary-size(^pos), rest::binary>> = input
    pos = comment_end(rest, pos)

    if State.peek_byte(state, pos) in [nil, ?\n, ?\r] do
      pos
    else
      Error.raise("Control character in comment", pos)
    end
  end

  # Input is already valid UTF-8, so only ASCII control bytes can end a comment; a byte
  # loop avoids running a regex over the remaining document for every comment.
  defp comment_end(<<char, rest::binary>>, pos) when char == ?\t or char in 0x20..0x7E or char >= 0x80,
    do: comment_end(rest, pos + 1)

  defp comment_end(_rest, pos), do: pos

  defp consume_line_end(%State{} = state, pos) do
    pos = skip_spaces(state, pos)

    pos =
      if State.peek_byte(state, pos) == ?# do
        skip_comment(state, pos)
      else
        pos
      end

    case State.peek_byte(state, pos) do
      nil -> pos
      ?\n -> pos + 1
      ?\r -> crlf_end(state, pos)
      _ -> Error.raise("Unexpected characters after statement", pos)
    end
  end

  defp expect_char(%State{} = state, pos, char) do
    if State.peek_byte(state, pos) == char do
      pos + 1
    else
      Error.raise("Expected #{<<char::utf8>>}", pos)
    end
  end

  defp expect_prefix(%State{} = state, pos, prefix) do
    if State.peek_prefix?(state, pos, prefix) do
      pos + byte_size(prefix)
    else
      Error.raise("Expected #{prefix}", pos)
    end
  end

  defp bare_key_end(input, pos) when pos < byte_size(input) do
    case :binary.at(input, pos) do
      char when char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char in [?_, ?-] -> bare_key_end(input, pos + 1)
      _ -> pos
    end
  end

  defp bare_key_end(_input, pos), do: pos

  defp value_end(input, pos) when pos < byte_size(input) do
    case :binary.at(input, pos) do
      char when char in @scalar_delimiters -> pos
      _ -> value_end(input, pos + 1)
    end
  end

  defp value_end(_input, pos), do: pos

  defp crlf_end(%State{} = state, pos) do
    if State.peek_prefix?(state, pos, "\r\n") do
      pos + 2
    else
      Error.raise("Bare carriage return", pos)
    end
  end
end
