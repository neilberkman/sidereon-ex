defmodule Sidereon.DateTimeTimezoneTest do
  use ExUnit.Case, async: true

  alias Sidereon.Angles
  alias Sidereon.Astro.Almanac, as: AstroAlmanac
  alias Sidereon.Astro.Observe
  alias Sidereon.Atmosphere
  alias Sidereon.Bodies
  alias Sidereon.CCSDS.CDM
  alias Sidereon.Constellation
  alias Sidereon.Coordinates
  alias Sidereon.Coverage
  alias Sidereon.Doppler
  alias Sidereon.Eclipse
  alias Sidereon.EOP
  alias Sidereon.EOP.FinalsTable
  alias Sidereon.Ephemeris
  alias Sidereon.Format.OMM
  alias Sidereon.Format.TLE
  alias Sidereon.GNSS.Almanac, as: GnssAlmanac
  alias Sidereon.GNSS.Constellation, as: GnssConstellation
  alias Sidereon.GNSS.Data
  alias Sidereon.GNSS.Data.Catalog
  alias Sidereon.GNSS.IgsErp
  alias Sidereon.GNSS.SatMetadata
  alias Sidereon.GNSS.SatMetadata.MetadataEpoch
  alias Sidereon.Passes
  alias Sidereon.SGP4
  alias Sidereon.UtcDateTime

  @iss_line1 "1 25544U 98067A   24167.10434028  .00016717  00000-0  10270-3 0  9009"
  @iss_line2 "2 25544  51.6416 247.4627 0006703 130.5360 325.0288 15.72125391563537"
  @station %{latitude: 37.7749, longitude: -122.4194, altitude_m: 15.0}
  @station_km %{latitude_deg: 37.7749, longitude_deg: -122.4194, altitude_km: 0.015}
  @eros_kernel Path.join([__DIR__, "fixtures", "spk", "horizons_eros_type21.bsp"])
  @eop_dir Path.join([__DIR__, "fixtures", "eop"])
  @almanac_dir Path.join([__DIR__, "fixtures", "gnss_almanac"])
  @igs_erp_dir Path.join([__DIR__, "fixtures", "igs_erp"])
  @cdm_path Path.join([__DIR__, "fixtures", "cdm", "ccsds_example2.kvn"])
  @navcen_html_path Path.join([__DIR__, "fixtures", "gnss_constellation", "navcen_gps_sample.html"])
  @sat_meta_path Path.join([__DIR__, "fixtures", "sat_metadata", "igs_satellite_metadata.snx"])

  # Construct a non-UTC DateTime for the exact same instant using only its own
  # utc_offset and std_offset, without relying on any time zone database.
  defp at_offset(%DateTime{time_zone: "Etc/UTC", utc_offset: 0, std_offset: 0} = utc, utc_offset, std_offset, tz, abbr) do
    local = utc |> DateTime.to_naive() |> NaiveDateTime.add(utc_offset + std_offset, :second)

    dt = %DateTime{
      year: local.year,
      month: local.month,
      day: local.day,
      hour: local.hour,
      minute: local.minute,
      second: local.second,
      microsecond: local.microsecond,
      calendar: local.calendar,
      time_zone: tz,
      zone_abbr: abbr,
      utc_offset: utc_offset,
      std_offset: std_offset
    }

    assert DateTime.to_unix(dt, :microsecond) == DateTime.to_unix(utc, :microsecond)
    dt
  end

  defp zoned_variants(%DateTime{} = utc) do
    [
      utc_minus_8: at_offset(utc, -28_800, 0, "America/Los_Angeles", "PST"),
      utc_plus_545: at_offset(utc, 20_700, 0, "Asia/Kathmandu", "+0545"),
      utc_dst: at_offset(utc, -28_800, 3_600, "America/Los_Angeles", "PDT")
    ]
  end

  defp assert_bit_equal(a, b) when is_float(a) and is_float(b) do
    assert <<a::float-64>> == <<b::float-64>>,
           "float bits differ: #{inspect(a)} (#{Base.encode16(<<a::float-64>>)}) vs #{inspect(b)} (#{Base.encode16(<<b::float-64>>)})"
  end

  defp assert_bit_equal(%mod{} = a, %mod{} = b) do
    assert_bit_equal(Map.from_struct(a), Map.from_struct(b))
  end

  defp assert_bit_equal(a, b) when is_map(a) and is_map(b) do
    assert Map.keys(a) |> Enum.sort() == Map.keys(b) |> Enum.sort()

    Enum.each(a, fn {k, va} ->
      assert_bit_equal(va, Map.fetch!(b, k))
    end)
  end

  defp assert_bit_equal(a, b) when is_tuple(a) and is_tuple(b) do
    assert tuple_size(a) == tuple_size(b)
    assert_bit_equal(Tuple.to_list(a), Tuple.to_list(b))
  end

  defp assert_bit_equal(a, b) when is_list(a) and is_list(b) do
    assert length(a) == length(b)
    Enum.zip(a, b) |> Enum.each(fn {ea, eb} -> assert_bit_equal(ea, eb) end)
  end

  defp assert_bit_equal(a, b) do
    assert a === b
  end

  defp assert_zone_invariant(utc, fun) do
    expected = fun.(utc)

    for {_label, zoned} <- zoned_variants(utc) do
      assert_bit_equal(fun.(zoned), expected)
    end

    expected
  end

  # Minimal valid little-endian DAF/SPK type-2 kernel covering 2024-01-01..2025-12-31
  # with linear Chebyshev motion for Earth (399 -> 0), Sun (10 -> 0), Moon (301 -> 399),
  # and Mars (4 -> 0) so positions vary smoothly with epoch.
  defp synthetic_spk_bytes do
    t_start = 757_300_000.0
    t_stop = 820_500_000.0
    mid = 0.5 * (t_start + t_stop)
    radius = 0.5 * (t_stop - t_start)

    segments = [
      {399, 0, "EARTH", {1.496e8, -5.0e6}, {1.0e7, 2.5e7}, {4.0e6, 1.0e7}},
      {10, 0, "SUN", {1.0e5, 2.0e3}, {-2.0e5, 1.5e3}, {5.0e4, -1.0e3}},
      {301, 399, "MOON", {3.84e5, -1.2e5}, {1.0e5, 2.8e5}, {3.0e4, 6.0e4}},
      {4, 0, "MARS", {-2.1e8, 3.0e7}, {8.0e7, -2.0e7}, {1.2e7, -5.0e6}}
    ]

    # Records 1..4 are file record, reserved, summary record, name record.
    # Data starts at double address 513 (record 5, byte offset 4096).
    {summaries_bin, names_bin, data_bin, next_addr} =
      Enum.reduce(segments, {<<>>, <<>>, <<>>, 513}, fn {target, center, name, {x0, x1}, {y0, y1}, {z0, z1}},
                                                        {s_acc, n_acc, d_acc, addr} ->
        start_addr = addr
        end_addr = addr + 11

        summary =
          <<t_start::little-float-64, t_stop::little-float-64, target::little-signed-32, center::little-signed-32,
            1::little-signed-32, 2::little-signed-32, start_addr::little-signed-32, end_addr::little-signed-32>>

        padded_name = String.pad_trailing(name, 40, " ")

        seg_data =
          <<mid::little-float-64, radius::little-float-64, x0::little-float-64, x1::little-float-64,
            y0::little-float-64, y1::little-float-64, z0::little-float-64, z1::little-float-64,
            t_start::little-float-64, t_stop - t_start::little-float-64, 8.0::little-float-64, 1.0::little-float-64>>

        {s_acc <> summary, n_acc <> padded_name, d_acc <> seg_data, end_addr + 1}
      end)

    internal_name = String.pad_trailing("SYNTHETIC TEST SPK", 60, " ")

    file_rec_prefix =
      <<"DAF/SPK ", 2::little-signed-32, 6::little-signed-32, internal_name::binary, 3::little-signed-32,
        3::little-signed-32, next_addr::little-signed-32>>

    file_rec =
      file_rec_prefix <>
        "LTL-IEEE" <>
        :binary.copy(<<0>>, 1024 - 88 - 8)

    reserved_rec = :binary.copy(<<0>>, 1024)

    summary_header =
      <<0.0::little-float-64, 0.0::little-float-64, length(segments) * 1.0::little-float-64>>

    summary_rec =
      summary_header <>
        summaries_bin <> :binary.copy(<<0>>, 1024 - byte_size(summary_header) - byte_size(summaries_bin))

    name_rec = names_bin <> :binary.copy(<<0>>, 1024 - byte_size(names_bin))

    pad_data = rem(1024 - rem(byte_size(data_bin), 1024), 1024)
    file_rec <> reserved_rec <> summary_rec <> name_rec <> data_bin <> :binary.copy(<<0>>, pad_data)
  end

  test "UtcDateTime converts every second of a full day across UTC-8, UTC+5:45, and DST without tzdata" do
    base = ~U[2024-12-31 00:00:00.250000Z]

    for sec <- 0..86_399 do
      utc = DateTime.add(base, sec, :second)
      expected = {{utc.year, utc.month, utc.day}, {utc.hour, utc.minute, utc.second, 250_000}}

      assert UtcDateTime.to_nif_tuple(utc) == expected

      for {_label, zoned} <- zoned_variants(utc) do
        assert UtcDateTime.to_utc(zoned) == utc
        assert UtcDateTime.to_nif_tuple(zoned) == expected
      end
    end

    # NaiveDateTime and tuples remain UTC unchanged
    ndt = ~N[2024-06-15 02:30:15.123456]
    assert UtcDateTime.to_nif_tuple(ndt) == {{2024, 6, 15}, {2, 30, 15, 123_456}}
    assert UtcDateTime.to_nif_tuple({{2024, 6, 15}, {2, 30, 15}}) == {{2024, 6, 15}, {2, 30, 15, 0}}
    assert UtcDateTime.to_nif_tuple({{2024, 6, 15}, {2, 30, 15, 42}}) == {{2024, 6, 15}, {2, 30, 15, 42}}
  end

  test "top-level Sidereon, SGP4, Passes, Constellation, Coverage, Coordinates, and Doppler are bit-identical across zones" do
    {:ok, tle} = Sidereon.parse_tle(@iss_line1, @iss_line2)
    constellation = Sidereon.Constellation.from_tles("iss", [tle])
    utc = ~U[2024-06-15 02:30:15.123456Z]
    utc_end = DateTime.add(utc, 21_600, :second)

    # Top-level Sidereon & SGP4
    {:ok, teme_ref} = assert_zone_invariant(utc, &Sidereon.propagate(tle, &1))
    {:ok, shifted_teme} = Sidereon.propagate(tle, DateTime.add(utc, -28_800, :second))
    refute shifted_teme == teme_ref

    assert_zone_invariant(utc, &SGP4.propagate(tle, &1))
    assert_zone_invariant(utc, &Sidereon.geodetic(tle, &1))
    utc_plus_120 = DateTime.add(utc, 120, :second)

    for {_label, {z1, z2}} <-
          Enum.zip(zoned_variants(utc), zoned_variants(utc_plus_120))
          |> Enum.map(fn {{k, a}, {_, b}} -> {k, {a, b}} end) do
      assert_bit_equal(
        Sidereon.ground_track(tle, [z1, z2]),
        Sidereon.ground_track(tle, [utc, utc_plus_120])
      )
    end

    assert_zone_invariant(utc, &Sidereon.look_angle(tle, &1, @station))
    assert_zone_invariant(utc, &Sidereon.doppler(tle, &1, @station, 437.0e6))

    # Passes & Sidereon.predict_passes
    for {_label, {z_start, z_end}} <-
          Enum.zip(zoned_variants(utc), zoned_variants(utc_end)) |> Enum.map(fn {{k, a}, {_, b}} -> {k, {a, b}} end) do
      assert_bit_equal(
        Sidereon.predict_passes(tle, @station, z_start, z_end, min_elevation: 5.0),
        Sidereon.predict_passes(tle, @station, utc, utc_end, min_elevation: 5.0)
      )

      assert_bit_equal(
        Passes.predict(tle, @station, z_start, z_end, min_elevation: 5.0),
        Passes.predict(tle, @station, utc, utc_end, min_elevation: 5.0)
      )

      assert_bit_equal(
        Passes.predict!(tle, @station, z_start, z_end, min_elevation: 5.0),
        Passes.predict!(tle, @station, utc, utc_end, min_elevation: 5.0)
      )

      assert_bit_equal(
        Constellation.passes(constellation, @station, z_start, z_end, min_elevation: 5.0),
        Constellation.passes(constellation, @station, utc, utc_end, min_elevation: 5.0)
      )

      assert_bit_equal(
        Constellation.passes_detailed(constellation, @station, z_start, z_end, min_elevation: 5.0),
        Constellation.passes_detailed(constellation, @station, utc, utc_end, min_elevation: 5.0)
      )
    end

    # Constellation single-epoch & multi-epoch
    assert_zone_invariant(utc, &Constellation.propagate_all(constellation, &1))
    assert_zone_invariant(utc, &Constellation.visible_from(constellation, @station, &1, min_elevation: -90.0))
    assert_zone_invariant(utc, &Constellation.look_angle_arcs(constellation, @station, [&1]))
    assert_zone_invariant(utc, &Constellation.look_angle_arcs_detailed(constellation, @station, [&1]))
    assert_zone_invariant(utc, &Constellation.ground_tracks(constellation, [&1]))
    assert_zone_invariant(utc, &Constellation.ground_tracks_detailed(constellation, [&1]))

    # Coverage
    assert_zone_invariant(utc, &Coverage.look_angles([tle], [@station], &1))
    assert_zone_invariant(utc, &Coverage.look_angles_detailed([tle], [@station], &1))

    # Coordinates & Doppler
    gcrs_ref = assert_zone_invariant(utc, &Sidereon.teme_to_gcrs(teme_ref, &1))
    assert_zone_invariant(utc, &Coordinates.teme_to_gcrs(teme_ref, &1))
    itrs_ref = assert_zone_invariant(utc, &Coordinates.gcrs_to_itrs(gcrs_ref, &1))
    assert_zone_invariant(utc, &Coordinates.itrs_to_gcrs(itrs_ref, &1))
    assert_zone_invariant(utc, &Coordinates.to_topocentric(gcrs_ref, &1, @station))
    assert_zone_invariant(utc, &Coordinates.gcrs_to_mean_of_date_matrix/1)
    assert_zone_invariant(utc, &Coordinates.mean_of_date_to_gcrs_matrix/1)
    assert_zone_invariant(utc, &Coordinates.gcrs_to_mean_of_date_vector(gcrs_ref.position, &1))
    assert_zone_invariant(utc, &Coordinates.mean_of_date_to_gcrs_vector(gcrs_ref.position, &1))
    assert_zone_invariant(utc, &Doppler.shift(gcrs_ref, &1, @station, 437.0e6))
  end

  test "Elements epoch, Format.TLE, Format.OMM, and CCSDS.CDM convert non-UTC DateTime to UTC" do
    {:ok, tle_utc} = Sidereon.parse_tle(@iss_line1, @iss_line2)
    # Use a year-boundary epoch so UTC-8 is in 2024 and UTC+5:45 is in 2025.
    year_boundary_utc = ~U[2025-01-01 02:15:30.500000Z]
    el_utc = %{tle_utc | epoch: year_boundary_utc, epoch_jd: nil, omm_epoch_days: nil}
    query_utc = ~U[2025-01-01 03:00:00Z]

    {:ok, expected_prop} = SGP4.propagate(el_utc, query_utc)
    {:ok, expected_batch} = SGP4.propagate_batch([el_utc], [10.0, 20.0])
    {:ok, expected_latch} = SGP4.propagate_with_decay_latch(el_utc, [10.0, 20.0])
    {:ok, expected_tle} = TLE.encode(el_utc)
    expected_omm = OMM.encode(el_utc)

    for {_label, zoned_epoch} <- zoned_variants(year_boundary_utc) do
      el_zoned = %{el_utc | epoch: zoned_epoch}
      assert {:ok, prop} = SGP4.propagate(el_zoned, query_utc)
      assert_bit_equal(prop, expected_prop)

      assert {:ok, batch} = SGP4.propagate_batch([el_zoned], [10.0, 20.0])
      assert_bit_equal(batch, expected_batch)

      assert {:ok, latch} = SGP4.propagate_with_decay_latch(el_zoned, [10.0, 20.0])
      assert_bit_equal(latch, expected_latch)

      assert {:ok, encoded_tle} = TLE.encode(el_zoned)
      assert encoded_tle === expected_tle

      assert OMM.encode(el_zoned) === expected_omm
    end

    # CCSDS.CDM encode (KVN and XML)
    {:ok, cdm_utc} = @cdm_path |> File.read!() |> CDM.parse()
    {:ok, expected_kvn} = CDM.encode(cdm_utc, format: :kvn)
    {:ok, expected_xml} = CDM.encode(cdm_utc, format: :xml)

    for {_label, {z_creation, z_tca}} <-
          Enum.zip(zoned_variants(cdm_utc.creation_date), zoned_variants(cdm_utc.tca))
          |> Enum.map(fn {{k, a}, {_, b}} -> {k, {a, b}} end) do
      cdm_zoned = %{cdm_utc | creation_date: z_creation, tca: z_tca}
      assert {:ok, kvn} = CDM.encode(cdm_zoned, format: :kvn)
      assert {:ok, xml} = CDM.encode(cdm_zoned, format: :xml)
      assert kvn === expected_kvn
      assert xml === expected_xml
    end
  end

  test "Atmosphere, Ephemeris, Eclipse, Angles, Bodies, Astro.Almanac, and Astro.Observe are bit-identical across zones" do
    {:ok, tle} = Sidereon.parse_tle(@iss_line1, @iss_line2)
    {:ok, eros_eph} = Ephemeris.load(@eros_kernel)
    {:ok, syn_eph} = Ephemeris.load_bytes(synthetic_spk_bytes())

    utc = ~U[2024-06-15 02:30:15.123456Z]
    win_start = ~U[2024-06-15 00:00:00Z]
    win_end = ~U[2024-06-16 00:00:00Z]
    season_start = ~U[2024-03-19 00:00:00Z]
    season_end = ~U[2024-03-22 00:00:00Z]

    # Atmosphere
    atm_pos = %{latitude: 45.0, longitude: -122.0, altitude_km: 350.0}
    moderate = Atmosphere.moderate_indices()
    {:ok, atm_ref} = assert_zone_invariant(utc, &Atmosphere.density(atm_pos, &1, moderate))
    assert_zone_invariant(utc, &Atmosphere.density(atm_pos, &1, Keyword.put(moderate, :f107, 160.0)))
    {:ok, atm_shifted} = Atmosphere.density(atm_pos, DateTime.add(utc, -28_800, :second), moderate)
    refute atm_shifted == atm_ref

    # Ephemeris (real Horizons Eros type-21 kernel)
    assert_zone_invariant(utc, &Ephemeris.position(eros_eph, 20_000_433, :sun, &1))
    assert_zone_invariant(utc, &Ephemeris.position!(eros_eph, 20_000_433, :sun, &1))

    # Eclipse & Angles (synthetic SPK with Sun, Moon, Earth)
    assert_zone_invariant(utc, &Sidereon.eclipse(tle, &1, syn_eph))
    assert_zone_invariant(utc, &Eclipse.check(tle, &1, syn_eph))
    assert_zone_invariant(utc, &Angles.compute(tle, &1, syn_eph))

    # Bodies
    assert_zone_invariant(utc, &Bodies.sun_az_el(@station_km, &1))
    assert_zone_invariant(utc, &Bodies.moon_az_el(@station_km, &1))
    assert_zone_invariant(utc, &Bodies.moon_illumination(@station_km, &1))
    assert_zone_invariant(utc, &Bodies.moon_elevation_deg(@station_km, &1))
    assert_zone_invariant(utc, &Bodies.sun_moon_gcrs_at/1)

    for {_label, {z_start, z_end}} <-
          Enum.zip(zoned_variants(win_start), zoned_variants(win_end))
          |> Enum.map(fn {{k, a}, {_, b}} -> {k, {a, b}} end) do
      assert_bit_equal(
        Bodies.find_moon_elevation_crossings(@station_km, z_start, z_end),
        Bodies.find_moon_elevation_crossings(@station_km, win_start, win_end)
      )

      assert_bit_equal(
        Bodies.find_moon_transits(@station_km, z_start, z_end),
        Bodies.find_moon_transits(@station_km, win_start, win_end)
      )

      assert_bit_equal(
        AstroAlmanac.meridian_transits(:sun, @station_km, {z_start, z_end}),
        AstroAlmanac.meridian_transits(:sun, @station_km, {win_start, win_end})
      )

      assert_bit_equal(
        AstroAlmanac.meridian_transits(syn_eph, :sun, @station_km, {z_start, z_end}, []),
        AstroAlmanac.meridian_transits(syn_eph, :sun, @station_km, {win_start, win_end}, [])
      )

      assert_bit_equal(
        AstroAlmanac.moon_phases({z_start, z_end}),
        AstroAlmanac.moon_phases({win_start, win_end})
      )

      assert_bit_equal(
        AstroAlmanac.moon_phases(syn_eph, {z_start, z_end}, []),
        AstroAlmanac.moon_phases(syn_eph, {win_start, win_end}, [])
      )

      assert_bit_equal(
        AstroAlmanac.lunar_solar_eclipses({z_start, z_end}),
        AstroAlmanac.lunar_solar_eclipses({win_start, win_end})
      )

      assert_bit_equal(
        AstroAlmanac.lunar_solar_eclipses(syn_eph, {z_start, z_end}, []),
        AstroAlmanac.lunar_solar_eclipses(syn_eph, {win_start, win_end}, [])
      )

      assert_bit_equal(
        AstroAlmanac.planetary_events(syn_eph, :mars, :opposition, {z_start, z_end}),
        AstroAlmanac.planetary_events(syn_eph, :mars, :opposition, {win_start, win_end})
      )
    end

    for {_label, {z_start, z_end}} <-
          Enum.zip(zoned_variants(season_start), zoned_variants(season_end))
          |> Enum.map(fn {{k, a}, {_, b}} -> {k, {a, b}} end) do
      assert_bit_equal(
        AstroAlmanac.seasons({z_start, z_end}, step_seconds: 21_600.0),
        AstroAlmanac.seasons({season_start, season_end}, step_seconds: 21_600.0)
      )

      assert_bit_equal(
        AstroAlmanac.seasons(syn_eph, {z_start, z_end}, step_seconds: 21_600.0),
        AstroAlmanac.seasons(syn_eph, {season_start, season_end}, step_seconds: 21_600.0)
      )
    end

    # Astro.Observe (analytic and SPK)
    assert_zone_invariant(utc, &Observe.observe(@station_km, &1, :sun))
    assert_zone_invariant(utc, &Observe.observe!(@station_km, &1, :moon))
    assert_zone_invariant(utc, &Observe.observe_spk_body(syn_eph, @station_km, &1, :sun))
    assert_zone_invariant(utc, &Observe.observe_spk_body!(syn_eph, @station_km, &1, :sun))
    assert_zone_invariant(utc, &Observe.observe_spk_body_default(syn_eph, @station_km, &1, :sun))
    assert_zone_invariant(utc, &Observe.observe_spk_body_default!(syn_eph, @station_km, &1, :sun))

    assert_zone_invariant(
      utc,
      &Observe.observe_barycentric_state(syn_eph, @station_km, &1, {1.5e8, 0.0, 0.0}, {0.0, 30.0, 0.0})
    )
  end

  test "EOP, Coordinates *_with_tables, GNSS Almanac, IGS ERP, Data, Constellation, and SatMetadata are bit-identical across zones" do
    # EOP & Coordinates *_with_tables
    {:ok, finals} = Path.join(@eop_dir, "finals2000A_all_excerpt.txt") |> File.read!() |> EOP.parse_finals2000a()
    {:ok, leap_list} = Path.join(@eop_dir, "iers_leap-seconds.list") |> File.read!() |> EOP.parse_leap_seconds_list()
    {:ok, ut1_entries} = FinalsTable.to_ut1_entries(finals)
    {:ok, tables} = EOP.time_tables_new(leap_list, ut1_entries)

    {:ok, finals_rows} = FinalsTable.rows(finals)
    mid_row = Enum.at(finals_rows, div(length(finals_rows), 2))
    eop_utc = DateTime.new!(Date.new!(mid_row.year, mid_row.month, mid_row.day), ~T[06:15:30.250000], "Etc/UTC")

    teme_state = %{
      position: {5094.1801621, 6127.6446595, 6380.3445327},
      velocity: {-4.746131487, 0.785818041, 5.531931288}
    }

    assert_zone_invariant(eop_utc, &EOP.greenwich_mean_sidereal_time_radians(tables, &1))
    assert_zone_invariant(eop_utc, &EOP.gcrs_to_itrs_matrix(tables, &1))
    {:ok, gcrs_tbl} = assert_zone_invariant(eop_utc, &Coordinates.teme_to_gcrs_with_tables(teme_state, &1, tables))
    {:ok, itrs_tbl} = assert_zone_invariant(eop_utc, &Coordinates.gcrs_to_itrs_with_tables(gcrs_tbl, &1, tables))
    assert_zone_invariant(eop_utc, &Coordinates.itrs_to_gcrs_with_tables(itrs_tbl, &1, tables))
    assert_zone_invariant(eop_utc, &Coordinates.to_topocentric_with_tables(gcrs_tbl, &1, @station, tables))

    # GNSS Almanac (parse_sem, parse_yuma, satellite_state_at, position_ecef_at)
    sem_bytes = Path.join(@almanac_dir, "navcen_2026_w402.al3") |> File.read!()
    yuma_bytes = Path.join(@almanac_dir, "navcen_2026_w402.alm") |> File.read!()
    alm_utc = ~U[2026-06-15 03:15:00.500000Z]

    {:ok, sem} = assert_zone_invariant(alm_utc, &GnssAlmanac.parse_sem(sem_bytes, &1))
    {:ok, _yuma} = assert_zone_invariant(alm_utc, &GnssAlmanac.parse_yuma(yuma_bytes, &1))
    rec = hd(sem.records)
    {:ok, state_ref} = assert_zone_invariant(alm_utc, &GnssAlmanac.satellite_state_at(rec, &1))
    assert_zone_invariant(alm_utc, &GnssAlmanac.position_ecef_at(rec, &1))
    {:ok, state_shifted} = GnssAlmanac.satellite_state_at(rec, DateTime.add(alm_utc, -28_800, :second))
    refute state_shifted == state_ref

    # IGS ERP (evaluate, evaluate_with_options)
    {:ok, erp} =
      Path.join(@igs_erp_dir, "IGS0OPSFIN_20240350000_07D_01D_ERP.ERP")
      |> File.read!()
      |> IgsErp.parse()

    erp_utc = ~U[2024-02-06 03:30:00.000000Z]
    {:ok, erp_ref} = assert_zone_invariant(erp_utc, &IgsErp.evaluate(erp, &1))
    assert_zone_invariant(erp_utc, &IgsErp.evaluate_with_options(erp, &1, zonal_tide_policy: :restore_iers2010))
    {:ok, erp_shifted} = IgsErp.evaluate(erp, DateTime.add(erp_utc, 28_800, :second))
    refute erp_shifted == erp_ref

    # GNSS Data & Catalog
    pub_utc = ~U[2026-08-04 02:15:00Z]
    newest = %{date: ~D[2026-08-04], issue: "0000", filename: "IGS0OPSRAP_20262160000_01D_15M_ORB.SP3.gz"}
    assert_zone_invariant(pub_utc, &Data.published_issue_age_minutes(newest, &1))

    listing_fetcher = fn _url, _opts -> {:not_posted, 404} end
    assert_zone_invariant(pub_utc, &Data.publication_status(:igs_ult, :sp3, now: &1, listing_fetcher: listing_fetcher))
    assert_zone_invariant(pub_utc, &Catalog.ultra_issue_candidates(:igs_ult, &1))
    assert_zone_invariant(pub_utc, &Catalog.latest_ultra_issue(:igs_ult, &1))
    assert_zone_invariant(pub_utc, &Catalog.next_issue_due(:igs_ult, :sp3, &1))

    # GNSS Constellation & SatMetadata
    navcen_html = File.read!(@navcen_html_path)
    assert_zone_invariant(~U[2026-03-15 02:30:00Z], &GnssConstellation.parse_navcen_html_at(navcen_html, &1))

    {:ok, sat_meta} = @sat_meta_path |> File.read!() |> SatMetadata.parse()
    meta_utc = ~U[2024-06-15 02:30:15Z]
    assert_zone_invariant(meta_utc, &MetadataEpoch.from_utc_instant/1)
    assert_zone_invariant(meta_utc, &MetadataEpoch.from_utc_instant!/1)
    assert_zone_invariant(meta_utc, &SatMetadata.satellites_at(sat_meta, &1))
    assert_zone_invariant(meta_utc, &GnssConstellation.from_sat_metadata_at(:gps, sat_meta, &1))
  end
end
