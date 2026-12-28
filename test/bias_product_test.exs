defmodule Sidereon.GNSS.BiasProductTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Bias
  alias Sidereon.GNSS.Bias.Header
  alias Sidereon.GNSS.Bias.SinexHeader
  alias Sidereon.GNSS.Bias.SourceLine
  alias Sidereon.GNSS.IonosphereFree

  @fixtures Path.join(__DIR__, "fixtures/bias")
  @noon ~N[2026-06-10 12:00:00]
  @c 299_792_458.0
  @f1 1_575_420_000.0
  @f2 1_227_600_000.0

  defp row(kind, prn, station, obs1, obs2, unit, value, bounds \\ {"2026:152:00000", "2026:182:00000"}) do
    {from, until} = bounds
    svn = if prn == "G01", do: "G080", else: ""

    [
      " ",
      String.pad_trailing(kind, 5),
      String.pad_trailing(svn, 5),
      String.pad_trailing(prn, 4),
      String.pad_trailing(station, 10),
      String.pad_trailing(obs1, 5),
      String.pad_trailing(obs2, 5),
      from,
      " ",
      until,
      " ",
      String.pad_trailing(unit, 4),
      String.pad_leading(value, 21),
      String.pad_leading("0.0050", 12)
    ]
    |> IO.iodata_to_binary()
  end

  defp product(rows, description \\ []) do
    count = rows |> length() |> Integer.to_string() |> String.pad_leading(8, "0")

    lines =
      [
        "%=BIA 1.00 TST 2026:182:03600 DAT 2026:152:00000 2026:182:00000 A #{count}",
        "* a comment",
        "+FILE/REFERENCE",
        " DESCRIPTION        Made-up biases",
        " SOFTWARE           First",
        " SOFTWARE           Second",
        "-FILE/REFERENCE",
        "+BIAS/DESCRIPTION",
        " BIAS_MODE                               ABSOLUTE",
        " TIME_SYSTEM                             G"
      ] ++
        description ++
        [
          "-BIAS/DESCRIPTION",
          "+BIAS/SOLUTION",
          "*BIAS SVN_ PRN STATION__ OBS1 OBS2 BIAS_START____ BIAS_END______ UNIT __ESTIMATED_VALUE____ _STD_DEV___"
        ] ++ rows ++ ["-BIAS/SOLUTION", "%=ENDBIA"]

    Enum.join(lines, "\n") <> "\n"
  end

  defp read(rows, description \\ []) do
    {:ok, set} = rows |> product(description) |> Bias.parse_bias_sinex()
    set
  end

  defp satellite_rows do
    [
      row("OSB", "G01", "", "C1C", "", "ns", "-4.0000"),
      row("OSB", "G01", "", "C1W", "", "ns", "-5.1250"),
      row("OSB", "G01", "", "C2W", "", "ns", "-8.5000"),
      row("OSB", "G01", "", "L1C", "", "ns", "-0.7500"),
      row("OSB", "G01", "", "L2W", "", "cyc", "0.2500")
    ]
  end

  defp dcb do
    source = File.read!(Path.join(@fixtures, "made_up_p1c1_202606.dcb"))
    {:ok, set} = Bias.parse_code_dcb(source, pair: {"P1", "C1"}, year: 2026, month: 6)
    set
  end

  # The rows of the satellites alone: Bias-SINEX has no room for the names of the stations.
  defp satellite_dcb do
    lines = @fixtures |> Path.join("made_up_p1c1_202606.dcb") |> File.read!() |> String.split("\n")
    source = lines |> Enum.reject(&(&1 =~ ~r/^[A-Z]     \S/)) |> Enum.join("\n")
    {:ok, set} = Bias.parse_code_dcb(source, pair: {"P1", "C1"}, year: 2026, month: 6)
    set
  end

  describe "the header" do
    test "of a Bias-SINEX product gives the first line and the rows of both blocks" do
      set = read(satellite_rows(), [" SATELLITE_CLOCK_REFERENCE_OBSERVABLES G  C1W  C2W"])

      assert %Header{
               sinex: %SinexHeader{
                 version: "1.00",
                 file_agency: "TST",
                 creation_time: "2026:182:03600",
                 creation_epoch: ~N[2026-07-01 01:00:00],
                 data_agency: "DAT",
                 start: "2026:152:00000",
                 end: "2026:182:00000",
                 mode: "A",
                 estimate_count: "00000005",
                 estimate_count_value: 5
               },
               dcb_meta: nil
             } = header = Bias.header(set)

      assert %{keyword: "DESCRIPTION", value: "Made-up biases", line: 4} = hd(header.file_reference)
      assert Header.file_reference_values(header, "SOFTWARE") == ["First", "Second"]
      assert Header.description_values(header, "TIME_SYSTEM") == ["G"]
      assert Header.description_values(header, "OTHER") == []
      assert Bias.clock_reference(set) == %{"G" => {"C1W", "C2W"}}
    end

    test "of a CODE DCB product gives the pair and the month, which can be stated again" do
      set = dcb()
      header = Bias.header(set)
      assert header.sinex == nil
      assert header.dcb_meta == [pair: {"P1", "C1"}, year: 2026, month: 6, time_scale: "GPST"]
      assert Bias.clock_reference(set) == %{}
      assert {:ok, same} = Bias.set_dcb_meta(set, header.dcb_meta)
      assert Bias.write_code_dcb(same) == Bias.write_code_dcb(set)

      assert {:error, {:invalid_input, "dcb_meta", _}} =
               Bias.set_dcb_meta(set, Keyword.put(header.dcb_meta, :month, 5))
    end

    test "makes a Bias-SINEX product of a CODE DCB product, and the other way round" do
      set = satellite_dcb()
      assert {:error, {:missing_writer_metadata, "sinex header"}} = Bias.write_bias_sinex(set)

      assert {:ok, titled} =
               Bias.set_sinex_header(set,
                 file_agency: "TST",
                 data_agency: "DAT",
                 creation_time: ~N[2026-07-01 08:42:00],
                 start: ~N[2026-06-01 00:00:00],
                 end: ~N[2026-07-01 00:00:00]
               )

      assert Bias.header(set).sinex == nil
      assert %{creation_epoch: ~N[2026-07-01 08:42:00], mode: nil} = Bias.header(titled).sinex

      assert {:ok, "%=BIA 1.00 TST 2026:182:31320 DAT 2026:152:00000 2026:182:00000 R " <> _ = text} =
               Bias.write_bias_sinex(titled)

      assert {:ok, again} = Bias.parse_bias_sinex(text)
      assert length(Bias.records(again)) == length(Bias.records(set))
      lookup = &Bias.code_dsb(&1, "G05", "C1W", "C1C", @noon)
      assert {:ok, value, _} = lookup.(set)
      assert {:ok, ^value, _} = lookup.(again)

      assert {:error, {:missing_writer_metadata, "dcb_meta"}} = Bias.write_code_dcb(again)
      assert {:ok, stated} = Bias.set_dcb_meta(again, pair: {"P1", "C1"}, year: 2026, month: 6)
      assert {:ok, rewritten} = Bias.write_code_dcb(stated)
      assert {:ok, third} = Bias.parse_code_dcb(rewritten)
      assert {:ok, ^value, _} = lookup.(third)

      assert {:error, {:dcb_record_mismatch, 0, _}} =
               Bias.set_dcb_meta(again, pair: {"P1", "C1"}, year: 2026, month: 5)

      assert {:error, {:unsupported_time_system, "GPST"}} =
               Bias.set_dcb_meta(again, pair: {"P1", "C1"}, year: 2026, month: 6, time_scale: "UTC")
    end

    test "is refused where it cannot be written" do
      stated = [file_agency: "TST", data_agency: "DAT", creation_time: ~N[2026-07-01 00:00:00]]
      assert {:error, {:invalid_input, "sinex header", _}} = Bias.set_sinex_header(read(satellite_rows()), stated)

      set = dcb()
      assert {:error, {:invalid_input, _, _}} = Bias.set_sinex_header(set, Keyword.put(stated, :file_agency, "LONG"))

      for key <- [:file_agency, :data_agency, :creation_time] do
        assert Bias.set_sinex_header(set, Keyword.delete(stated, key)) == {:error, {:missing_field, key}}
      end

      half = ~N[2026-07-01 00:00:00.5]

      assert Bias.set_sinex_header(set, Keyword.put(stated, :creation_time, half)) ==
               {:error, {:invalid_option, :creation_time}}

      assert Bias.set_sinex_header(set, stated ++ [mode: "A"]) == {:error, {:invalid_option, :mode}}

      reversed = stated ++ [start: ~N[2026-07-01 00:00:00], end: ~N[2026-06-01 00:00:00]]
      assert Bias.set_sinex_header(set, reversed) == {:error, {:invalid_option, :end}}

      assert {:ok, titled} = Bias.set_sinex_header(set, stated)
      assert {:error, {:invalid_input, "station", _}} = Bias.write_bias_sinex(titled)

      assert Bias.set_dcb_meta(set, []) == {:error, {:missing_field, :pair}}
      assert Bias.set_dcb_meta(set, pair: {"P1", "C1"}, year: 2026) == {:error, {:missing_field, :month}}
    end
  end

  describe "a phase bias" do
    test "in nanoseconds becomes cycles with the carrier, one in cycles is returned as it is" do
      set = read(satellite_rows())

      assert {:ok, cycles, %{records: [3], overridden: []}} =
               Bias.phase_osb(set, "G01", "L1C", @noon, carrier_hz: @f1)

      assert_in_delta cycles, -0.75e-9 * @f1, 1.0e-12
      assert Bias.phase_osb(set, "G01", "L1C", @noon) == {:error, {:carrier_frequency_required, 3}}
      assert Bias.phase_osb(set, "G01", "L1C", @noon, carrier_hz: 0) == {:error, :invalid_carrier_frequency}
      assert {:ok, 0.25, %{records: [4]}} = Bias.phase_osb(set, "G01", "L2W", @noon)
      # A code bias is no phase bias.
      assert Bias.phase_osb(set, "G01", "C1C", @noon, carrier_hz: @f1) == {:error, :absent}
    end

    test "refuses another time scale and an option it does not know" do
      set = read(satellite_rows())

      assert Bias.phase_osb(set, "G01", "L2W", @noon, time_scale: :bdt) ==
               {:error, {:unsupported_scale, "GPST", "BDT"}}

      assert Bias.phase_osb(set, "G01", "L2W", @noon, time_scale: "XYZ") == {:error, {:invalid_option, :time_scale}}
      assert Bias.phase_osb(set, "G01", "L2W", @noon, carrier_hz: :nan) == {:error, {:invalid_option, :carrier_hz}}
      assert Bias.phase_osb(set, "G01", "L2W", @noon, carrier: @f1) == {:error, {:invalid_option, :carrier}}
      assert {:error, _} = Bias.phase_osb(set, "é1", "L2W", @noon)
    end
  end

  describe "the code bias of a receiver" do
    test "is looked up for a system or for a satellite" do
      set =
        read([
          row("OSB", "G", "ABCD", "C1C", "", "ns", "3.0000"),
          row("OSB", "G", "ABCD", "C2W", "", "ns", "1.0000"),
          row("OSB", "G01", "ABCD", "C1C", "", "ns", "7.0000"),
          row("DSB", "G01", "ABCD", "C1C", "C2W", "ns", "2.5000")
        ])

      assert {:ok, value, %{records: [0]}} = Bias.receiver_code_osb(set, "G", "ABCD", "C1C", @noon)
      assert_in_delta value, 3.0e-9, 1.0e-24
      assert Bias.receiver_code_osb(set, :gps, "abcd", "C1C", @noon) == {:ok, value, %{records: [0], overridden: []}}

      assert {:ok, value, %{records: [2]}} = Bias.receiver_code_osb(set, "G01", "ABCD", "C1C", @noon)
      assert_in_delta value, 7.0e-9, 1.0e-24
      assert Bias.receiver_code_osb(set, "G02", "ABCD", "C1C", @noon) == {:error, :absent}
      assert Bias.receiver_code_osb(set, "G", "WXYZ", "C1C", @noon) == {:error, :absent}

      assert {:ok, value, %{records: [3]}} = Bias.receiver_code_dsb(set, "G01", "ABCD", "C1C", "C2W", @noon)
      assert_in_delta value, 2.5e-9, 1.0e-24
      assert {:ok, reversed, _} = Bias.receiver_code_dsb(set, "G01", "ABCD", "C2W", "C1C", @noon)
      assert reversed == -value
    end

    test "of a CODE DCB product is that of the row of the station" do
      set = dcb()
      index = Enum.find_index(Bias.records(set), &(&1.target == "GPS:ALGO 40104M002"))
      index = index || Enum.find_index(Bias.records(set), &(&1.target =~ "ALGO" and &1.value < 0))

      assert {:ok, value, %{records: [^index]}} =
               Bias.receiver_code_dsb(set, "G", "ALGO 40104M002", "C1W", "C1C", @noon)

      assert_in_delta value, -0.771e-9, 1.0e-24
      assert {:ok, ^value, _} = Bias.receiver_code_dsb(set, "G", "ALGO", "C1W", "C1C", @noon)
    end

    test "refuses a system that does not exist and a stated scale of another product" do
      set = dcb()
      assert {:error, {:invalid_input, "signal", _}} = Bias.receiver_code_osb(set, :other, "ALGO", "C1C", @noon)
      assert {:error, _} = Bias.receiver_code_osb(set, "", "ALGO", "C1C", @noon)

      assert Bias.receiver_code_dsb(set, "G", "ALGO", "C1W", "C1C", @noon, time_scale: "UTC") ==
               {:error, {:unsupported_scale, "GPST", "UTC"}}
    end
  end

  describe "the bias of an ionosphere-free pseudorange" do
    test "is the combination of its biases minus that of the clock" do
      set = read(satellite_rows())
      {:ok, {alpha, beta}} = IonosphereFree.coefficients(@f1, @f2)
      # The second observable is in both pairs and cancels.
      expected = alpha * (-4.0e-9 - -5.125e-9) * @c

      assert {:ok, value, %{records: records}} =
               Bias.code_bias_model_m(set, "G01", {"C1C", "C2W"}, {@f1, @f2}, {"C1W", "C2W"}, @noon)

      assert_in_delta value, expected, 1.0e-12
      assert Enum.sort(records) == [0, 1, 2]
      assert beta < 0.0

      assert {:ok, +0.0, _} = Bias.code_bias_model_m(set, "G01", {"C1W", "C2W"}, {@f1, @f2}, {"C1W", "C2W"}, @noon)

      assert Bias.code_bias_model_m(set, "G02", {"C1C", "C2W"}, {@f1, @f2}, {"C1W", "C2W"}, @noon) ==
               {:error, :absent}
    end

    test "takes the channel for a GLONASS satellite alone" do
      set = read(satellite_rows())

      call =
        &Bias.code_bias_model_m(set, &1, {"C1C", "C2C"}, {1_602.0e6, 1_246.0e6}, {"C1P", "C2P"}, @noon, &2)

      assert call.("R01", []) == {:error, {:carrier_frequency_unknown, "C1P"}}
      assert call.("R01", glonass_channel: 1) == {:error, :absent}
      assert call.("G01", glonass_channel: 1) == {:error, {:invalid_option, :glonass_channel}}
      assert call.("R01", glonass_channel: 1_000) == {:error, {:invalid_option, :glonass_channel}}
    end
  end

  describe "the report" do
    test "names each skipped row with its reason and counts the lines" do
      broken = row("OSB", "G01", "", "C5Q", "", "ns", "abc")
      rows = satellite_rows() ++ [broken]
      assert {:ok, set, %{skipped_records: 1}} = rows |> product() |> Bias.parse_bias_sinex_lossy()

      assert %{skips: [%{at: %{line: line}, reason: reason}]} = Bias.diagnostics(set)
      assert is_binary(reason)
      assert [%SourceLine{number: ^line, text: ^broken, raw: ^broken, role: :skipped}] = Bias.skipped_lines(set)

      counts = Bias.line_counts(set)
      assert %{records: 5, skipped: 1, header_footer: 2, comments: 2, info_rows: 5, block_delimiters: 6} = counts
      assert counts.lines == counts |> Map.delete(:lines) |> Map.values() |> Enum.sum()

      lines = Bias.source_lines(set)
      assert length(lines) == counts.lines
      assert %SourceLine{number: 1, role: :header, terminator: :lf} = hd(lines)
      assert %SourceLine{role: {:file_reference, 0}} = Enum.at(lines, 3)
      assert %SourceLine{role: :footer} = List.last(lines)
      assert Enum.map_join(lines, &(&1.raw <> "\n")) == product(rows)
      assert for(%{role: {:record, index}} <- lines, do: index) == Enum.to_list(0..4)
    end

    test "keeps the bytes of a line that is not UTF-8 and the ending of each line" do
      source = satellite_rows() |> product() |> String.replace("a comment", <<"a ", 255>>)

      source =
        source
        |> String.replace("\n", "\r\n")
        |> binary_part(0, byte_size(source) + length(String.split(source, "\n")) - 3)

      assert {:ok, set} = Bias.parse_bias_sinex(source)
      lines = Bias.source_lines(set)
      assert %SourceLine{raw: <<"* a ", 255>>, terminator: :crlf} = line = Enum.at(lines, 1)
      assert String.valid?(line.text)
      assert List.last(lines).terminator == :none
    end
  end

  describe "a record" do
    test "states the epoch its value refers to and the epochs of the file" do
      set =
        read([
          row("OSB", "G01", "", "C1C", "", "ns", "1.0"),
          row("OSB", "G01", "", "C1W", "", "ns", "1.0", {"2026:152:00000", "0000:000:00000"}),
          row("OSB", "G01", "", "C2W", "", "ns", "1.0", {"0000:000:00000", "2026:182:00000"}),
          row("OSB", "G01", "", "C2L", "", "ns", "1.0", {"0000:000:00000", "0000:000:00000"})
        ])

      assert Enum.map(Bias.records(set), & &1.slope_reference) == [
               {:midpoint, "2026:152:00000", "2026:182:00000"},
               {:start, "2026:152:00000"},
               {:end, "2026:182:00000"},
               :undefined
             ]

      assert List.last(Bias.records(set)).epoch_text == {"0000:000:00000", "0000:000:00000"}
    end

    test "has epochs that can be read" do
      assert Bias.parse_epoch("2026:152:00000") == {:ok, ~N[2026-06-01 00:00:00]}
      assert Bias.parse_epoch("2026:365:86400") == {:ok, ~N[2027-01-01 00:00:00]}
      assert Bias.parse_epoch("0000:000:00000") == {:ok, nil}
      assert Bias.parse_epoch("2026:366:00000") == {:error, :invalid_epoch}
      assert {:error, _} = Bias.parse_epoch("2026-06-01")
    end
  end

  test "the coefficients of the ionosphere-free combination" do
    assert {:ok, {alpha, beta}} = IonosphereFree.coefficients(@f1, @f2)
    assert {:ok, ^alpha} = IonosphereFree.gamma(@f1, @f2)
    assert_in_delta alpha + beta, 1.0, 1.0e-15
    assert IonosphereFree.coefficients(@f1, @f1) == {:error, :equal_frequencies}
    assert IonosphereFree.coefficients(0, @f1) == {:error, :invalid_frequency}
    assert IonosphereFree.coefficients(@f1, -1.0) == {:error, :invalid_frequency}
    assert IonosphereFree.coefficients(Integer.pow(10, 400), @f1) == {:error, :invalid_frequency}
  end

  test "a time scale is an option of every lookup" do
    set = read(satellite_rows())
    assert Bias.code_osb(set, "G01", "C1C", @noon, "GPST") == {:error, {:invalid_option, :opts}}
    assert {:ok, _, _} = Bias.code_osb(set, "G01", "C1C", @noon, time_scale: "GPST")
    assert Bias.code_dsb(set, "G01", "C1C", "C1W", @noon, time_scale: "XYZ") == {:error, {:invalid_option, :time_scale}}
  end

  test "the system of the receivers of a CODE DCB file has to exist" do
    options = [pair: {"P1", "C1"}, year: 2026, month: 6]
    source = File.read!(Path.join(@fixtures, "made_up_p1c1_202606.dcb"))

    assert Bias.parse_code_dcb(source, options ++ [receiver_system: :other]) ==
             {:error, {:invalid_option, :receiver_system}}

    assert Bias.parse_code_dcb(source, options ++ [time_scale: "XYZ"]) == {:error, {:invalid_option, :time_scale}}
    assert {:ok, set} = Bias.parse_code_dcb(source, options ++ [receiver_system: :gps])
    assert Bias.header(set).dcb_meta[:receiver_system] == "G"
  end
end
