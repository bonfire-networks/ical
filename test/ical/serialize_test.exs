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

    assert String.contains?(serialized, "X-1;P=1;P2=2:a\r\n")
    assert String.contains?(serialized, "X-2;P3=3;P4=4:b\r\n")
  end

  describe "RFC 5545 section 3.1 line endings" do
    # an event with a long multibyte description and an alarm, a todo and a time zone
    defp calendar_with_components do
      timezone = ICal.Test.Fixtures.timezone("America/New_York3")
      # without a duration, which `to_ics` does not yet write for a display alarm
      alarm = ICal.Test.Fixtures.alarm(:display)
      alarm = %{alarm | action: %{alarm.action | duration: nil}}

      %ICal{
        product_id: ICal.default_product_id(),
        # a list, as `to_ics` cannot yet serialize the map by id that a parsed calendar holds
        timezones: [timezone],
        events: [
          %ICal.Event{
            uid: "event",
            summary: "Event",
            dtstamp: ~U[2015-12-24 08:00:00Z],
            dtstart: ~U[2015-12-24 08:30:00Z],
            dtend: ~U[2015-12-24 08:45:00Z],
            description: "First line\n" <> String.duplicate("é€😀 ", 40),
            alarms: [alarm]
          }
        ],
        todos: [
          %ICal.Todo{
            uid: "todo",
            summary: "Todo",
            dtstamp: ~U[2015-12-24 08:00:00Z],
            due: ~U[2015-12-25 08:00:00Z],
            priority: 1,
            percent_completed: 50
          }
        ]
      }
    end

    defp assert_crlf_only(ics) do
      assert String.ends_with?(ics, "\r\n")
      refute ics |> String.replace("\r\n", "") |> String.contains?(["\n", "\r"])
    end

    test "every line of every component ends with CRLF and none with a bare LF" do
      calendar = calendar_with_components()

      calendar = %{
        calendar
        | method: "PUBLISH",
          journals: [%ICal.Journal{uid: "journal", dtstamp: ~U[2015-12-24 08:00:00Z]}],
          custom_properties: %{"X-CUSTOM" => %{params: %{}, value: "value"}}
      }

      calendar |> ICal.to_ics() |> IO.iodata_to_binary() |> assert_crlf_only()
    end

    test "a bare CR in a text value cannot break a line" do
      event = %ICal.Event{
        uid: "cr",
        dtstamp: ~U[2015-12-24 08:00:00Z],
        description: "one\rtwo\r\nthree"
      }

      %ICal{events: [event]} |> ICal.to_ics() |> IO.iodata_to_binary() |> assert_crlf_only()
    end

    test "a calendar with several components parses back to the same calendar" do
      calendar = calendar_with_components()

      [timezone] = calendar.timezones

      assert calendar |> ICal.to_ics() |> IO.iodata_to_binary() |> ICal.from_ics() ==
               %{calendar | timezones: %{timezone.id => timezone}}
    end
  end

  describe "RFC 5545 section 3.2 parameter values" do
    defp param_line(value) do
      Serialize.add_custom_properties([], %{"X-P" => %{params: %{"CN" => value}, value: "v"}})
      |> to_string()
    end

    test "a plain value stays unquoted" do
      assert param_line("Jane Doe") == "X-P;CN=Jane Doe:v\r\n"
    end

    test "a value with a comma, semicolon or colon is quoted, never backslash-escaped" do
      assert param_line("Doe, Jane") == "X-P;CN=\"Doe, Jane\":v\r\n"
      assert param_line("a;b") == "X-P;CN=\"a;b\":v\r\n"
      assert param_line("a:b") == "X-P;CN=\"a:b\":v\r\n"
    end

    test "a double quote is written as ^' (RFC 6868)" do
      assert param_line("Jane \"JD\" Doe") == "X-P;CN=Jane ^'JD^' Doe:v\r\n"
    end

    test "a line break is written as ^n and a caret as ^^ (RFC 6868)" do
      assert param_line("a\nb") == "X-P;CN=a^nb:v\r\n"
      assert param_line("a\r\nb") == "X-P;CN=a^nb:v\r\n"
      assert param_line("a^b") == "X-P;CN=a^^b:v\r\n"
    end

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

    test "all the encoded characters together" do
      assert param_line("^\"\r\n\r\n,^^") == "X-P;CN=\"^^^'^n^n,^^^^\":v\r\n"
    end
  end

  describe "RFC 6868 decoding and round trips" do
    @values [
      "plain",
      "a^b",
      "a^^b",
      "^n",
      "^'",
      "trailing^",
      "Jane \"JD\" Doe",
      "\"quoted\"",
      "two\nlines",
      "Doe, \"JD\"; a:b ^ \n é€😀"
    ]

    defp round_trip_event(value) do
      %ICal{
        events: [
          %ICal.Event{
            uid: "p",
            dtstamp: ~U[2015-12-24 08:00:00Z],
            dtstart: ~U[2015-12-24 08:30:00Z],
            custom_properties: %{"X-P" => %{params: %{"CN" => value}, value: "v"}},
            attendees: [%ICal.Attendee{name: "mailto:jd@example.com", cname: value}]
          }
        ]
      }
    end

    defp encode(calendar), do: calendar |> ICal.to_ics() |> IO.iodata_to_binary()

    test "parameter values are decoded, quoted or not" do
      for input <- [~S|;CN=a^^b^'c^nd:VALUE|, ~S|;CN="a^^b^'c^nd":VALUE|] do
        assert ICal.Deserialize.params(input) == {"VALUE", %{"CN" => "a^b\"c\nd"}}
      end
    end

    test "each value of a quoted list is decoded" do
      assert ICal.Deserialize.params(~S|;MEMBER="a^^","^'b":VALUE|) ==
               {"VALUE", %{"MEMBER" => ["a^", "\"b"]}}
    end

    test "a caret that starts no RFC 6868 sequence is kept as it is" do
      assert ICal.Deserialize.params(~S|;CN=a^b^:VALUE|) == {"VALUE", %{"CN" => "a^b^"}}
    end

    test "a sequence split by line folding is decoded" do
      assert ICal.Deserialize.params(";CN=a^\r\n nb:VALUE") == {"VALUE", %{"CN" => "a\nb"}}
    end

    test "encode, decode, encode gives the same output, and the value is unchanged" do
      for value <- @values do
        first = encode(round_trip_event(value))
        %ICal{events: [event]} = read = ICal.from_ics(first)

        assert %{"X-P" => %{params: %{"CN" => ^value}}} = event.custom_properties
        assert [%ICal.Attendee{cname: ^value}] = event.attendees
        assert encode(read) == first
      end
    end

    test "decode, encode, decode gives the same value" do
      for encoded <- [
            ~S|a^^b|,
            ~S|a^^^^b|,
            ~S|^'x^'|,
            ~S|a^nb|,
            ~S|a^b|,
            ~S|"a, ^^ ^'b^'"|
          ] do
        input =
          "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:p\r\nDTSTAMP:20151224T080000Z\r\nX-P;CN=#{encoded}:v\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"

        %ICal{events: [first]} = read = ICal.from_ics(input)
        %ICal{events: [second]} = read |> encode() |> ICal.from_ics()

        assert %{"X-P" => %{params: %{"CN" => value}}} = first.custom_properties
        assert is_binary(value)
        assert second.custom_properties == first.custom_properties
      end
    end
  end
end
