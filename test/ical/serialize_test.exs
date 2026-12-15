defmodule ICal.SerializeTest do
  use ExUnit.Case

  alias ICal.Serialize

  test "Serializing parameters lists" do
    params = %{
      "X-1" => %{params: %{"P" => "1", "P2" => "2"}, value: "a"},
      "X-2" => %{params: %{"P3" => "3", "P4" => "4"}, value: "b"},
      "X-3" => "garbage"
    }

    serialized = Serialize.add_custom_properties([], params) |> to_string()

    assert String.contains?(serialized, "X-1;P=1;P2=2:a\n")
    assert String.contains?(serialized, "X-2;P3=3;P4=4:b\n")
  end

  describe "RFC 5545 section 3.1 line endings and folding" do
    defp calendar_with(description) do
      %ICal{
        events: [
          %ICal.Event{
            uid: "fold-test",
            summary: "Folding",
            dtstamp: ~U[2015-12-24 08:00:00Z],
            dtstart: ~U[2015-12-24 08:30:00Z],
            dtend: ~U[2015-12-24 08:45:00Z],
            description: description
          }
        ]
      }
    end

    defp serialize(calendar), do: calendar |> ICal.to_ics() |> IO.iodata_to_binary()

    defp physical_lines(ics), do: ics |> String.split("\r\n", trim: true)

    test "every line ends with CRLF and none with a bare LF" do
      ics = serialize(calendar_with("short\nwith a newline"))

      assert String.ends_with?(ics, "\r\n")
      refute ics |> String.replace("\r\n", "") |> String.contains?(["\n", "\r"])
    end

    test "a long line is folded into lines of at most 75 octets, continuations start with one space" do
      ics = serialize(calendar_with(String.duplicate("abcdefghij", 40)))
      lines = physical_lines(ics)

      assert Enum.all?(lines, &(byte_size(&1) <= 75))

      [first | continuations] =
        lines |> Enum.drop_while(&(not String.starts_with?(&1, "DESCRIPTION:"))) |> Enum.take(6)

      assert byte_size(first) == 75
      assert String.starts_with?(hd(continuations), " defghij")
      refute String.starts_with?(hd(continuations), "  ")
    end

    test "a multibyte character at the fold boundary is not split" do
      for filler <- 1..4, char <- ["é", "€", "😀"] do
        description = String.duplicate("a", filler) <> String.duplicate(char, 120)
        ics = serialize(calendar_with(description))

        assert String.valid?(ics)
        assert Enum.all?(physical_lines(ics), &(String.valid?(&1) and byte_size(&1) <= 75))
      end
    end

    test "folded output parses back to the same calendar" do
      for description <- [
            String.duplicate("abcdefghij", 40),
            String.duplicate("é€😀 ", 80),
            "First line\n" <> String.duplicate("word ", 60)
          ] do
        calendar = calendar_with(description)
        assert %ICal{events: events} = calendar |> serialize() |> ICal.from_ics()
        assert events == calendar.events
      end
    end

    test "a bare CR in a text value cannot break a line" do
      ics = serialize(calendar_with("one\rtwo\r\nthree"))

      refute ics |> String.replace("\r\n", "") |> String.contains?(["\n", "\r"])
      assert Enum.all?(physical_lines(ics), &(byte_size(&1) <= 75))
    end
  end

  describe "RFC 5545 section 3.2 parameter values" do
    defp param_line(value) do
      Serialize.add_custom_properties([], %{"X-P" => %{params: %{"CN" => value}, value: "v"}})
      |> to_string()
    end

    test "a plain value stays unquoted" do
      assert param_line("Jane Doe") == "X-P;CN=Jane Doe:v\n"
    end

    test "a value with a comma, semicolon or colon is quoted, never backslash-escaped" do
      assert param_line("Doe, Jane") == "X-P;CN=\"Doe, Jane\":v\n"
      assert param_line("a;b") == "X-P;CN=\"a;b\":v\n"
      assert param_line("a:b") == "X-P;CN=\"a:b\":v\n"
    end

    test "a double quote is written as ^' (RFC 6868)" do
      assert param_line("Jane \"JD\" Doe") == "X-P;CN=Jane ^'JD^' Doe:v\n"
    end

    test "a line break is written as ^n and a caret as ^^ (RFC 6868)" do
      assert param_line("a\nb") == "X-P;CN=a^nb:v\n"
      assert param_line("a\r\nb") == "X-P;CN=a^nb:v\n"
      assert param_line("a^b") == "X-P;CN=a^^b:v\n"
    end

    # the parser unquotes a quoted value but does not decode RFC 6868, so only a quoted value round-trips
    test "a value with a comma is read back as the original" do
      event = %ICal.Event{
        uid: "p",
        dtstamp: ~U[2015-12-24 08:00:00Z],
        dtstart: ~U[2015-12-24 08:30:00Z],
        custom_properties: %{"X-P" => %{params: %{"CN" => "Doe, Jane"}, value: "v"}}
      }

      read = %ICal{events: [event]} |> ICal.to_ics() |> IO.iodata_to_binary() |> ICal.from_ics()

      assert %{"X-P" => %{params: %{"CN" => "Doe, Jane"}, value: "v"}} =
               hd(read.events).custom_properties
    end

    test "the parameters of an attendee are encoded the same way" do
      attendee = %ICal.Attendee{name: "mailto:jd@example.com", cname: "Doe, \"JD\""}
      assert attendee |> ICal.Serialize.Attendee.property() |> to_string() =~ ~s|;CN="Doe, ^'JD^'"|
    end
  end
end
