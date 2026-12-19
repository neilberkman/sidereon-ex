defmodule Sidereon.GNSS.SatMetadataTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Constellation
  alias Sidereon.GNSS.Constellation.{DatedCatalog, DatedRecord, SatMetadataSource}
  alias Sidereon.GNSS.SatMetadata

  alias Sidereon.GNSS.SatMetadata.{
    CenterOfMass,
    Eccentricity,
    FrequencyChannel,
    MetadataEpoch,
    OrbitalSlot,
    PrnAssignment,
    PrnReassignment,
    RawBlock,
    SatelliteIdentifier,
    SatelliteIdentity,
    SatelliteMass,
    SatMetadataError,
    SinexHeader,
    Svn,
    TransmitPower,
    Validity
  }

  @snx_path Path.join(__DIR__, "fixtures/sat_metadata/igs_satellite_metadata.snx")
  @golden_path Path.join(__DIR__, "fixtures/core_goldens/sat_metadata.json")
  @gps_ops_path Path.join(__DIR__, "fixtures/gnss_constellation/gps_ops_sample.json")

  @header "%=SNX 2.02 DLR 26:345:52596 DLR 78:053:00000 00:000:00000 P 00000 0"

  defp float_hex(value) when is_float(value) do
    <<bits::unsigned-big-64>> = <<value::float-big-64>>
    "0x" <> String.pad_leading(String.downcase(Integer.to_string(bits, 16)), 16, "0")
  end

  defp vec3_hex({x, y, z}), do: [float_hex(x), float_hex(y), float_hex(z)]

  defp golden do
    @golden_path |> File.read!() |> Jason.decode!()
  end

  defp load_public do
    SatMetadata.load!(@snx_path)
  end

  defp snx(lines) do
    Enum.join([@header | lines] ++ ["%ENDSNX", ""], "\n")
  end

  describe "Svn, MetadataEpoch, and Validity" do
    test "constructs, formats, parses, and validates SVNs" do
      assert {:ok, %Svn{system: :gps, number: 74} = g074} = Svn.new(:gps, 74)
      assert to_string(g074) == "G074"
      assert Svn.parse!("G074") == g074
      assert Svn.parse!("I001") == %Svn{system: :navic, number: 1}

      assert {:error, %SatMetadataError{kind: :invalid_svn}} = Svn.new(:sbas, 1)
      assert {:error, %SatMetadataError{kind: :invalid_svn}} = Svn.new(:gps, 1000)
      assert {:error, %SatMetadataError{kind: :invalid_svn}} = Svn.parse("S001")
      assert {:error, %SatMetadataError{kind: :invalid_svn}} = Svn.parse("G74")
    end

    test "constructs, normalizes, converts, and validates MetadataEpochs" do
      assert {:ok, %MetadataEpoch{year: 2019, day_of_year: 294, second_of_day: 0} = ep} =
               MetadataEpoch.new(2019, 294, 0)

      assert to_string(ep) == "2019:294:00000"
      assert MetadataEpoch.parse!("2019:294:00000") == ep
      assert MetadataEpoch.calendar_date(ep) == {2019, 10, 21}
      assert MetadataEpoch.from_calendar!(2019, 10, 21, 0) == ep

      # Second 86400 rolls over to the next midnight.
      assert MetadataEpoch.new!(2019, 293, 86_400) == ep

      # UTC DateTime round-trip drops sub-second fractions.
      dt = ~U[2026-04-24 21:59:59.999999Z]
      ep_utc = MetadataEpoch.from_utc_instant!(dt)
      assert to_string(ep_utc) == "2026:114:79199"
      assert MetadataEpoch.to_utc_instant(ep_utc) == ~U[2026-04-24 21:59:59Z]

      # Rejects open all-zero bound and out-of-range fields.
      assert {:error, %SatMetadataError{kind: :invalid_epoch}} =
               MetadataEpoch.parse("0000:000:00000")

      assert {:error, %SatMetadataError{kind: :invalid_epoch}} = MetadataEpoch.new(2023, 366, 0)
      assert {:error, %SatMetadataError{kind: :invalid_epoch}} = MetadataEpoch.new(2024, 1, 86_401)

      assert {:error, %SatMetadataError{kind: :invalid_epoch}} =
               MetadataEpoch.from_calendar(2023, 2, 29, 0)
    end

    test "Validity.contains?/2 is half-open and handles open bounds" do
      v = %Validity{
        start: MetadataEpoch.parse!("2019:194:00000"),
        end: MetadataEpoch.parse!("2019:282:00000")
      }

      refute Validity.contains?(v, "2019:193:86399")
      assert Validity.contains?(v, "2019:194:00000")
      assert Validity.contains?(v, "2019:281:86399")
      refute Validity.contains?(v, "2019:282:00000")

      open_end = %Validity{start: MetadataEpoch.parse!("2019:294:00000"), end: nil}
      refute Validity.contains?(open_end, "2019:293:86399")
      assert Validity.contains?(open_end, "2026:345:00000")
    end
  end

  describe "public igs_satellite_metadata.snx fixture" do
    test "matches the core golden bit-for-bit across blocks and lookups" do
      meta = load_public()
      g = golden()

      header = SatMetadata.header(meta)
      assert %SinexHeader{} = header
      assert header.version == g["header"]["version"]
      assert header.file_agency == g["header"]["file_agency"]
      assert to_string(header.created) == g["header"]["created"]
      assert header.data_agency == g["header"]["data_agency"]
      assert to_string(header.data_start) == g["header"]["data_start"]
      assert header.data_end == g["header"]["data_end"]
      assert header.line == g["header"]["line"]

      identifiers = SatMetadata.identifiers(meta)
      orbital_slots = SatMetadata.orbital_slots(meta)
      prn_assignments = SatMetadata.prn_assignments(meta)
      frequency_channels = SatMetadata.frequency_channels(meta)
      masses = SatMetadata.masses(meta)
      centers_of_mass = SatMetadata.centers_of_mass(meta)
      eccentricities = SatMetadata.eccentricities(meta)
      transmit_powers = SatMetadata.transmit_powers(meta)
      other_blocks = SatMetadata.other_blocks(meta)

      assert length(identifiers) == g["counts"]["identifiers"]
      assert length(orbital_slots) == g["counts"]["orbital_slots"]
      assert length(prn_assignments) == g["counts"]["prn_assignments"]
      assert length(frequency_channels) == g["counts"]["frequency_channels"]
      assert length(masses) == g["counts"]["masses"]
      assert length(centers_of_mass) == g["counts"]["centers_of_mass"]
      assert length(eccentricities) == g["counts"]["eccentricities"]
      assert length(transmit_powers) == g["counts"]["transmit_powers"]
      assert length(other_blocks) == g["counts"]["other_blocks"]

      assert %SatelliteIdentifier{} = hd(identifiers)
      assert %OrbitalSlot{} = hd(orbital_slots)
      assert %PrnAssignment{} = hd(prn_assignments)
      assert %FrequencyChannel{} = hd(frequency_channels)
      assert %SatelliteMass{} = hd(masses)
      assert %CenterOfMass{} = hd(centers_of_mass)
      assert %Eccentricity{} = hd(eccentricities)
      assert %TransmitPower{} = hd(transmit_powers)
      assert %RawBlock{} = hd(other_blocks)

      assert Enum.map(other_blocks, fn b ->
               %{"name" => b.name, "line" => b.line, "len" => length(b.lines)}
             end) == g["other_blocks"]

      # G074 lookups
      g074 = Svn.parse!("G074")
      assert %SatelliteIdentifier{svn: ^g074} = SatMetadata.identifier(meta, g074)
      assert SatMetadata.cospar_id(meta, g074) == g["g074"]["cospar_id"]
      assert SatMetadata.norad_id(meta, g074) == g["g074"]["norad_id"]
      assert SatMetadata.block(meta, g074) == g["g074"]["block"]
      assert SatMetadata.svn_for_norad_id(meta, g["g074"]["norad_id"]) == g074
      assert SatMetadata.svn_for_cospar_id(meta, g["g074"]["cospar_id"]) == g074
      assert to_string(SatMetadata.launch_date(meta, g074)) == g["g074"]["launch_date"]
      assert SatMetadata.decommission_epoch(meta, g074) == g["g074"]["decommission_epoch"]
      assert SatMetadata.prn_at(meta, g074, "2026:345:00000") == g["g074"]["prn_2026"]
      assert SatMetadata.svn_at(meta, "G04", "2026:345:00000") == g074

      mass_g074 = SatMetadata.mass_kg_at(meta, g074, "2018:357:00000")
      assert float_hex(mass_g074) == g["g074"]["mass_kg_bits"]
      assert SatMetadata.mass_kg_at(meta, g074, "2018:356:86399") == nil
      assert SatMetadata.tx_power_w_at(meta, g074, "2020:001:00000") == g["g074"]["tx_power_w"]

      slot = SatMetadata.orbital_slot_at(meta, g074, "2020:001:00000")
      assert %OrbitalSlot{} = slot
      assert slot.plane == g["g074"]["slot"]["plane"]
      assert slot.slot == g["g074"]["slot"]["slot"]
      assert slot.comment == g["g074"]["slot"]["comment"]

      # G001 combined identity
      id_g001 = SatMetadata.identity_at(meta, "G001", "1980:001:00000")
      assert %SatelliteIdentity{} = id_g001
      assert to_string(id_g001.svn) == g["g001_1980"]["svn"]
      assert id_g001.prn == g["g001_1980"]["prn"]
      assert id_g001.cospar_id == g["g001_1980"]["cospar_id"]
      assert id_g001.norad_id == g["g001_1980"]["norad_id"]
      assert id_g001.block == g["g001_1980"]["block"]
      assert to_string(id_g001.launch_date) == g["g001_1980"]["launch_date"]
      assert to_string(id_g001.decommission_epoch) == g["g001_1980"]["decommission_epoch"]
      assert float_hex(id_g001.mass_kg) == g["g001_1980"]["mass_kg_bits"]
      assert id_g001.tx_power_w == g["g001_1980"]["tx_power_w"]
      assert id_g001.frequency_channel == g["g001_1980"]["frequency_channel"]
      assert SatMetadata.identity_for_prn_at(meta, "G04", "1980:001:00000") == id_g001

      # E102 mass transition, E101 COM, J001 eccentricities, R802 channel
      assert float_hex(SatMetadata.mass_kg_at(meta, "E102", "2016:287:86399")) ==
               g["e102_mass_bits"]["before"]

      assert float_hex(SatMetadata.mass_kg_at(meta, "E102", "2016:288:00000")) ==
               g["e102_mass_bits"]["after"]

      assert vec3_hex(SatMetadata.center_of_mass_at(meta, "E101", "2020:001:00000")) ==
               g["e101_com_bits"]

      j001_eccs =
        meta
        |> SatMetadata.eccentricities_of("J001")
        |> Enum.map(fn row ->
          tech =
            case row.technique do
              :gnss -> "Gnss"
              :slr -> "Slr"
              :doris -> "Doris"
            end

          %{
            "equipment" => row.equipment,
            "technique" => tech,
            "position_m" => vec3_hex(row.position_m),
            "line" => row.line
          }
        end)

      assert j001_eccs == g["j001_eccentricities"]
      assert SatMetadata.frequency_channel_at(meta, "R802", "2020:001:00000") == g["r802_channel_2020"]

      # PRN history, reassignments, and satellites_at
      assert Enum.map(SatMetadata.prn_history(meta, "G04"), &to_string(&1.svn)) ==
               g["g04_history_svns"]

      gps_2019 =
        meta
        |> SatMetadata.prn_reassignments("2019:001:00000", "2020:001:00000")
        |> Enum.filter(&String.starts_with?(&1.prn, "G"))
        |> Enum.map(fn %PrnReassignment{} = c ->
          %{
            "prn" => c.prn,
            "epoch" => to_string(c.epoch),
            "from_svn" => to_string(c.from_svn),
            "from_end" => to_string(c.from_end),
            "to_svn" => to_string(c.to_svn)
          }
        end)

      assert gps_2019 == g["gps_reassignments_2019"]

      assert length(SatMetadata.prn_reassignments(meta, "1978:001:00000", "2027:001:00000")) ==
               g["counts"]["all_reassignments"]

      assert length(SatMetadata.satellites_at(meta, "2026:154:00000")) ==
               g["counts"]["satellites_2026_154"]

      # Unknown lookups return nil
      assert SatMetadata.identity_at(meta, "G999", "2020:001:00000") == nil
      assert SatMetadata.svn_for_norad_id(meta, 1) == nil
      assert SatMetadata.svn_at(meta, "G40", "2020:001:00000") == nil
    end

    test "LF and CRLF line terminators parse identically" do
      text = File.read!(@snx_path)
      lf_text = String.replace(text, "\r\n", "\n")
      assert lf_text != text
      meta_crlf = SatMetadata.parse!(text)
      meta_lf = SatMetadata.parse!(lf_text)
      assert SatMetadata.header(meta_crlf) == SatMetadata.header(meta_lf)
      assert SatMetadata.identifiers(meta_crlf) == SatMetadata.identifiers(meta_lf)
      assert SatMetadata.prn_assignments(meta_crlf) == SatMetadata.prn_assignments(meta_lf)
    end
  end

  describe "typed parse errors" do
    test "reports structured SatMetadataError variants with line and field detail" do
      assert {:error, %SatMetadataError{kind: :missing_header}} = SatMetadata.parse("")

      assert {:error, %SatMetadataError{kind: :invalid_header, detail: %{field: "Format Version"}}} =
               SatMetadata.parse("%=SNX 2.0  DLR 26:345:52596 DLR 78:053:00000 00:000:00000 P 00000 0\n%ENDSNX\n")

      assert {:error, %SatMetadataError{kind: :invalid_line_start, detail: %{line: 2}}} =
               SatMetadata.parse(snx(["!bad line"]))

      assert {:error, %SatMetadataError{kind: :unexpected_control_line, detail: %{line: 2}}} =
               SatMetadata.parse(snx(["%OTHER"]))

      assert {:error, %SatMetadataError{kind: :data_outside_block, detail: %{line: 2}}} =
               SatMetadata.parse(snx([" stray data"]))

      assert {:error, %SatMetadataError{kind: :missing_block_name, detail: %{line: 2}}} =
               SatMetadata.parse(snx(["+   "]))

      assert {:error,
              %SatMetadataError{
                kind: :nested_block,
                detail: %{line: 3, open: "SATELLITE/PRN", found: "SATELLITE/MASS"}
              }} = SatMetadata.parse(snx(["+SATELLITE/PRN", "+SATELLITE/MASS", "-SATELLITE/PRN"]))

      assert {:error,
              %SatMetadataError{
                kind: :unmatched_block_end,
                detail: %{line: 3, open: "SATELLITE/PRN", found: "SATELLITE/MASS"}
              }} = SatMetadata.parse(snx(["+SATELLITE/PRN", "-SATELLITE/MASS"]))

      assert {:error,
              %SatMetadataError{
                kind: :unterminated_block,
                detail: %{line: 2, block: "SATELLITE/PRN"}
              }} = SatMetadata.parse(snx(["+SATELLITE/PRN"]))

      assert {:error,
              %SatMetadataError{
                kind: :duplicate_block,
                detail: %{line: 4, block: "SATELLITE/PRN"}
              }} =
               SatMetadata.parse(snx(["+SATELLITE/PRN", "-SATELLITE/PRN", "+SATELLITE/PRN", "-SATELLITE/PRN"]))

      assert {:error, %SatMetadataError{kind: :missing_footer}} = SatMetadata.parse(@header <> "\n")

      assert {:error, %SatMetadataError{kind: :content_after_footer, detail: %{line: 3}}} =
               SatMetadata.parse(@header <> "\n%ENDSNX\nextra\n")

      assert {:error,
              %SatMetadataError{
                kind: :invalid_field,
                detail: %{line: 3, block: "SATELLITE/MASS", field: "Mass"}
              }} =
               SatMetadata.parse(
                 snx([
                   "+SATELLITE/MASS",
                   " G074 2018:357:00000 0000:000:00000  2161     no decimal",
                   "-SATELLITE/MASS"
                 ])
               )

      assert {:error,
              %SatMetadataError{
                kind: :overlapping_validity,
                detail: %{line: 4, other_line: 3, block: "SATELLITE/MASS"}
              }} =
               SatMetadata.parse(
                 snx([
                   "+SATELLITE/MASS",
                   " G074 2018:357:00000 2020:001:00000  2161.000",
                   " G074 2019:001:00000 0000:000:00000  2160.000",
                   "-SATELLITE/MASS"
                 ])
               )

      assert {:error,
              %SatMetadataError{
                kind: :overlapping_prn,
                detail: %{line: 4, other_line: 3, prn: "G04"}
              }} =
               SatMetadata.parse(
                 snx([
                   "+SATELLITE/PRN",
                   " G036 2019:194:00000 2019:295:00000 G04",
                   " G074 2019:294:00000 0000:000:00000 G04",
                   "-SATELLITE/PRN"
                 ])
               )

      assert {:error,
              %SatMetadataError{
                kind: :duplicate_identifier,
                detail: %{line: 4, other_line: 3, field: "SVN"}
              }} =
               SatMetadata.parse(
                 snx([
                   "+SATELLITE/IDENTIFIER",
                   " G074 2018-109A  43873 GPS-IIIA        one",
                   " G074 2018-109B  43874 GPS-IIIA        two",
                   "-SATELLITE/IDENTIFIER"
                 ])
               )
    end
  end

  describe "Constellation dated catalog builders" do
    test "from_sat_metadata_at/3, merge_sat_metadata_at/3, and dated_records/1 match core golden" do
      meta = load_public()
      cg = golden()["constellation"]

      assert {:ok, %DatedCatalog{} = gps_2026} =
               Constellation.from_sat_metadata_at(:gps, meta, "2026:154:00000")

      assert to_string(gps_2026.epoch) == "2026:154:00000"
      assert Enum.map(gps_2026.records, & &1.record.svn) == cg["gps_2026_svns"]
      assert Enum.map(gps_2026.records, & &1.record.norad_id) == cg["gps_2026_norads"]
      assert Enum.map(gps_2026.without_norad_id, &to_string/1) == cg["gps_2026_without_norad_id"]
      assert Constellation.valid?(Constellation.validate(Constellation.dated_records(gps_2026.records)))

      assert {:ok, %DatedCatalog{} = glo_2026} =
               Constellation.from_sat_metadata_at(:glonass, meta, ~U[2026-06-03 00:00:00Z])

      glo_channels =
        Enum.map(glo_2026.records, fn %DatedRecord{} = d ->
          %{
            "sp3_id" => d.record.sp3_id,
            "fdma_channel" => d.record.fdma_channel,
            "frequency_channel" => d.metadata && d.metadata.frequency_channel
          }
        end)

      assert glo_channels == cg["glo_2026_channels"]

      assert {:ok, %DatedCatalog{} = navic_2026} =
               Constellation.from_sat_metadata_at(:navic, meta, "2026:154:00000")

      assert length(navic_2026.records) == cg["navic_2026_count"]
      assert length(navic_2026.without_norad_id) == cg["navic_2026_without_norad_count"]

      assert {:ok, %DatedCatalog{records: [], without_norad_id: []}} =
               Constellation.from_sat_metadata_at(:sbas, meta, "2026:154:00000")

      assert {:ok, %DatedCatalog{} = gps_jan} =
               Constellation.from_sat_metadata_at(:gps, meta, "2026:001:00000")

      diff =
        Constellation.diff(
          Constellation.dated_records(gps_jan.records),
          Constellation.dated_records(gps_2026.records)
        )

      assert Enum.map(diff.svn_changed, fn c ->
               %{"prn" => c.prn, "from" => c.from, "to" => c.to}
             end) == cg["gps_2026_diff_svn"]

      # Overlay onto CelesTrak sample at two epochs: June agrees; April conflicts on G13
      {:ok, celestrak} =
        Constellation.from_celestrak_omm(:gps, @gps_ops_path |> File.read!() |> Jason.decode!())

      encode_dated = fn rows ->
        Enum.map(rows, fn %DatedRecord{} = row ->
          enc_meta = fn
            nil ->
              nil

            %SatMetadataSource{} = m ->
              %{
                "svn" => to_string(m.svn),
                "norad_id" => m.norad_id,
                "cospar_id" => m.cospar_id,
                "block" => m.block,
                "frequency_channel" => m.frequency_channel
              }
          end

          %{
            "sp3_id" => row.record.sp3_id,
            "svn" => row.record.svn,
            "norad_id" => row.record.norad_id,
            "fdma_channel" => row.record.fdma_channel,
            "metadata" => enc_meta.(row.metadata),
            "metadata_conflict" => enc_meta.(row.metadata_conflict)
          }
        end)
      end

      june = Constellation.merge_sat_metadata_at(celestrak, meta, "2026:154:00000")
      april = Constellation.merge_sat_metadata_at(celestrak, meta, "2026:114:43200")
      assert encode_dated.(june) == cg["overlaid_june"]
      assert encode_dated.(april) == cg["overlaid_april"]
    end
  end
end
