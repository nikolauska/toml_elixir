defmodule TomlElixir.Parser.Strings do
  @moduledoc false

  alias TomlElixir.Parser.Error
  alias TomlElixir.Parser.State

  # The caller already matched the first quote. Only the next two bytes can
  # distinguish a multiline delimiter from an ordinary string.
  @spec parse(State.t(), State.pos(), ?" | ?', :key | :value) :: {State.pos(), binary}
  def parse(state, pos, quote, context) do
    multiline? = State.peek_byte(state, pos + 1) == quote and State.peek_byte(state, pos + 2) == quote

    if multiline? and context == :key do
      Error.raise("Multiline strings are not allowed in keys", pos)
    end

    start = if multiline?, do: trim_initial_newline(state, pos + 3), else: pos + 1
    content(state, start, quote, multiline?, [])
  end

  defp content(%State{input: input} = state, start, quote, multiline?, acc) do
    <<_::binary-size(^start), rest::binary>> = input
    pos = if quote == ?", do: scan_basic(rest, start, multiline?), else: scan_literal(rest, start, multiline?)
    char = State.peek_byte(state, pos)

    # A plain string needs just one slice. Only escapes and multiline strings
    # require an accumulator to join separate pieces.
    if char == quote and not multiline? and acc == [] do
      {pos + 1, input |> binary_part(start, pos - start) |> State.detach()}
    else
      acc = if start == pos, do: acc, else: [binary_part(input, start, pos - start) | acc]
      delimiter(char, state, pos, quote, multiline?, acc)
    end
  end

  defguardp is_control(char) when char <= 0x08 or char in 0x0A..0x1F

  # Matching four ordinary bytes per step reduces loop overhead on long strings.
  # Multiline LF and one or two embedded quotes need no transformation,
  # so keep them in the same source slice until an escape, CR or closing delimiter.
  defguardp plain_basic(char) when char >= 0x20 and char not in [?", ?\\, 0x7F]

  defp scan_basic(<<a, b, c, d, rest::binary>>, pos, multiline?)
       when plain_basic(a) and plain_basic(b) and plain_basic(c) and plain_basic(d),
       do: scan_basic(rest, pos + 4, multiline?)

  defp scan_basic(<<?", ?", ?", _::binary>>, pos, true), do: pos
  defp scan_basic(<<char, rest::binary>>, pos, true) when char in [?\n, ?"], do: scan_basic(rest, pos + 1, true)
  defp scan_basic(<<char, _::binary>>, pos, _) when is_control(char) or char in [?", ?\\, 0x7F], do: pos
  defp scan_basic(<<_, rest::binary>>, pos, multiline?), do: scan_basic(rest, pos + 1, multiline?)
  defp scan_basic("", pos, _), do: pos

  defguardp plain_literal(char) when char >= 0x20 and char not in [?', 0x7F]

  defp scan_literal(<<a, b, c, d, rest::binary>>, pos, multiline?)
       when plain_literal(a) and plain_literal(b) and plain_literal(c) and plain_literal(d),
       do: scan_literal(rest, pos + 4, multiline?)

  defp scan_literal(<<?', ?', ?', _::binary>>, pos, true), do: pos
  defp scan_literal(<<char, rest::binary>>, pos, true) when char in [?\n, ?'], do: scan_literal(rest, pos + 1, true)
  defp scan_literal(<<char, _::binary>>, pos, _) when is_control(char) or char in [?', 0x7F], do: pos
  defp scan_literal(<<_, rest::binary>>, pos, multiline?), do: scan_literal(rest, pos + 1, multiline?)
  defp scan_literal("", pos, _), do: pos

  defp delimiter(quote, _state, pos, quote, false, acc), do: {pos + 1, finish(acc)}

  defp delimiter(quote, state, pos, quote, true, acc) do
    close_multiline(pos, count_quote_run(state, pos + 3, quote, 3), <<quote>>, acc)
  end

  defp delimiter(?\\, state, pos, ?", multiline?, acc) do
    {segment, pos} = parse_basic_escape(state, pos + 1, multiline?)
    content(state, pos, ?", multiline?, [segment | acc])
  end

  defp delimiter(?\r, state, pos, quote, true, acc) do
    next = crlf_end(state, pos)
    content(state, next, quote, true, ["\n" | acc])
  end

  defp delimiter(nil, _, pos, ?", _, _), do: Error.raise("Unterminated string", pos)
  defp delimiter(nil, _, pos, ?', _, _), do: Error.raise("Unterminated literal string", pos)

  defp delimiter(char, _, pos, quote, _, _) when char in [?\r, ?\n] do
    if quote == ?", do: Error.raise("Newline in basic string", pos), else: Error.raise("Newline in literal string", pos)
  end

  defp delimiter(_, _, pos, ?', _, _), do: Error.raise("Control character in literal string", pos)
  defp delimiter(_, _, pos, ?", _, _), do: Error.raise("Control character in string", pos)

  # Up to two quotes directly before the closing delimiter belong to the content.
  defp close_multiline(pos, count, quote, acc) do
    to_consume = if count >= 6, do: 3, else: count
    extra = to_consume - 3
    acc = if extra > 0, do: [String.duplicate(quote, extra) | acc], else: acc
    {pos + to_consume, finish(acc)}
  end

  defp finish([]), do: ""
  defp finish([segment]), do: State.detach(segment)
  defp finish(acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp parse_basic_escape(%State{} = state, pos, multiline?) do
    case State.peek_byte(state, pos) do
      ?b ->
        {<<0x08>>, pos + 1}

      ?t ->
        {"\t", pos + 1}

      ?n ->
        {"\n", pos + 1}

      ?e ->
        if state.spec == :"1.1.0" do
          {<<0x1B>>, pos + 1}
        else
          Error.raise("Invalid escape sequence", pos - 1)
        end

      ?f ->
        {<<0x0C>>, pos + 1}

      ?r ->
        {"\r", pos + 1}

      ?\" ->
        {"\"", pos + 1}

      ?\\ ->
        {"\\", pos + 1}

      ?u ->
        parse_unicode_escape(state, pos + 1, 4)

      ?U ->
        parse_unicode_escape(state, pos + 1, 8)

      ?x ->
        if state.spec == :"1.1.0" do
          parse_unicode_escape(state, pos + 1, 2)
        else
          Error.raise("Invalid escape sequence", pos - 1)
        end

      nil ->
        Error.raise("Unterminated escape", pos)

      _ when multiline? ->
        parse_line_continuation(state, pos)

      _ ->
        Error.raise("Invalid escape sequence", pos - 1)
    end
  end

  defp parse_unicode_escape(%State{} = state, pos, digits) do
    codepoint = hex_value(state, pos, digits, 0)

    if invalid_codepoint?(codepoint) do
      Error.raise("Invalid Unicode codepoint", pos - 2)
    else
      {<<codepoint::utf8>>, pos + digits}
    end
  end

  defp hex_value(%State{}, _pos, 0, acc), do: acc

  defp hex_value(%State{} = state, pos, remaining, acc) do
    case State.peek_byte(state, pos) do
      nil -> Error.raise("Unexpected end of unicode escape", pos)
      digit when digit in ?0..?9 -> hex_value(state, pos + 1, remaining - 1, acc * 16 + digit - ?0)
      digit when digit in ?A..?F -> hex_value(state, pos + 1, remaining - 1, acc * 16 + digit - ?A + 10)
      digit when digit in ?a..?f -> hex_value(state, pos + 1, remaining - 1, acc * 16 + digit - ?a + 10)
      _ -> Error.raise("Invalid unicode escape", pos)
    end
  end

  defp parse_line_continuation(%State{} = state, start) do
    pos = skip_spaces_tabs(state, start)

    case State.peek_byte(state, pos) do
      ?\n ->
        {"", skip_all_whitespace(state, pos + 1)}

      ?\r ->
        {"", skip_all_whitespace(state, crlf_end(state, pos))}

      _ ->
        if pos > start do
          Error.raise("Invalid line continuation", pos)
        else
          Error.raise("Invalid escape sequence", start - 1)
        end
    end
  end

  defp skip_spaces_tabs(%State{} = state, pos) do
    case State.peek_byte(state, pos) do
      char when char in [?\s, ?\t] -> skip_spaces_tabs(state, pos + 1)
      _ -> pos
    end
  end

  defp skip_all_whitespace(%State{} = state, pos) do
    case State.peek_byte(state, pos) do
      char when char in [?\s, ?\t, ?\n] -> skip_all_whitespace(state, pos + 1)
      ?\r -> skip_all_whitespace(state, crlf_end(state, pos))
      _ -> pos
    end
  end

  defp trim_initial_newline(%State{} = state, pos) do
    case State.peek_byte(state, pos) do
      ?\n -> pos + 1
      ?\r -> crlf_end(state, pos)
      _ -> pos
    end
  end

  defp crlf_end(%State{} = state, pos) do
    if State.peek_prefix?(state, pos, "\r\n") do
      pos + 2
    else
      Error.raise("Bare carriage return", pos)
    end
  end

  defp invalid_codepoint?(codepoint) do
    codepoint > 0x10FFFF or (codepoint >= 0xD800 and codepoint <= 0xDFFF)
  end

  defp count_quote_run(%State{} = state, pos, quote_char, count) do
    if State.peek_byte(state, pos) == quote_char do
      count_quote_run(state, pos + 1, quote_char, count + 1)
    else
      count
    end
  end
end
