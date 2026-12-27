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

  # Datetime shapes are checked with binary patterns instead of regexes: this runs for
  # every date-like token, and regex execution dominated its cost.
  defp parse_datetime(<<date::binary-size(10), separator, rest::binary>>, spec) when separator in [?T, ?t, ?\s] do
    case split_time(rest, spec) do
      {:ok, time, ""} ->
        with :ok <- validate_date(date),
             {:ok, ndt} <- NaiveDateTime.from_iso8601(date <> "T" <> time) do
          {:ok, ndt}
        else
          _ -> :error
        end

      {:ok, time, offset} ->
        with {:ok, offset} <- normalize_offset(offset),
             :ok <- validate_date(date),
             {:ok, dt, _offset} <- DateTime.from_iso8601(date <> "T" <> time <> offset) do
          {:ok, dt}
        else
          _ -> :error
        end

      :error ->
        :error
    end
  end

  defp parse_datetime(<<_::binary-size(4), ?-, _::binary-size(5)>> = token, _spec) do
    case Date.from_iso8601(token) do
      {:ok, date} -> {:ok, date}
      _ -> :error
    end
  end

  defp parse_datetime(token, spec) do
    with {:ok, time, ""} <- split_time(token, spec),
         {:ok, t} <- Time.from_iso8601(time) do
      {:ok, t}
    else
      _ -> :error
    end
  end

  defguardp is_digit_pair(a, b) when a in ?0..?9 and b in ?0..?9

  # Keep the original time bytes when they are already ISO 8601. Only omitted
  # seconds and short TOML 1.0 fractions need a new representation.
  defp split_time(<<h1, h2, ?:, m1, m2, ?:, s1, s2, rest::binary>> = time, spec)
       when is_digit_pair(h1, h2) and is_digit_pair(m1, m2) and is_digit_pair(s1, s2) do
    case rest do
      "" ->
        {:ok, time, ""}

      <<?., digit, tail::binary>> when digit in ?0..?9 ->
        length = fraction_length(tail, 1)
        <<base::binary-size(9 + ^length), offset::binary>> = time

        if spec == :"1.0.0" and length < 3 do
          {:ok, base <> :binary.copy("0", 3 - length), offset}
        else
          {:ok, base, offset}
        end

      offset ->
        {:ok, binary_part(time, 0, 8), offset}
    end
  end

  defp split_time(<<h1, h2, ?:, m1, m2, offset::binary>>, :"1.1.0") when is_digit_pair(h1, h2) and is_digit_pair(m1, m2),
    do: {:ok, <<h1, h2, ?:, m1, m2, ?:, ?0, ?0>>, offset}

  defp split_time(_token, _spec), do: :error

  defp fraction_length(<<d, rest::binary>>, length) when d in ?0..?9, do: fraction_length(rest, length + 1)
  defp fraction_length(_rest, length), do: length

  defp normalize_offset("-00:00"), do: {:ok, "Z"}
  defp normalize_offset(offset) when offset in ["Z", "z"], do: {:ok, "Z"}

  defp normalize_offset(<<sign, h1, h2, ?:, m1, m2>> = offset)
       when sign in [?+, ?-] and is_digit_pair(h1, h2) and is_digit_pair(m1, m2) do
    {:ok, offset}
  end

  defp normalize_offset(_offset), do: :error

  defp validate_date(<<y1, y2, y3, y4, ?-, m1, m2, ?-, d1, d2>>)
       when is_digit_pair(y1, y2) and is_digit_pair(y3, y4) and is_digit_pair(m1, m2) and is_digit_pair(d1, d2) do
    year = (y1 - ?0) * 1000 + (y2 - ?0) * 100 + (y3 - ?0) * 10 + (y4 - ?0)

    if Calendar.ISO.valid_date?(year, (m1 - ?0) * 10 + (m2 - ?0), (d1 - ?0) * 10 + (d2 - ?0)), do: :ok, else: :error
  end

  defp validate_date(_date), do: :error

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
