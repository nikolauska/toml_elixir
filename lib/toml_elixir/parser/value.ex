defmodule TomlElixir.Parser.Value do
  @moduledoc false

  alias TomlElixir.Parser.Error
  alias TomlElixir.Parser.Table

  @type toml_value :: map | list | Table.t()

  @spec parse_scalar(String.t(), atom) :: any
  def parse_scalar(token, spec \\ :"1.1.0") do
    # A colon or two date separators rule out numeric syntax. A single
    # minus could still belong to an exponent such as 1.2e-10.
    if (byte_size(token) >= 5 and :binary.at(token, 2) == ?:) or
         (byte_size(token) >= 10 and :binary.at(token, 4) == ?- and :binary.at(token, 7) == ?-) do
      datetime_or_special(token, spec)
    else
      parse_number_or_literal(token, spec)
    end
  end

  defp parse_number_or_literal(token, spec) do
    case scalar_kind(token) do
      boolean when is_boolean(boolean) -> boolean
      base when is_integer(base) -> prefixed_integer(token, base)
      :integer -> :erlang.binary_to_integer(token)
      :float -> float_value(token, token)
      :exponent -> exponent_value(token, token)
      {:separated, kind} -> separated_value(token, kind)
      :other -> datetime_or_special(token, spec)
    end
  end

  # Matching prefixes and decimal syntax together avoids starting a second
  # binary scan for every ordinary number. Only prefixed integers need a slice.
  defp scalar_kind("true"), do: true
  defp scalar_kind("false"), do: false
  defp scalar_kind(<<"0x", _::binary>>), do: 16
  defp scalar_kind(<<"0o", _::binary>>), do: 8
  defp scalar_kind(<<"0b", _::binary>>), do: 2
  defp scalar_kind(<<sign, rest::binary>>) when sign in [?+, ?-], do: unsigned_kind(rest)
  defp scalar_kind(token), do: unsigned_kind(token)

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

  # The runtime validates digits for the selected base. TOML additionally
  # forbids signs after the prefix and requires separators between digits.
  defp prefixed_integer(token, base) do
    digits = binary_part(token, 2, byte_size(token) - 2)

    with {:ok, digits} when digits != "" <- integer_digits(digits),
         false <- :binary.first(digits) in [?+, ?-] do
      :erlang.binary_to_integer(digits, base)
    else
      _ -> Error.raise("Invalid value #{token}")
    end
  rescue
    ArgumentError -> Error.raise("Invalid value #{token}")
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

  # Four digits already constrain the ISO year. Compare the day directly
  # with the calendar limit to avoid building a range for each date.
  defp parse_datetime(<<y1, y2, y3, y4, ?-, m1, m2, ?-, d1, d2, rest::binary>>, spec)
       when is_digit_pair(y1, y2) and is_digit_pair(y3, y4) and is_digit_pair(m1, m2) and is_digit_pair(d1, d2) do
    year = pair(y1, y2) * 100 + pair(y3, y4)

    month = pair(m1, m2)
    day = pair(d1, d2)

    if month in 1..12 and day >= 1 and day <= Calendar.ISO.days_in_month(year, month) do
      date_suffix(rest, year, month, day, spec)
    else
      :error
    end
  end

  defp parse_datetime(token, spec), do: parse_time(token, nil, spec)

  # Keep date fields together until the suffix determines the result type.
  # A datetime needs neither a temporary Date nor a temporary Time.
  defp date_suffix("", y, m, d, _spec), do: {:ok, %Date{year: y, month: m, day: d}}

  defp date_suffix(<<sep, time::binary>>, y, m, d, spec) when sep in [?T, ?t, ?\s], do: parse_time(time, {y, m, d}, spec)

  defp date_suffix(_, _, _, _, _), do: :error

  defp parse_time(<<h1, h2, ?:, m1, m2, ?:, s1, s2, rest::binary>>, date, spec)
       when is_digit_pair(h1, h2) and is_digit_pair(m1, m2) and is_digit_pair(s1, s2) do
    {fraction, offset} =
      case rest do
        <<?., digit, tail::binary>> when digit in ?0..?9 -> fraction(tail, digit - ?0, 1, spec)
        _ -> {{0, 0}, rest}
      end

    finish_time(date, offset, pair(h1, h2), pair(m1, m2), pair(s1, s2), fraction)
  end

  defp parse_time(<<h1, h2, ?:, m1, m2, offset::binary>>, date, :"1.1.0")
       when is_digit_pair(h1, h2) and is_digit_pair(m1, m2) do
    finish_time(date, offset, pair(h1, h2), pair(m1, m2), 0, {0, 0})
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

  defp finish_time(_, _, hour, minute, second, _) when hour >= 24 or minute >= 60 or second >= 60, do: :error

  defp finish_time(nil, "", hour, minute, second, fraction),
    do: {:ok, %Time{hour: hour, minute: minute, second: second, microsecond: fraction}}

  defp finish_time({y, m, d}, "", hour, minute, second, fraction) do
    {:ok, %NaiveDateTime{year: y, month: m, day: d, hour: hour, minute: minute, second: second, microsecond: fraction}}
  end

  defp finish_time({y, m, d}, zone, hour, minute, second, fraction) when zone in ["Z", "z"] do
    {:ok,
     %DateTime{
       year: y,
       month: m,
       day: d,
       hour: hour,
       minute: minute,
       second: second,
       microsecond: fraction,
       time_zone: "Etc/UTC",
       zone_abbr: "UTC",
       utc_offset: 0,
       std_offset: 0
     }}
  end

  defp finish_time({_, _, _} = date, <<sign, h1, h2, ?:, m1, m2>>, hour, minute, second, fraction)
       when sign in [?+, ?-] and is_digit_pair(h1, h2) and is_digit_pair(m1, m2) do
    hours = pair(h1, h2)
    minutes = pair(m1, m2)

    if hours < 24 and minutes < 60 do
      # The offset describes local time relative to UTC, so undo it for the result.
      seconds = (hours * 60 + minutes) * if(sign == ?+, do: -60, else: 60)
      local = :calendar.datetime_to_gregorian_seconds({date, {hour, minute, second}})
      {:ok, DateTime.from_gregorian_seconds(local + seconds, fraction)}
    else
      :error
    end
  end

  defp finish_time(_, _, _, _, _, _), do: :error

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
end
