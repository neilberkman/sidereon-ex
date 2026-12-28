defmodule Sidereon.GNSS.RINEX.NavFileTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Broadcast

  alias Sidereon.GNSS.Broadcast.{
    DetailedRecord,
    GlonassRecord,
    IonoCorrections,
    KlobucharAlphaBeta,
    ModernBroadcastRecord,
    NavDiagnostic,
    NavEpoch,
    SbasRecord
  }

  alias Sidereon.GNSS.RINEX.NavFile

  alias Sidereon.GNSS.RINEX.NavFile.{
    EarthOrientation,
    Entry,
    Header,
    IonoRow,
    IonosphereFrame,
    NavicNequick,
    SystemTimeOffset,
    TimeSystemCorrection,
    UndecodedBlock
  }

  alias Sidereon.GNSS.RINEX.Observations.LeapSeconds

  @fixtures Path.join(__DIR__, "fixtures")
  @v4 Path.join(@fixtures, "nav/KMS300DNK_R_20221591000_01H_MN.rnx")
  @v3 Path.join(@fixtures, "nav/BRDC00IGS_R_20240050000_01D_MN_G03_G04_G05.rnx")
  @modern Path.join(@fixtures, "rinex_nav_modern")
  @epoch %NavEpoch{year: 2022, month: 6, day: 8, hour: 10, minute: 0, second: 0.0}

  setup_all do
    {:ok, v4} = NavFile.load(@v4)
    %{v4: v4}
  end

  defp file(version \\ {4, 2}, header \\ []), do: %NavFile{header: struct!(%Header{version: version}, header)}

  defp add_all(file, items) do
    Enum.reduce(items, file, fn item, file ->
      {:ok, file} = NavFile.add_entry(file, item)
      file
    end)
  end

  defp written(items, version \\ {4, 2}) do
    {:ok, text} = version |> file() |> add_all(items) |> NavFile.encode()
    {:ok, back} = NavFile.parse(text)
    back
  end

  defp item(file, module), do: Enum.find(NavFile.items(file), &is_struct(&1, module))

  defp offset(fields \\ []) do
    struct!(
      %SystemTimeOffset{
        satellite_id: "G02",
        message_token: "LNAV",
        reference_epoch: @epoch,
        offset_code: "GPUT",
        transmission_time_sow: 295_200,
        a0_s: 1.0e-9
      },
      fields
    )
  end

  defp earth(fields \\ []) do
    struct!(
      %EarthOrientation{
        satellite_id: "G02",
        message_token: "CNVX",
        reference_epoch: @epoch,
        xp: {0.5, 0.25, nil},
        yp: {0.125, 0.0, nil},
        dut1: {-0.0625, 0.0, nil},
        transmission_time_sow: 295_200.0
      },
      fields
    )
  end

  defp ionosphere(fields) do
    struct!(
      %IonosphereFrame{
        satellite_id: "E01",
        message_token: "IFNV",
        transmission_epoch: @epoch,
        values: [28.25, 0.0078125, 0.015625]
      },
      fields
    )
  end

  describe "a whole file" do
    test "is written as it was read" do
      paths = [@v3, @v4] ++ Path.wildcard(Path.join(@modern, "*.rnx"))
      assert length(paths) == 5

      for path <- paths, line_end <- ["\n", "\r\n"] do
        text = path |> File.read!() |> String.replace("\r\n", "\n") |> String.replace("\n", line_end)
        {:ok, file} = NavFile.parse(text)
        assert file.crlf == (line_end == "\r\n")
        assert file.final_newline
        assert NavFile.encode(file) == {:ok, text}

        short = String.replace_suffix(text, line_end, "")
        {:ok, file} = NavFile.parse(short)
        refute file.final_newline
        assert NavFile.encode(file) == {:ok, short}
      end
    end

    test "has every line in its header or an entry", %{v4: v4} do
      lines = v4.header.text ++ Enum.flat_map(v4.entries, & &1.text)
      text = File.read!(@v4)
      assert lines == String.split(text, "\n", trim: true)

      starts =
        for {"> " <> _, number} <- text |> String.split("\n") |> Enum.with_index(1), do: number

      assert Enum.map(v4.entries, & &1.line) == starts
      assert NavFile.departures(v4) == []
      assert NavFile.undecoded(v4) == []
    end

    test "holds what the other readers return", %{v4: v4} do
      text = File.read!(@v4)
      {:ok, keplerian} = Broadcast.parse_rinex_nav_records(text)
      {:ok, glonass} = Broadcast.parse_rinex_glonass_records(text)
      {:ok, sbas} = Broadcast.parse_rinex_sbas_records(text)
      items = NavFile.items(v4)

      assert for(%DetailedRecord{} = record <- items, do: record) == keplerian
      assert for(%GlonassRecord{} = record <- items, do: record) == glonass
      assert for(%SbasRecord{} = record <- items, do: record) == sbas
      assert length(sbas) == 158

      assert [%SystemTimeOffset{}, %SystemTimeOffset{}, %SystemTimeOffset{}] = NavFile.system_time_offsets(v4)

      assert v4 |> NavFile.ionosphere_frames() |> Enum.map(&{&1.system, &1.message_token}) |> Enum.sort() ==
               [{"C", "D1D2"}, {"E", "IFNV"}, {"G", "LNAV"}]

      entry = Enum.find(v4.entries, &is_struct(&1.item, IonosphereFrame))
      assert entry.kind == :ionosphere and entry.system == entry.item.system
    end

    test "keeps a block that cannot be read", %{v4: v4} do
      line = hd(v4.entries).line

      text =
        @v4
        |> File.read!()
        |> String.split("\n")
        |> List.update_at(line, &String.replace(&1, "2022", "20x2"))
        |> Enum.join("\n")

      {:ok, file} = NavFile.parse(text)
      assert [%Entry{item: %UndecodedBlock{} = block} = entry] = NavFile.undecoded(file)
      assert %{satellite: "G02", message_token: "LNAV", reason: :malformed} = block
      assert block.error =~ "G02"
      assert NavFile.encode(file) == {:ok, text}

      # The block goes into another file as it is; one that was changed or made up does not.
      assert {:ok, %{entries: [^entry]}} = NavFile.add_entry(file({4, 0}), entry)
      changed = %{entry | item: %{block | satellite: "G03"}}
      assert {:error, {:invalid_input, message}} = NavFile.add_entry(file, changed)
      assert message =~ "not decoded"
      assert {:error, {:invalid_input, ^message}} = Entry.new(block)
    end

    test "names what departs from the format" do
      text =
        String.replace(File.read!(@v4), "    18                          ", "    xx                          ",
          global: false
        )

      {:ok, file} = NavFile.parse(text)
      assert [%NavDiagnostic{line: 3, satellite: "", message: message}] = NavFile.departures(file)
      assert message =~ "header"
      assert file.header.leap_seconds == nil
      assert [record] = file.header.other_records
      assert record =~ "LEAP SECONDS"
      assert NavFile.encode(file) == {:ok, text}
    end

    test "without a header is refused" do
      assert {:error, _reason} = NavFile.parse("")
      assert {:error, :invalid_input} = NavFile.parse(<<255>>)
      assert {:error, :invalid_input} = NavFile.parse(:text)
      assert {:error, :enoent} = NavFile.load(Path.join(@fixtures, "no such file"))
      assert {:error, :invalid_input} = NavFile.encode(%{})
    end
  end

  describe "the header" do
    test "gives each record" do
      {:ok, %{header: header}} = NavFile.load(@v3)
      labels = Enum.map(header.text, &(&1 |> String.slice(60, 20) |> String.trim()))
      assert {3, _minor} = header.version
      assert {header.file_type, header.satellite_system} == {"N", "M"}
      assert length(header.iono_rows) == Enum.count(labels, &(&1 == "IONOSPHERIC CORR"))
      assert length(header.time_system_corrections) == Enum.count(labels, &(&1 == "TIME SYSTEM CORR"))
      rows = Map.new(header.iono_rows, &{&1.label, &1.values})
      assert Tuple.to_list(header.iono.gps.alpha) == rows["GPSA"]
      assert Tuple.to_list(header.iono.gps.beta) == rows["GPSB"]
    end

    test "is changed without the entries", %{v4: v4} do
      changed = %{v4 | header: %{v4.header | comments: ["one", "two"]}}
      {:ok, text} = NavFile.encode(changed)
      {:ok, back} = NavFile.parse(text)
      assert back.header.comments == ["one", "two"]
      assert back.header.leap_seconds == v4.header.leap_seconds
      assert back.header.program_run_by_date == v4.header.program_run_by_date
      assert Enum.map(back.entries, & &1.text) == Enum.map(v4.entries, & &1.text)
    end

    test "that is built reads back" do
      rows = [
        %IonoRow{label: "GPSA", values: [1.0e-8, 2.0e-8, -6.0e-8, 0]},
        %IonoRow{label: "GPSB", values: [90_000, 0.0, -2.0e5, 0.0]},
        %IonoRow{label: "GAL", values: [28.25, 0.0078, 0.01, nil]}
      ]

      built =
        file({3, 4},
          satellite_system: "G",
          program_run_by_date: %{program: "maker", run_by: "agency", date: "20220608 100000 UTC"},
          comments: ["a comment"],
          time_system_corrections: [
            %TimeSystemCorrection{
              code: "GPUT",
              a0_s: 9.3e-10,
              a1_s_s: 0.0,
              reference_time_s: 61_440,
              reference_week: 2138
            }
          ],
          leap_seconds: %LeapSeconds{current: 18, delta_future: 18, week: 1929, day: 7, time_system: nil},
          other_records: [String.pad_trailing("doi:10.0/0", 60) <> "DOI"]
        )

      {:ok, built} = NavFile.set_iono_rows(built, rows)

      assert built.header.iono.gps == %KlobucharAlphaBeta{
               alpha: {1.0e-8, 2.0e-8, -6.0e-8, 0.0},
               beta: {9.0e4, 0.0, -2.0e5, 0.0}
             }

      {:ok, text} = NavFile.encode(built)
      {:ok, %{header: back}} = NavFile.parse(text)

      assert %{back | text: []} == %{
               built.header
               | time_system_corrections: [
                   %{hd(built.header.time_system_corrections) | reference_time_s: 61_440.0, reference_week: 2138.0}
                 ]
             }
    end

    test "takes ionosphere rows only with their sets" do
      {:ok, v3} = NavFile.load(@v3)
      assert {:ok, bare} = NavFile.set_iono_rows(v3, [])
      assert bare.header.iono_rows == []
      assert bare.header.iono == %IonoCorrections{gps: nil, beidou: nil}
      {:ok, text} = NavFile.encode(bare)
      refute text =~ "IONOSPHERIC CORR"

      # Rows that were changed on their own no longer form the sets.
      assert {:error, {:not_representable, 0, _reason}} =
               put_in(v3.header.iono_rows, []) |> put_in_rows(v3) |> NavFile.encode()

      rows = [
        %IonoRow{label: "GPSA", values: [1.0e-8, 2.0e-8, -6.0e-8, 0.0]},
        %IonoRow{label: "GPSB", values: [9.0e4, nil, -2.0e5, 0.0]}
      ]

      assert {:error, {:invalid_input, message}} = NavFile.set_iono_rows(v3, rows)
      assert message =~ "row 2 (GPSB) lacks a coefficient"
      other = %IonoRow{label: "XYZ", values: [1.0, nil, nil, nil]}
      assert {:ok, %{header: %{iono_rows: [^other]}}} = NavFile.set_iono_rows(v3, [other])
      assert {:error, {:invalid_field, :values}} = NavFile.set_iono_rows(v3, [%{other | values: [:nan, nil, nil, nil]}])
      assert {:error, {:invalid_field, :iono_rows}} = NavFile.set_iono_rows(v3, [1])
    end

    test "with a value that has no room is refused" do
      for fields <- [
            [comments: [String.duplicate("x", 61)]],
            [comments: ["two\nlines"]],
            [program_run_by_date: %{program: String.duplicate("x", 21), run_by: "", date: ""}],
            [other_records: [String.pad_trailing("text", 60) <> "COMMENT"]],
            [time_system_corrections: [%TimeSystemCorrection{code: "LONGER", a0_s: 0.0}]]
          ] do
        assert {:error, {:not_representable, 0, reason}} = NavFile.encode(file({3, 4}, fields))
        assert is_binary(reason)
      end

      for {name, value} <- [version: 4, file_type: ~c"N", comments: "text", leap_seconds: 18, text: nil] do
        assert {:error, {:invalid_field, ^name}} = NavFile.encode(file({3, 4}, [{name, value}]))
      end

      assert {:error, {:invalid_input, "file_type is one character"}} = NavFile.encode(file({3, 4}, file_type: "NN"))
    end
  end

  # The rows of `original` less one, with the sets of all of them.
  defp put_in_rows(file, original) do
    %{file | header: %{file.header | iono: original.header.iono, iono_rows: tl(original.header.iono_rows)}}
  end

  describe "entries" do
    test "can be left out and moved to another version", %{v4: v4} do
      gps = Enum.filter(v4.entries, &(&1.system == "G" and is_struct(&1.item, DetailedRecord)))
      moved = %{v4 | header: %{v4.header | version: {3, 4}}, entries: gps}
      {:ok, text} = NavFile.encode(moved)
      {:ok, back} = NavFile.parse(text)
      assert Enum.map(back.entries, & &1.item.elements) == Enum.map(gps, & &1.item.elements)

      # The first entry RINEX 3 has no place for is named by its index and its line.
      assert {:error, {:invalid_entry, index, {:not_representable, line, reason}}} =
               NavFile.encode(%{moved | entries: v4.entries})

      assert Enum.at(v4.entries, index).line == line
      assert is_binary(reason)
    end

    test "with a changed record are written from it", %{v4: v4} do
      [first | rest] = v4.entries
      changed = %{first | item: %{first.item | fit_interval_s: nil, sv_health: 1}}
      {:ok, text} = NavFile.encode(%{v4 | entries: [changed | rest]})
      {:ok, back} = NavFile.parse(text)
      assert hd(back.entries).item.sv_health == 1.0
      assert hd(back.entries).item.elements == first.item.elements
      assert Enum.map(tl(back.entries), & &1.text) == Enum.map(rest, & &1.text)

      # A record in which the reference times disagree is refused.
      apart = %{first | item: put_in(first.item.toe.tow_s, first.item.toe.tow_s + 7200).item}
      assert {:error, {:invalid_entry, 0, {:not_representable, 5, _}}} = NavFile.encode(%{v4 | entries: [apart]})
    end

    test "of each kind of record read back", %{v4: v4} do
      items = Enum.map([DetailedRecord, GlonassRecord, SbasRecord], &item(v4, &1))
      back = written(items)
      assert Enum.map(back.entries, & &1.kind) == [:ephemeris, :ephemeris, :ephemeris]
      assert Enum.map(back.entries, & &1.system) == Enum.map(items, &String.first(&1.satellite_id))
      [keplerian, glonass, sbas] = NavFile.items(back)
      assert keplerian == hd(items)
      assert glonass.position_m == Enum.at(items, 1).position_m
      assert sbas == Enum.at(items, 2)
    end

    test "of modern messages are their records" do
      for name <- ["beidou.rnx", "navic.rnx"] do
        text = File.read!(Path.join(@modern, name))
        {:ok, file} = NavFile.parse(text)
        {:ok, records} = Broadcast.parse_rinex_modern_records(text)
        assert records != []
        assert for(%ModernBroadcastRecord{} = record <- NavFile.items(file), do: record) == records
        assert NavFile.items(written(records)) == records

        # A changed record is written; its text is not.
        index = Enum.find_index(file.entries, &is_struct(&1.item, ModernBroadcastRecord))
        changed = update_in(file.entries, &List.update_at(&1, index, fn e -> put_in(e.item.clock.af0, 0.0) end))
        {:ok, text} = NavFile.encode(changed)
        {:ok, back} = NavFile.parse(text)
        assert Enum.at(back.entries, index).item.clock.af0 == 0.0
      end
    end

    test "with a field the version has no place for are refused, and taken once it is cleared", %{v4: v4} do
      record =
        v4
        |> NavFile.items()
        |> Enum.find(&(is_struct(&1, GlonassRecord) and &1.status_flags != nil))

      fields = [:status_flags, :l1_l2_group_delay_field_s, :urai, :health_flags]
      stated = Enum.filter(fields, &Map.fetch!(record, &1))

      for version <- [{3, 2}, {3, 4}] do
        assert {:error, {:not_representable, 0, reason}} = NavFile.add_entry(file(version), record)
        assert reason =~ "status_flags"
        cleared = Enum.reduce(stated, record, &Map.put(&2, &1, nil))
        [back] = NavFile.items(written([cleared], version))
        assert back.position_m == record.position_m
        assert back.status_flags == nil
      end

      [back] = NavFile.items(written([record], {3, 5}))
      assert Map.take(back, stated) == Map.take(record, stated)
    end

    test "with CNAV flags are written with and without them" do
      {:ok, file} = NavFile.load(Path.join(@fixtures, "nav/BRD400DLR_S_20261800000_01H_MN_trim.rnx"))
      record = Enum.find(NavFile.items(file), &(is_struct(&1, DetailedRecord) and &1.cnav != nil))

      for flags <- [1, nil] do
        [back] = NavFile.items(written([put_in(record.cnav.flags, flags)]))
        assert back.cnav.flags == flags
      end
    end

    test "with CNAV flags can be written without them" do
      {:ok, file} = NavFile.load(Path.join(@fixtures, "nav/BRD400DLR_S_20261800000_01H_MN_trim.rnx"))
      record = Enum.find(NavFile.items(file), &(is_struct(&1, DetailedRecord) and &1.cnav != nil))
      flagged = put_in(record.cnav.flags, 1)
      assert {:error, {:not_representable, 0, reason}} = NavFile.add_entry(file({4, 0}), flagged)
      assert reason =~ "flags"
      assert {:ok, _file} = NavFile.add_entry(file({4, 0}), put_in(flagged.cnav.flags, nil))
    end

    test "with a field of another type are refused by its name", %{v4: v4} do
      keplerian = item(v4, DetailedRecord)
      glonass = item(v4, GlonassRecord)
      sbas = item(v4, SbasRecord)

      for {item, name} <- [
            {put_in(keplerian.elements.sqrt_a, :nan), :sqrt_a},
            {put_in(keplerian.toe.week, 1.5), :week},
            {%{keplerian | message: :other}, :message},
            {%{keplerian | clock: nil}, :clock},
            {%{glonass | freq_channel: 0.5}, :freq_channel},
            {%{glonass | position_m: {1.0, 2.0}}, :position_m},
            {%{sbas | health: nil}, :health},
            {%{sbas | epoch: nil}, :epoch},
            {:item, :item}
          ] do
        assert {:error, {:invalid_field, ^name}} = Entry.new(item)
        assert {:error, {:invalid_field, ^name}} = NavFile.add_entry(file(), item)
        entries = [hd(v4.entries), %Entry{item: item}]
        assert {:error, {:invalid_entry, 1, {:invalid_field, ^name}}} = NavFile.encode(%{v4 | entries: entries})
      end

      assert {:error, {:invalid_entry, 0, :invalid_input}} = NavFile.encode(%{v4 | entries: [1]})
      assert {:error, {:invalid_field, :entries}} = NavFile.encode(%{v4 | entries: :none})
    end
  end

  describe "RINEX 4 frames" do
    test "of the NavIC L1 message begin with RINEX 4.02" do
      frame = offset(satellite_id: "I02", message_token: "L1NV", offset_code: "IRUT")
      assert {:error, {:not_representable, 0, _reason}} = NavFile.add_entry(file({4, 0}), frame)
      assert {:ok, _file} = NavFile.add_entry(file({4, 2}), frame)

      # A file of 4.00 that has such a frame is written as it was read.
      {:ok, text} = file({4, 2}) |> add_all([frame]) |> NavFile.encode()
      older = String.replace(text, "     4.02", "     4.00", global: false)
      {:ok, read} = NavFile.parse(older)
      assert read.header.version == {4, 0}
      assert NavFile.encode(read) == {:ok, older}
    end

    test "that are built read back" do
      bdgim = ionosphere(satellite_id: "C20", message_token: "CNVX", values: Enum.to_list(0..8))
      [offset, earth, back] = NavFile.items(written([offset(a1_s_s: 2.0e-15, utc_id: "UTC(USNO)"), earth(), bdgim]))
      assert offset == offset(a1_s_s: 2.0e-15, utc_id: "UTC(USNO)", system: "G", transmission_time_sow: 295_200.0)
      assert earth == earth(system: "G")
      assert back.values == Enum.map(0..8, &(&1 / 1))
      assert {:ok, %{model: %{model: :bdgim, coefficients: values}}} = IonosphereFrame.view(back)
      assert values == back.values
    end

    test "say when they were sent" do
      assert SystemTimeOffset.known_transmission_time_sow(offset()) == {:ok, 295_200.0}
      assert EarthOrientation.known_transmission_time_sow(earth()) == {:ok, 295_200.0}
      unknown = 999_900_000.0
      assert SystemTimeOffset.known_transmission_time_sow(offset(transmission_time_sow: unknown)) == {:ok, nil}
      assert EarthOrientation.known_transmission_time_sow(earth(transmission_time_sow: unknown)) == {:ok, nil}
    end

    test "of a system without a satellite" do
      items = [
        offset(satellite_id: nil, system: "R", message_token: "FDMA", offset_code: "GLUT"),
        earth(satellite_id: nil, system: "J"),
        ionosphere(satellite_id: nil, system: "J", message_token: "LNAV", values: List.duplicate(1.0e-8, 8))
      ]

      {:ok, text} = file() |> add_all(items) |> NavFile.encode()
      for marker <- ["> STO R   FDMA", "> EOP J   CNVX", "> ION J   LNAV"], do: assert(text =~ marker)
      {:ok, back} = NavFile.parse(text)
      assert Enum.map(back.entries, &{&1.item.satellite_id, &1.item.system}) == [{nil, "R"}, {nil, "J"}, {nil, "J"}]

      assert {:error, {:invalid_input, message}} = Entry.new(offset(satellite_id: nil))
      assert message =~ "state its system"
      assert {:error, {:invalid_input, message}} = Entry.new(offset(system: "J"))
      assert message =~ "not of the stated system"
    end

    test "of QZSS state their area in the marker" do
      set = List.duplicate(1.0e-8, 8)

      for {code, subtype} <- [{0.0, "WIDE"}, {1.0, "JAPN"}] do
        frame = ionosphere(satellite_id: "J02", message_token: "CNVX", values: set, region_code: code)
        {:ok, text} = file({4, 2}) |> add_all([frame]) |> NavFile.encode()
        assert text =~ "> ION J02 CNVX #{subtype}"
        {:ok, back} = NavFile.parse(text)
        assert [%{region_code: ^code, values: ^set}] = NavFile.items(back)
        assert {:ok, %{model: %{region_code: ^code}}} = IonosphereFrame.view(frame)
      end

      for fields <- [
            [satellite_id: "J02", message_token: "LNAV", values: set, region_code: 2.0],
            [satellite_id: "J02", message_token: "LNAV", values: set ++ [1.0], region_code: 1.0],
            [satellite_id: "G02", message_token: "LNAV", values: set, region_code: 1.0]
          ] do
        assert {:error, {:invalid_input, message}} = Entry.new(ionosphere(fields))
        assert message =~ "region"
      end
    end

    test "of NavIC on L1 have a set with an area and a NeQuick-N model" do
      epoch = %NavEpoch{year: 2025, month: 9, day: 1, hour: 8, minute: 0, second: 0.0}
      set = [1.0e-8, 1.0e-8, -6.0e-8, -1.0e-7, 9.0e4, 1.0e5, -7.0e4, -5.0e5]
      values = [2.0, nil, nil] ++ set ++ [60.0, 100.0, 0.0, 40.0]

      klobuchar =
        ionosphere(satellite_id: nil, system: "I", message_token: "L1NV", transmission_epoch: epoch, values: values)

      nequick = %NavicNequick{
        satellite_id: "I10",
        transmission_epoch: epoch,
        issue_of_data: 3.0,
        regions:
          for {flag, index} <- Enum.with_index([1.0, 0.0, nil]) do
            %{
              coefficients: {12.0 + index, 0.5, 0.01},
              disturbance_flag: flag,
              longitude_deg: {30.0, 90.0},
              modip_deg: {-80.0, 40.0}
            }
          end
      }

      assert {:ok, view} = IonosphereFrame.view(klobuchar)
      assert view.area == %{longitude_deg: {60.0, 100.0}, latitude_deg: {0.0, 40.0}}
      assert view.issue_of_data == 2.0
      assert %{model: :klobuchar, coefficients: %{alpha: alpha}} = view.model
      assert Tuple.to_list(alpha) == Enum.take(set, 4)

      {:ok, text} = file() |> add_all([klobuchar, nequick]) |> NavFile.encode()
      assert text =~ "> ION I   L1NV KLOB"
      assert text =~ "> ION I10 L1NV NEQN"
      {:ok, back} = NavFile.parse(text)
      assert NavFile.items(back) == [klobuchar, nequick]
      assert NavFile.ionosphere_frames(back) == [klobuchar, nequick]
      assert NavFile.encode(back) == {:ok, text}

      assert {:ok, %{area: nil}} = IonosphereFrame.view(%{klobuchar | values: Enum.drop(values, -1)})

      for {item, text} <- [
            {%{klobuchar | values: [2.0, 1.0 | Enum.drop(values, 2)]}, "blank"},
            {%{klobuchar | values: values ++ [1.0]}, "at most 15"},
            {%{nequick | satellite_id: "G01"}, "stated system"},
            {%{nequick | regions: tl(nequick.regions)}, "three regions"}
          ] do
        assert {:error, {:invalid_input, message}} = Entry.new(item)
        assert message =~ text
      end
    end

    test "whose values form no model are refused" do
      assert {:error, {:invalid_input, message}} = Entry.new(ionosphere(values: [1.0, 2.0]))
      assert message =~ "place 2"
      assert {:error, {:invalid_input, message}} = Entry.new(ionosphere(values: List.duplicate(1.0, 5)))
      assert message =~ "at most 4"
      assert {:error, {:invalid_input, message}} = IonosphereFrame.view(ionosphere(satellite_id: "R01"))
      assert message =~ "message_token"
    end

    test "take only finite numbers" do
      for value <- [:nan, :infinity, :neg_infinity, "1"] do
        for name <- [:transmission_time_sow, :a0_s, :a1_s_s, :a2_s_s2] do
          assert {:error, {:invalid_field, ^name}} = Entry.new(offset([{name, value}]))
        end

        assert {:error, {:invalid_field, :transmission_time_sow}} = Entry.new(earth(transmission_time_sow: value))

        for name <- [:xp, :yp, :dut1] do
          assert {:error, {:invalid_field, ^name}} = Entry.new(earth([{name, {0.0, value, nil}}]))
        end

        assert {:error, {:invalid_field, :values}} = Entry.new(ionosphere(values: [28.25, value, 0.01]))
      end
    end

    test "are refused where the version has no place for them", %{v4: v4} do
      frame = ionosphere([])
      assert {:error, {:not_representable, 0, _reason}} = NavFile.add_entry(file({3, 4}), frame)
      assert {:ok, %{entries: [_]}} = NavFile.add_entry(file({4, 0}), frame)
      read = Enum.find(v4.entries, &is_struct(&1.item, IonosphereFrame))
      assert {:error, {:not_representable, line, _reason}} = NavFile.add_entry(file({3, 4}), read)
      assert line == read.line
      long = offset(offset_code: String.duplicate("x", 30))
      assert {:error, {:not_representable, 0, reason}} = NavFile.add_entry(file(), long)
      assert reason =~ "offset_code"
    end
  end

  test "the message time of a GLONASS record is of the day in RINEX 2", %{v4: v4} do
    # Wednesday 11:30:00 UTC is 300600 s of the week and 41400 s of the day.
    record = %{item(v4, GlonassRecord) | message_frame_time_s: 300_600}
    cleared = %{record | status_flags: nil, l1_l2_group_delay_field_s: nil, urai: nil, health_flags: nil}
    header = [file_type: "G", satellite_system: nil]
    {:ok, text} = file({2, 11}, header) |> add_all([cleared]) |> NavFile.encode()
    {:ok, back} = NavFile.parse(text)
    [old] = NavFile.items(back)
    assert old.message_frame_time_s == 41_400.0
    assert old.toe_utc_j2000_s == record.toe_utc_j2000_s
    [again] = NavFile.items(written([old], {3, 5}))
    assert again.message_frame_time_s == 300_600.0
  end
end
