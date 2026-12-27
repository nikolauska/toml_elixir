defmodule TomlElixir.Parser.Value do
  @moduledoc false

  alias TomlElixir.Parser.Error
  alias TomlElixir.Parser.Table

  @type toml_value :: map | list | Table.t()

  @spec parse_scalar(String.t(), atom) :: any
  def parse_scalar(token, spec \\ :"1.1.0") do
    cond do
      token == "true" -> true
      token == "false" -> false
      true -> parse_number_or_datetime(token, spec)
    end
  end

  defp parse_number_or_datetime(<<"0x", digits::binary>> = token, _spec), do: integer(token, digits, 16)
  defp parse_number_or_datetime(<<"0o", digits::binary>> = token, _spec), do: integer(token, digits, 8)
  defp parse_number_or_datetime(<<"0b", digits::binary>> = token, _spec), do: integer(token, digits, 2)

  defp parse_number_or_datetime(token, spec) do
    case decimal_kind(token) do
      :integer -> :erlang.binary_to_integer(token)
      :float -> float_value(token, token)
      :exponent -> exponent_value(token, token)
      {:separated, kind} -> separated_value(token, kind)
      :other -> datetime_or_special(token, spec)
    end
  end

  # Classify and validate the decimal in one pass so ordinary numbers can go
  # directly to the runtime without allocating cleaned copies or digit strings.
  defp decimal_kind(<<sign, rest::binary>>) when sign in [?+, ?-], do: unsigned_kind(rest)
  defp decimal_kind(token), do: unsigned_kind(token)

  defp unsigned_kind(<<?0, rest::binary>>), do: decimal_suffix(rest, :integer, false)
  defp unsigned_kind(<<digit, rest::binary>>) when digit in ?1..?9, do: digits(rest, :integer, false)
  defp unsigned_kind(_), do: :other

  defp digits(<<digit, rest::binary>>, kind, separated?) when digit in ?0..?9, do: digits(rest, kind, separated?)
  defp digits(<<?_, digit, rest::binary>>, kind, _) when digit in ?0..?9, do: digits(rest, kind, true)
  defp digits(rest, kind, separated?), do: decimal_suffix(rest, kind, separated?)

  defp decimal_suffix(<<?., digit, rest::binary>>, :integer, separated?) when digit in ?0..?9,
    do: digits(rest, :float, separated?)

  defp decimal_suffix(<<e, rest::binary>>, kind, separated?) when e in [?e, ?E] and kind in [:integer, :float] do
    # Erlang needs an explicit fraction before an exponent, even for forms like 1e3.
    result = if kind == :integer, do: :exponent, else: :fraction_exponent

    case rest do
      <<sign, digit, tail::binary>> when sign in [?+, ?-] and digit in ?0..?9 -> digits(tail, result, separated?)
      <<digit, tail::binary>> when digit in ?0..?9 -> digits(tail, result, separated?)
      _ -> :other
    end
  end

  defp decimal_suffix("", :fraction_exponent, separated?), do: decimal_suffix("", :float, separated?)
  defp decimal_suffix("", kind, true), do: {:separated, kind}
  defp decimal_suffix("", kind, false), do: kind
  defp decimal_suffix(_, _, _), do: :other

  defp separated_value(token, kind) do
    number = String.replace(token, "_", "")

    case kind do
      :integer -> :erlang.binary_to_integer(number)
      :float -> float_value(token, number)
      :exponent -> exponent_value(token, number)
    end
  end

  defp exponent_value(token, number), do: float_value(token, number |> :binary.split(["e", "E"]) |> Enum.join(".0e"))

  defp float_value(token, number) do
    :erlang.binary_to_float(number)
  rescue
    ArgumentError -> Error.raise("Invalid value #{token}")
  end

  defp integer(token, digits, base) do
    with {:ok, digits} when digits != "" <- integer_digits(digits),
         :ok <- validate_digits(digits, base) do
      :erlang.binary_to_integer(digits, base)
    else
      _ -> Error.raise("Invalid value #{token}")
    end
  end

  defp datetime_or_special(token, _spec) when token in ["inf", "+inf"], do: :infinity
  defp datetime_or_special("-inf", _spec), do: :neg_infinity
  defp datetime_or_special(token, _spec) when token in ["nan", "+nan", "-nan"], do: :nan

  defp datetime_or_special(token, spec) do
    case parse_datetime(token, spec) do
      {:ok, value} -> value
      :error -> Error.raise("Invalid value #{token}")
    end
  end

  defguardp is_digit_pair(a, b) when a in ?0..?9 and b in ?0..?9

  defp pair(a, b), do: (a - ?0) * 10 + (b - ?0)

  # Construct calendar values from the fields already matched by the TOML grammar.
  # The calendar constructors still validate dates and clock ranges.
  defp parse_datetime(<<y1, y2, y3, y4, ?-, m1, m2, ?-, d1, d2, rest::binary>>, spec)
       when is_digit_pair(y1, y2) and is_digit_pair(y3, y4) and is_digit_pair(m1, m2) and is_digit_pair(d1, d2) do
    year = pair(y1, y2) * 100 + pair(y3, y4)

    case Date.new(year, pair(m1, m2), pair(d1, d2)) do
      {:ok, date} -> date_suffix(rest, date, spec)
      _ -> :error
    end
  end

  defp parse_datetime(token, spec), do: parse_time(token, nil, spec)

  defp date_suffix("", date, _spec), do: {:ok, date}
  defp date_suffix(<<sep, time::binary>>, date, spec) when sep in [?T, ?t, ?\s], do: parse_time(time, date, spec)
  defp date_suffix(_, _, _), do: :error

  defp parse_time(<<h1, h2, ?:, m1, m2, ?:, s1, s2, rest::binary>>, date, spec)
       when is_digit_pair(h1, h2) and is_digit_pair(m1, m2) and is_digit_pair(s1, s2) do
    {fraction, offset} =
      case rest do
        <<?., digit, tail::binary>> when digit in ?0..?9 -> fraction(tail, digit - ?0, 1, spec)
        _ -> {{0, 0}, rest}
      end

    finish_time(Time.new(pair(h1, h2), pair(m1, m2), pair(s1, s2), fraction), date, offset)
  end

  defp parse_time(<<h1, h2, ?:, m1, m2, offset::binary>>, date, :"1.1.0")
       when is_digit_pair(h1, h2) and is_digit_pair(m1, m2) do
    finish_time(Time.new(pair(h1, h2), pair(m1, m2), 0), date, offset)
  end

  defp parse_time(_, _, _), do: :error

  # Elixir stores at most six fractional digits. Consume any remaining digits
  # without growing the integer, and preserve the existing TOML 1.0 padding.
  defp fraction(<<d, rest::binary>>, value, precision, spec) when d in ?0..?9 and precision < 6,
    do: fraction(rest, value * 10 + (d - ?0), precision + 1, spec)

  defp fraction(<<d, rest::binary>>, value, 6, spec) when d in ?0..?9, do: fraction(rest, value, 6, spec)

  defp fraction(offset, value, precision, spec) do
    micros = value * elem({1_000_000, 100_000, 10_000, 1000, 100, 10, 1}, precision)
    precision = if spec == :"1.0.0", do: max(3, precision), else: precision
    {{micros, precision}, offset}
  end

  defp finish_time({:ok, time}, nil, ""), do: {:ok, time}
  defp finish_time({:ok, _}, nil, _offset), do: :error
  defp finish_time({:ok, time}, date, ""), do: NaiveDateTime.new(date, time)
  defp finish_time({:ok, time}, date, zone) when zone in ["Z", "z"], do: DateTime.new(date, time, "Etc/UTC")

  defp finish_time({:ok, time}, date, <<sign, h1, h2, ?:, m1, m2>>)
       when sign in [?+, ?-] and is_digit_pair(h1, h2) and is_digit_pair(m1, m2) do
    hours = pair(h1, h2)
    minutes = pair(m1, m2)

    if hours < 24 and minutes < 60 do
      # The offset describes local time relative to UTC, so undo it for the result.
      seconds = (hours * 60 + minutes) * if(sign == ?+, do: -60, else: 60)
      {since_midnight, _} = Time.to_seconds_after_midnight(time)
      local = Date.to_gregorian_days(date) * 86_400 + since_midnight
      {:ok, DateTime.from_gregorian_seconds(local + seconds, time.microsecond)}
    else
      :error
    end
  end

  defp finish_time(_, _, _), do: :error

  defp integer_digits(digits) do
    case :binary.match(digits, "_") do
      :nomatch ->
        {:ok, digits}

      {index, _} ->
        if index == 0 or :binary.last(digits) == ?_ or String.contains?(digits, "__") do
          :error
        else
          {:ok, String.replace(digits, "_", "")}
        end
    end
  end

  defp validate_digits(<<digit, rest::binary>>, base) when digit in ?0..?9 and digit - ?0 < base,
    do: validate_digits(rest, base)

  defp validate_digits(<<digit, rest::binary>>, 16) when digit in ?a..?f or digit in ?A..?F, do: validate_digits(rest, 16)

  defp validate_digits("", _base), do: :ok
  defp validate_digits(_digits, _base), do: :error
end
