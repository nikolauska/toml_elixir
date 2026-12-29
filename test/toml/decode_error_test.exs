defmodule TomlElixir.DecodeErrorTest do
  use ExUnit.Case, async: true

  alias TomlElixir.Parser.Error
  alias TomlElixir.Parser.Value

  test "integer parsing respects token boundaries and falls back for other scalar syntax" do
    for token <- ["0", "-0", "+42", "-12345", "123456789012345678901", "0xFF", "1_000", "1e2", "1.5", "2024-02-29"] do
      assert TomlElixir.decode!("x=[#{token},9]") == %{"x" => [Value.parse_scalar(token), 9]}
    end
  end

  defp location(toml) do
    assert {:error, %Error{} = error} = TomlElixir.decode(toml)
    {error.reason, error.line, error.column, error.offset}
  end

  test "datetime construction preserves fractional precision and validates clock fields" do
    assert TomlElixir.decode!("x = 2024-02-29t23:59:59.10z") == %{"x" => ~U[2024-02-29 23:59:59.10Z]}
    assert TomlElixir.decode!("x = 2024-02-29T23:59:59.10") == %{"x" => ~N[2024-02-29 23:59:59.10]}

    for time <- ["24:00:00", "12:60:00", "12:00:60"], zone <- ["", "Z", "-01:30"] do
      token = "2024-02-29T" <> time <> zone
      assert location("x = " <> token) == {"Invalid value " <> token, 1, 5, 4}
    end
  end

  test "a minus in an exponent is not a date separator" do
    assert TomlElixir.decode!("x = 1.2e-00010") == %{"x" => 1.2e-10}
  end

  test "fixed literals must end at a scalar boundary" do
    for literal <- ~w(true false inf +inf -inf nan +nan -nan) do
      assert TomlElixir.decode!("x = " <> literal <> "#end") == %{"x" => Value.parse_scalar(literal)}
      token = literal <> "0"
      assert location("x = [" <> token <> "]") == {"Invalid value " <> token, 1, 6, 5}
    end
  end

  test "date validation handles leap centuries and rejects out-of-range fields" do
    for date <- ["0000-02-29", "2000-02-29", "9999-12-31"] do
      assert TomlElixir.decode!("x = " <> date) == %{"x" => Date.from_iso8601!(date)}
    end

    for date <- ["1900-02-29", "2000-00-01", "2000-13-01", "2000-01-00", "2000-04-31"] do
      assert location("x = " <> date) == {"Invalid value " <> date, 1, 5, 4}
    end
  end

  test "collection errors point at the first unexpected byte after an element" do
    assert location("x = [1  2]") == {"Expected ]", 1, 9, 8}
    assert location("x = {a = 1  b = 2}") == {"Expected }", 1, 13, 12}
  end

  test "multiline strings preserve line feeds and quotes across normalized segments" do
    for quote <- ["\"", "'"] do
      delimiter = String.duplicate(quote, 3)
      pair = quote <> quote
      content = "one\n\ntwo" <> pair <> "three\r\nfour\n" <> quote <> "five" <> pair
      source = "x = " <> delimiter <> "\n" <> content <> delimiter
      assert TomlElixir.decode!(source) == %{"x" => String.replace(content, "\r\n", "\n")}
    end
  end

  test "distinguishes control characters in basic and literal strings" do
    assert location("a = \"x\0\"") == {"Control character in string", 1, 7, 6}
    assert location("a = 'x\0'") == {"Control character in literal string", 1, 7, 6}
  end

  test "reports the position of an invalid scalar" do
    assert location("a = 1\nb = nope") == {"Invalid value nope", 2, 5, 10}
  end

  test "reports the entire malformed number at its first byte" do
    for token <- ["0_1", "1._2", "1.2_e3", "1e+_2", "1e2e3", "1e400", "+0x1", "0b102"] do
      assert location("x = [0, #{token}]") == {"Invalid value #{token}", 1, 9, 8}
    end
  end

  test "rejects signs and misplaced separators after integer prefixes" do
    for prefix <- ["0b", "0o", "0x"], suffix <- ["", "+1", "-1", "_1", "1_", "1__0"] do
      token = prefix <> suffix
      assert location("x = #{token}") == {"Invalid value #{token}", 1, 5, 4}
    end
  end

  test "reports the missing segment after a dotted key" do
    assert location(~s(a . "b" .  = 1)) == {"Invalid key", 1, 12, 11}
  end

  test "includes a space-separated time in an invalid datetime but stops at a comment" do
    token = "2024-01-01 25:00:00"
    assert location("x = #{token}# comment") == {"Invalid value #{token}", 1, 5, 4}
  end

  test "reports the statement start for builder errors" do
    assert location("port = 1\nport = 2") == {"Duplicate key port", 2, 1, 9}
    assert location("a = 1\n[a]") == {"Table a conflicts with existing value", 2, 1, 6}
    assert location("t = {a = 1, a = 2}") == {"Duplicate key a", 1, 13, 12}
  end

  test "reports end of input for unterminated arrays" do
    assert location("a = [1,") == {"Invalid value", 1, 8, 7}
  end

  test "counts CRLF as one line break" do
    assert location("a = 1\r\nb = nope") == {"Invalid value nope", 2, 5, 11}
  end

  test "counts columns in codepoints and offsets in bytes" do
    assert location(~s(k = "äö\\q")) == {"Invalid escape sequence", 1, 8, 9}
  end

  test "includes a leading BOM in the offset but not in the column" do
    assert location(<<0xEF, 0xBB, 0xBF>> <> "a = nope") == {"Invalid value nope", 1, 5, 7}
  end

  test "reports the first invalid UTF-8 byte" do
    assert location(<<"a = 1\ns = \"ab", 0xFF, "\"">>) == {"Invalid UTF-8", 2, 8, 13}
  end

  test "includes the location in the message" do
    assert {:error, error} = TomlElixir.decode("a = 1\nb = nope")
    assert Exception.message(error) == "Invalid value nope at line 2, column 5"
    assert_raise Error, "Invalid value nope at line 2, column 5", fn -> TomlElixir.decode!("a = 1\nb = nope") end
  end

  test "keeps the plain reason for errors built without a location" do
    assert Exception.message(Error.exception("Invalid value")) == "Invalid value"
  end
end
