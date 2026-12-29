defmodule Sidereon.NarrowIntegersTest do
  @moduledoc """
  The core has numbers of 8, 16 and 32 bits. An integer that such a number cannot hold is
  refused with the error of its argument, and is never read as another number.
  """
  use ExUnit.Case, async: true

  alias Sidereon.CCSDS.OEM
  alias Sidereon.Ephemeris
  alias Sidereon.Forces.IcgemGravityField
  alias Sidereon.Forces.IcgemGravityField.IcgemError
  alias Sidereon.Forces.SphericalHarmonicGravity
  alias Sidereon.GNSS.Attitude
  alias Sidereon.GNSS.Attitude.GnssAttitudeError
  alias Sidereon.GNSS.Attitude.GnssAttitudeLaw
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Constellation
  alias Sidereon.GNSS.HAS
  alias Sidereon.GNSS.Navigation.LNAV
  alias Sidereon.GNSS.NMEA
  alias Sidereon.GNSS.Ntrip
  alias Sidereon.GNSS.Ntrip.GgaPosition
  alias Sidereon.GNSS.PPPCorrections
  alias Sidereon.GNSS.RINEX.CrinexStream
  alias Sidereon.GNSS.RTCM
  alias Sidereon.GNSS.RTK
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.Signal.CA
  alias Sidereon.GNSS.Signal.Correlator
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SSR
  alias Sidereon.OrbitDetermination
  alias Sidereon.Sidereal
  alias Sidereon.SpaceWeather

  @fixtures Path.join(__DIR__, "fixtures")
  @gravity File.read!(Path.join(@fixtures, "gravity/degree2.gfc"))
  @oem File.read!(Path.join(@fixtures, "oem/gps.kvn"))
  @crinex File.read!(Path.join(@fixtures, "obs/algo0010_2015001_v1_trim.crx"))

  @table "STR;MOUNT;Test;RTCM 3.3;;2;GPS;NET;USA;40.0;-105.0;1;0;gen;none;B;N;9600;misc\r\nENDSOURCETABLE\r\n"

  @u8 0..255
  @u16 0..65_535
  @u32 0..4_294_967_295
  @i8 -128..127
  @i16 -32_768..32_767
  @i32 -2_147_483_648..2_147_483_647

  # What a number of the range does not take: the first integers beyond each end, those beyond
  # that have the low bits of the given valid number, one that 64 bits do not hold, and the
  # valid number as a text and as a float.
  defp beyond(first..last//_ = range, valid) do
    size = Range.size(range)
    [first - 1, last + 1, size + valid, valid - size, 2 ** 64, "#{valid}", valid / 1]
  end

  # The integers that no number of 64 bits holds, a text and a float.
  @no_i64 [2 ** 64, -(2 ** 64), "1", 1.0]

  # Each row: a name, the range, a valid number, the call and the refusal.
  defp refuses(rows) do
    for {name, range, valid, call, refusal} <- rows do
      refute refused?(call.(valid)), "#{name}: #{valid} is valid"

      for value <- beyond(range, valid) do
        expected = if is_function(refusal, 1), do: refusal.(value), else: refusal
        assert {name, value, call.(value)} == {name, value, expected}
      end
    end
  end

  # The same for a call that raises for a bad argument.
  defp raises(rows) do
    for {name, range, valid, call} <- rows do
      refute refused?(call.(valid)), "#{name}: #{valid} is valid"

      for value <- beyond(range, valid) do
        raised =
          try do
            {:returned, call.(value)}
          rescue
            _error in ArgumentError -> :raised
          end

        assert {name, value, raised} == {name, value, :raised}
      end
    end
  end

  defp refused?({:error, _reason}), do: true
  defp refused?(_result), do: false

  describe "an NTRIP caster" do
    test "is asked at a port from 1 to 65535" do
      raw = fn _request, _opts -> {:ok, ["SOURCETABLE 200 OK\r\n", @table]} end
      http = fn _url, _opts -> {:ok, 200, [{"content-type", "gnss/sourcetable"}], @table} end
      table = fn opts -> &Ntrip.sourcetable("caster.invalid", [{:port, &1} | opts]) end
      refusal = {:error, {:invalid_option, :port}}
      ports = 1..65_535

      refuses([
        {"request", ports, 2101, &Ntrip.request_bytes("caster.invalid", mountpoint: "MOUNT", port: &1), refusal},
        {"older name", ports, 2101, &Ntrip.ntrip_request_bytes("caster.invalid", mountpoint: "MOUNT", port: &1),
         refusal},
        {"own transport", ports, 2101, table.(version: :rev1, transport_fun: raw), refusal},
        {"own client", ports, 2101, table.(version: :rev2, http_client: http), refusal}
      ])

      for port <- beyond(ports, 2101) do
        opts = [host: "caster.invalid", mountpoint: "MOUNT", port: port]
        assert Ntrip.request_bytes("caster.invalid", mountpoint: "MOUNT", port: port) == refusal
        assert Ntrip.Stream.start_link(opts) == refusal
        assert_raise ArgumentError, "option with a value out of range: :port", fn -> Ntrip.stream(opts) end
      end

      for port <- [1, 65_535] do
        assert {:ok, request} = Ntrip.request_bytes("caster.invalid", mountpoint: "MOUNT", port: port, version: :rev2)
        assert request =~ "Host: caster.invalid:#{port}\r\n"
      end
    end

    test "is a name or an address without a port" do
      refusal = {:error, {:invalid_option, :host}}

      texts =
        ~w([ ] [] [::1 ::1] [[::1]] [::1]x [caster.invalid] [192.0.2.1] caster.invalid] ::1% ::1%a%b ::1%lo:2101) ++
          ~w(caster.invalid:2101 192.0.2.1:2101 [2001:db8::1]:2101 2001:db8::1::2 :2101) ++
          ~w(caster.invalid/MOUNT caster.invalid/ / http://caster.invalid ::1/MOUNT ::1%lo/x) ++
          ~w(user@caster.invalid caster.invalid?x caster.invalid#x caster.invalid\\x caster%2einvalid 192.0.2.1%lo) ++
          ["caster .invalid", " caster.invalid", "caster.invalid\n", "caster.invalid\r\nX-Other: 1"] ++
          [
            "caster\0.invalid",
            "caster\t.invalid",
            "caster\u00A0.invalid",
            "caster\u0085.invalid",
            "caster\d.invalid",
            " "
          ] ++
          ["b\u00FCcher.invalid", "caster\u200B.invalid", "::1%a\r\nX"] ++
          ["::1%\0", "::1%a@b", "::1%a?b", "::1%a#b", "::1%a\\b"] ++
          ["", <<255>>, <<255, ?:>>, "[" <> <<255>> <> "]"]

      for host <- texts ++ [nil, 5, 1.0, ~c"caster.invalid", {127, 0, 0, 1}] do
        opts = [host: host, mountpoint: "MOUNT"]
        assert Ntrip.Stream.start_link(opts) == refusal
        assert_raise ArgumentError, ~r/:host/, fn -> Ntrip.stream(opts) end

        if is_binary(host) do
          assert Ntrip.request_bytes(host, mountpoint: "MOUNT") == refusal
          assert Ntrip.sourcetable(host, version: :rev2, http_client: fn _url, _opts -> flunk("asked") end) == refusal
          assert Ntrip.sourcetable(host, version: :rev1, transport_fun: fn _, _ -> flunk("asked") end) == refusal
        end
      end

      # The host of the request line, and that of the URL.
      for {host, line, url} <- [
            {"caster.invalid", "caster.invalid", "caster.invalid"},
            {"caster_1.example-2.invalid.", "caster_1.example-2.invalid.", "caster_1.example-2.invalid."},
            {"192.0.2.1", "192.0.2.1", "192.0.2.1"},
            {"2001:db8::1", "[2001:db8::1]", "[2001:db8::1]"},
            {"[2001:db8::1]", "[2001:db8::1]", "[2001:db8::1]"},
            {"::ffff:192.0.2.1", "[::ffff:192.0.2.1]", "[::ffff:192.0.2.1]"},
            {"fe80::1%en0", "[fe80::1]", "[fe80::1%25en0]"},
            {"[fe80::1%en 0]", "[fe80::1]", "[fe80::1%25en%200]"}
          ] do
        assert {:ok, request} = Ntrip.request_bytes(host, mountpoint: "MOUNT", port: 2102)
        assert request =~ "\r\nHost: #{line}:2102\r\n"

        client = fn asked, opts ->
          assert asked == "http://#{url}:2102/"
          assert {"Host", "#{line}:2102"} in opts[:headers]
          {:error, :asked}
        end

        assert Ntrip.sourcetable(host, port: 2102, http_client: client) == {:error, {:network, :asked}}
      end
    end

    test "is refused by its port before its authorities, for a table and for a stream" do
      opts = [port: 0, cacertfile: "authorities.pem"]
      refusal = {:error, {:invalid_option, :port}}
      assert Ntrip.sourcetable("caster.invalid", opts) == refusal
      assert Ntrip.Stream.start_link([host: "caster.invalid", mountpoint: "MOUNT"] ++ opts) == refusal
    end

    test "that answers with an impossible status is a network error" do
      for status <- beyond(@u16, 200) do
        answer = {:ok, status, [], ""}
        client = fn _url, _opts -> answer end

        assert Ntrip.sourcetable("caster.invalid", version: :rev2, http_client: client) ==
                 {:error, {:network, {:bad_http_response, answer}}}
      end
    end

    test "gets a position with the numbers as they are stated" do
      gga = fn field -> &Ntrip.format_gga(struct!(GgaPosition, [{field, &1}]), 1.0) end

      refuses(
        for {field, valid} <- [fix_quality: 1, num_satellites: 10],
            do: {field, @u8, valid, gga.(field), {:error, {:invalid_input, field}}}
      )
    end
  end

  test "the PRN of an attitude law" do
    refusal = fn value ->
      {:error,
       %GnssAttitudeError{
         kind: :invalid_parameter,
         detail: %{field: "prn", value: value},
         message: "the PRN #{inspect(value)} is not an integer from 0 to 255"
       }}
    end

    refuses([{"for_block", @u8, 1, &GnssAttitudeLaw.for_block(:gps_iia, &1), refusal}])

    [known | _] = Enum.filter(1..32, &Attitude.gps_iia_default_yaw_rate_rad_s/1)
    assert Attitude.gps_iia_default_yaw_rate_rad_s(255) == nil
    raises([{"yaw rate", @u8, known, &Attitude.gps_iia_default_yaw_rate_rad_s/1}])
  end

  test "the degree and the order of a gravity field" do
    {:ok, field} = IcgemGravityField.parse(@gravity)
    {:ok, harmonic} = IcgemGravityField.gravity(field, 2, 2)

    refusal = fn name ->
      fn value ->
        {:error,
         %IcgemError{
           kind: :invalid_field,
           detail: %{field: name, value: inspect(value)},
           message: "the #{name} #{inspect(value)} is not an integer from 0 to 65535"
         }}
      end
    end

    refuses([
      {"parse, degree", @u16, 2, &IcgemGravityField.parse_truncated(@gravity, &1, 0), refusal.("degree")},
      {"parse, order", @u16, 0, &IcgemGravityField.parse_truncated(@gravity, 2, &1), refusal.("order")},
      {"gravity, degree", @u16, 2, &IcgemGravityField.gravity(field, &1, 0), refusal.("degree")},
      {"gravity, order", @u16, 0, &IcgemGravityField.gravity(field, 2, &1), refusal.("order")},
      {"tide system, degree", @u16, 2, &IcgemGravityField.gravity_in_tide_system(field, &1, 0, :tide_free),
       refusal.("degree")},
      {"tide system, order", @u16, 0, &IcgemGravityField.gravity_in_tide_system(field, 2, &1, :tide_free),
       refusal.("order")},
      {"coefficient, degree", @u16, 2, &IcgemGravityField.coefficient_at(field, &1, 0, 0.0), refusal.("degree")},
      {"coefficient, order", @u16, 0, &IcgemGravityField.coefficient_at(field, 2, &1, 0.0), refusal.("order")}
    ])

    raises([
      {"static coefficient, degree", @u16, 2, &IcgemGravityField.static_coefficient(field, &1, 0)},
      {"static coefficient, order", @u16, 0, &IcgemGravityField.static_coefficient(field, 2, &1)},
      {"static sigmas, degree", @u16, 2, &IcgemGravityField.static_sigmas(field, &1, 0)},
      {"static sigmas, order", @u16, 0, &IcgemGravityField.static_sigmas(field, 2, &1)}
    ])

    assert IcgemGravityField.static_coefficient(field, 65_535, 0) == nil
    assert IcgemGravityField.static_sigmas(field, 65_535, 0) == nil
    assert_raise ArgumentError, fn -> IcgemGravityField.static_coefficient(field, nil, 0) end

    for value <- beyond(@u16, 2) do
      assert {:error, %{detail: degree}} = SphericalHarmonicGravity.coefficient_at(harmonic, value, 0, 0.0)
      assert inspect(degree) =~ "degree"
    end

    for value <- beyond(@u16, 0) do
      assert {:error, %{detail: order}} = SphericalHarmonicGravity.coefficient_at(harmonic, 2, value, 0.0)
      assert inspect(order) =~ "order"
    end
  end

  describe "a HAS message" do
    @has_fields [
      {"header toh_s", [:header, :toh_s], @u16},
      {"header reserved", [:header, :reserved], @u8},
      {"header mask_id", [:header, :mask_id], @u8},
      {"header iod_set_id", [:header, :iod_set_id], @u8},
      {"mask reserved", [:mask, :reserved], @u8},
      {"mask nav_message", [:mask, :systems, 0, :nav_message], @u8},
      {"mask satellites", [:mask, :systems, 0, :satellites, 0], @u8},
      {"mask signals", [:mask, :systems, 0, :signals, 0], @u8},
      {"orbit validity_interval", [:orbit, :validity_interval], @u8},
      {"orbit nav_message", [:orbit, :records, 0, :nav_message], @u8},
      {"orbit iode", [:orbit, :records, 0, :iode], @u32},
      {"clock_full_set validity_interval", [:clock_full_set, :validity_interval], @u8},
      {"clock_full_set multiplier_index", [:clock_full_set, :systems, 0, :multiplier_index], @u8},
      {"clock_full_set nav_message", [:clock_full_set, :records, 0, :nav_message], @u8},
      {"code_bias validity_interval", [:code_bias, :validity_interval], @u8},
      {"code_bias signal_id", [:code_bias, :records, 0, :signal_id], @u8},
      {"phase_bias validity_interval", [:phase_bias, :validity_interval], @u8},
      {"phase_bias signal_id", [:phase_bias, :records, 0, :signal_id], @u8},
      {"phase_bias discontinuity_indicator", [:phase_bias, :records, 0, :discontinuity_indicator], @u8}
    ]

    test "is written and taken into a store with the numbers as they are stated" do
      message = has_message()
      {:ok, bytes} = HAS.encode(message)
      {:ok, {_message, context}} = HAS.decode_with_context(bytes)

      for {name, path, _first..last//_ = range} <- @has_fields, value <- beyond(range, get(message, path)) do
        changed = put(message, path, value)
        refusal = {:error, "HAS MT1 #{name} #{inspect(value)} is not an integer in 0..=#{last}"}
        assert HAS.encode(changed) == refusal
        assert HAS.encode_with_context(changed, context) == refusal
        assert SSR.ingest_has_mt1(SSR.new(), changed, 2300, 3720.0) == refusal
        assert SSR.ingest_has_mt1_with_report(SSR.new(), changed, 2300, 3720.0) == refusal
      end

      assert :ok = SSR.ingest_has_mt1(SSR.new(), message, 2300, 3720.0)

      # The clocks of a part of the satellites are a block of the same shape.
      subset = %{message | clock_subset: message.clock_full_set, clock_full_set: nil}

      for {"clock_full_set " <> name, [:clock_full_set | path], _range} <- @has_fields, value <- beyond(@u8, 0) do
        changed = put(subset, [:clock_subset | path], value)

        assert HAS.encode(changed) ==
                 {:error, "HAS MT1 clock_subset #{name} #{inspect(value)} is not an integer in 0..=255"}
      end
    end

    test "is refused with a list that is none" do
      message = has_message()

      for {name, path} <- [
            {"mask systems", [:mask, :systems]},
            {"mask satellites", [:mask, :systems, 0, :satellites]},
            {"mask signals", [:mask, :systems, 0, :signals]},
            {"orbit records", [:orbit, :records]},
            {"clock_full_set systems", [:clock_full_set, :systems]},
            {"clock_full_set records", [:clock_full_set, :records]},
            {"code_bias records", [:code_bias, :records]},
            {"phase_bias records", [:phase_bias, :records]}
          ],
          list <- [nil, <<1>>, 1, get(message, path) ++ 2] do
        changed = put(message, path, list)
        refusal = {:error, "HAS MT1 #{name} #{inspect(list)} is not a list"}
        assert HAS.encode(changed) == refusal
        assert SSR.ingest_has_mt1(SSR.new(), changed, 2300, 3720.0) == refusal
        assert SSR.ingest_has_mt1_with_report(SSR.new(), changed, 2300, 3720.0) == refusal
      end

      for {path, name} <- [
            {[:mask], "mask 7"},
            {[:orbit], "orbit 7"},
            {[:mask, :systems, 0], "mask systems has no entry 7"}
          ] do
        assert {:error, "HAS MT1 " <> reason} = HAS.encode(put(message, path, 7))
        assert String.starts_with?(reason, name)
      end
    end

    test "has its reference time and its phase biases in cycles" do
      refuses([
        {"toh_s", @u16, 120, &HAS.has_mt1_reference_j2000_s({2300, 3720.0}, &1),
         &{:error, "HAS MT1 toh_s #{inspect(&1)} is not an integer in 0..=65535"}}
      ])

      bias = %HAS.PhaseBias{sat: "G01", signal_id: 0, bias_cycles: 0.25, discontinuity_indicator: 1}
      assert {:available, _} = HAS.PhaseBias.conversion(bias)

      for field <- [:signal_id, :discontinuity_indicator], value <- beyond(@u8, Map.fetch!(bias, field)) do
        changed = Map.put(bias, field, value)
        assert HAS.PhaseBias.conversion(changed) == :invalid_input
        assert_raise ArgumentError, ~r/invalid HAS phase bias/, fn -> HAS.PhaseBias.bias_m(changed) end
      end

      assert HAS.PhaseBias.bias_m(%{bias | signal_id: 255}) == nil
      assert HAS.PhaseBias.bias_m(%{bias | bias_cycles: nil}) == nil
    end
  end

  test "a continuity token of a phase bias" do
    store = SSR.new()
    :ok = SSR.ingest_has_mt1(store, has_message(), 2300, 3720.0)
    # The start of GPS week 2300 is 2024-02-04; the message is of the second 3720.
    epoch = ~N[2024-02-04 01:02:00]
    {:ok, %{continuity_token: token}} = SSR.phase_bias(store, "G01", "L1C", epoch)

    refusal = {:error, {:invalid_option, :acknowledged_token}}
    ask = &SSR.phase_bias(store, "G01", "L1C", epoch, acknowledged_token: &1)
    solve = &PPPCorrections.normalize_ssr_biases_option(phase: true, continuity: %{{"G01", "L1C"} => &1})
    assert {:ok, _bias} = ask.(token)
    assert {:ok, {_code?, true, [{"G01", "L1C", ^token}]}} = solve.(token)

    beyond =
      for {field, range} <- [solution_id: @u8, raw_indicator: @u8, provider_id: @u16, generation: @u32],
          value <- beyond(range, Map.fetch!(token, field)),
          do: Map.put(token, field, value)

    # A number that fits and is not that of the token, and terms of another kind.
    changed =
      for {field, value} <- [
            solution_id: token.solution_id + 1,
            generation: token.generation + 1,
            continuity_ref_epoch_j2000_s: token.continuity_ref_epoch_j2000_s + 1.0,
            continuity_ref_epoch_j2000_s: "0.0",
            satellite: "G02",
            satellite: 1,
            source: :none,
            signal: {:unknown, %{source: :galileo_has, system: "G", index: 256}},
            signal: nil,
            handle: make_ref(),
            handle: nil
          ],
          do: Map.put(token, field, value)

    for bad <- beyond ++ changed ++ [Map.delete(token, :generation), %{}, 1, 1.0, "token", [token | token]] do
      assert ask.(bad) == refusal
      assert solve.(bad) == refusal
    end
  end

  test "the version of a CRINEX stream" do
    {:ok, stream} = CrinexStream.parse(@crinex)

    refuses([
      {"version", @u8, stream.version, &CrinexStream.encode(%{stream | version: &1}),
       {:error, "unknown CRINEX version"}}
    ])
  end

  test "the version of an RTK arc state" do
    state = %RTK.ArcState{
      version: 3,
      references: %{"G" => "G01"},
      sd_ambiguity_ids: [],
      ambiguity_prior_sigma_m: 100.0,
      epoch_count: 1,
      baseline_m: {0.0, 0.0, 0.0},
      sd_ambiguities_m: [],
      information: List.duplicate(0.0, 9),
      fixed_cycles: %{},
      fixed_m: %{}
    }

    for value <- beyond(@u16, 3) do
      assert RTK.update_epoch(%{state | version: value}, %{}, %{}) ==
               {:error, {:invalid_input, "state.version", "out of range"}}
    end
  end

  test "the bytes and the URA index of SBAS messages" do
    # No message has the type 8, so that its data stay bytes.
    block = <<0x53, 8::6, 1::212, 0::6>>
    [first | rest] = :binary.bin_to_list(block)
    {:ok, %SBAS.Message{payload: payload} = message} = SBAS.decode(block)
    [byte | bytes] = payload.data
    write = &SBAS.encode(%{message | payload: %{payload | data: [&1 | bytes]}})
    store = &SBAS.store_from_messages([{[&1 | rest], :body_226, "S120", :gpst, 2111, 345_600}])

    refuses([
      {"data", @u8, byte, write, {:error, {:invalid_field, :data}}},
      {"bytes", @u8, first, store, {:error, {:invalid_field, :bytes}}}
    ])

    for list <- [[1 | 2], [first | 2], [nil]] do
      message = %{message | payload: %{payload | data: list}}
      assert SBAS.encode(message) == {:error, {:invalid_field, :data}}

      assert SBAS.store_from_messages([{list, :body_226, "S120", :gpst, 2111, 345_600}]) ==
               {:error, {:invalid_field, :bytes}}
    end

    fields = %{bytes: [first | rest], form: :body_226, geo: "S120", scale: :gpst, week: 2111, tow_s: 345_600}
    bad = %{fields | bytes: [first, 256]}
    assert SBAS.store_from_messages([fields, bad]) == {:error, {:invalid_field, :bytes}}
    assert SBAS.store_from_messages([%{fields | bytes: [1 | 2]}, fields]) == {:error, {:invalid_field, :bytes}}

    assert SBAS.store_from_messages([%{fields | geo: 120}]) ==
             {:error, {:invalid_argument, :sbas_store_from_messages}}

    geo = %{
      satellite_id: "S120",
      ura_index: 2,
      t0_j2000_s: 0.0,
      position_ecef_m: {4.0e7, 0.0, 0.0},
      velocity_ecef_m_s: {0.0, 0.0, 0.0},
      acceleration_ecef_m_s2: {0.0, 0.0, 0.0},
      clock_offset_s: 0.0,
      clock_drift_s_s: 0.0
    }

    assert {:ok, _state} = SBAS.geo_state(geo, 0.0)

    refuses([
      {"ura_index", @u8, 2, &SBAS.geo_state(%{geo | ura_index: &1}, 0.0), {:error, {:invalid_field, :ura_index}}}
    ])
  end

  describe "an RTCM message" do
    test "has every integer of its fields in the range of that field" do
      for {type, label, fields, ranges} <- rtcm_messages() do
        assert {:ok, body} = RTCM.encode({type, fields})

        for {field, range} <- ranges, value <- beyond(range, Map.fetch!(fields, field)) do
          assert {type, field, value, RTCM.encode({type, Map.put(fields, field, value)})} ==
                   {type, field, value, {:error, {:invalid_input, rtcm_refusal(label, field, value)}}}
        end

        # The fields that have 64 bits.
        for {field, valid} <- fields, is_integer(valid), field not in Keyword.keys(ranges), value <- @no_i64 do
          assert {type, field, RTCM.encode({type, Map.put(fields, field, value)})} ==
                   {type, field, {:error, {:invalid_input, rtcm_refusal(label, field, value)}}}
        end

        for field <- [:eccentricity, :sqrt_a], Map.has_key?(fields, field) do
          assert RTCM.encode({type, Map.put(fields, field, -1)}) ==
                   {:error, {:invalid_input, "RTCM #{label} #{field} -1 is out of range"}}
        end

        assert RTCM.encode({type, fields}) == {:ok, body}
      end
    end

    test "of an unknown type has bytes and a number of its own" do
      body = [0xFF, 0xF0, 1]
      assert {:ok, _} = RTCM.encode({:unsupported, %{message_number: 4095, body: body}})

      for value <- beyond(@u16, 4095) do
        assert RTCM.encode({:unsupported, %{message_number: value, body: body}}) ==
                 {:error, {:invalid_input, rtcm_refusal("unsupported message", :message_number, value)}}
      end

      for value <- beyond(@u8, 1) do
        assert RTCM.encode({:unsupported, %{message_number: 4095, body: [0xFF, 0xF0, value]}}) ==
                 {:error, {:invalid_input, rtcm_refusal("unsupported message", :body, value)}}
      end

      text = %{
        message_number: 1029,
        reference_station_id: 42,
        mjd: 60_000,
        seconds_of_day: 1234,
        character_count: 2,
        code_units: [?O, ?K],
        trailing_bits: []
      }

      assert {:ok, _} = RTCM.encode({:text, text})

      for value <- beyond(@u8, ?K) do
        assert RTCM.encode({:text, %{text | code_units: [?O, value]}}) ==
                 {:error, {:invalid_input, rtcm_refusal("text message", :code_units, value)}}
      end

      for {field, range} <- [reference_station_id: @u16, mjd: @u16, seconds_of_day: @u32, character_count: @u8],
          value <- beyond(range, Map.fetch!(text, field)) do
        assert RTCM.encode({:text, Map.put(text, field, value)}) ==
                 {:error, {:invalid_input, rtcm_refusal("text message", field, value)}}
      end
    end

    test "of the MSM kind has its lock times, epoch times and signals" do
      refusal = fn name -> &{:error, {:invalid_input, rtcm_refusal("MSM", name, &1)}} end

      refuses([
        {"lock time", @u16, 5, &RTCM.minimum_lock_time_ms("msm4", &1), refusal.("lock time indicator")},
        {"previous", @u32, 1000, &RTCM.msm_epoch_dt_ms("G", &1, 3000), refusal.("previous epoch time")},
        {"current", @u32, 3000, &RTCM.msm_epoch_dt_ms("G", 1000, &1), refusal.("current epoch time")},
        {"signal", @u8, 2, &RTCM.msm_signal_rinex_code("G", &1), refusal.("signal id")}
      ])

      raises([
        {"previous lock time", @u32, 1024, &RTCM.derive_lli(&1, 500, 512, false)},
        {"current lock time", @u32, 512, &RTCM.derive_lli(1024, 500, &1, false)}
      ])

      for elapsed <- [-1, 2 ** 64, "500", 500.0],
          do: assert_raise(ArgumentError, fn -> RTCM.derive_lli(1024, elapsed, 512, false) end)
    end
  end

  test "the bits of an LNAV message" do
    {:ok, frames} = LNAV.encode(LNAV.Ephemeris.example())
    bits = Map.fetch!(frames, 1)
    word = Enum.take(bits, 30)
    [bit | rest] = bits

    # A bit is 0 or 1, so 2 is the first number beyond.
    raises([
      {"source bits", 0..1, 1, &LNAV.parity([&1 | List.duplicate(0, 23)], 0, 0)},
      {"D29 of the word before", 0..1, 1, &LNAV.parity(List.duplicate(0, 24), &1, 0)},
      {"D30 of the word before", 0..1, 1, &LNAV.parity(List.duplicate(0, 24), 0, &1)},
      {"word", 0..1, 1, &LNAV.parity_valid?([&1 | tl(word)], 0, 0)},
      {"D29 before the word", 0..1, 1, &LNAV.parity_valid?(word, &1, 0)},
      {"D30 before the word", 0..1, 1, &LNAV.parity_valid?(word, 0, &1)},
      {"tow", 0..1, bit, &LNAV.tow([&1 | rest])},
      {"subframe_id", 0..1, bit, &LNAV.subframe_id([&1 | rest])},
      {"decode", 0..1, bit, &LNAV.decode(%{frames | 1 => [&1 | rest]})}
    ])

    for value <- [3, 255], do: assert_raise(ArgumentError, fn -> LNAV.tow(List.replace_at(bits, 47, value)) end)
  end

  test "the chips of a code" do
    {:ok, [first | rest] = code} = CA.code(1)
    iq = List.duplicate({1.0, 0.0}, length(code))

    raises([
      {"autocorrelation", @i8, first, &CA.autocorrelation([&1 | rest])},
      {"cross_correlation, first", @i8, first, &CA.cross_correlation([&1 | rest], code)},
      {"cross_correlation, second", @i8, first, &CA.cross_correlation(code, [&1 | rest])},
      {"correlation_at, first", @i8, first, &CA.correlation_at([&1 | rest], code, 0)},
      {"correlation_at, second", @i8, first, &CA.correlation_at(code, [&1 | rest], 0)},
      {"correlate_against", @i8, first, &Correlator.correlate_against(iq, [&1 | rest], 1.023e6, 0.0)}
    ])

    # Soft chips: each integer of 8 bits counts with its value.
    assert CA.correlation_at([127 | rest], code, 0) == 1023 + (127 - first) * first
    assert CA.correlation_at([-128 | rest], code, 0) == 1023 + (-128 - first) * first
  end

  test "the interpolation degree of an OEM segment" do
    {:ok, %OEM{segments: [segment | rest]} = oem} = OEM.parse_kvn(@oem)

    write = fn encode ->
      fn value ->
        encode.(%{oem | segments: [%{segment | metadata: %{segment.metadata | interpolation_degree: value}} | rest]})
      end
    end

    refusal = fn value ->
      reason = if is_integer(value), do: :out_of_range, else: :not_an_integer
      {:error, {:invalid_field, :"metadata.interpolation_degree", reason}}
    end

    refuses([
      {"KVN", @u32, 5, write.(&OEM.encode_kvn/1), refusal},
      {"XML", @u32, 5, write.(&OEM.encode_xml/1), refusal}
    ])
  end

  test "a native function refuses what its type cannot hold" do
    for value <- beyond(@u8, 1) do
      assert_raise ArgumentError, fn -> Sidereon.NIF.has_dcm_multiplier(value) end
      assert_raise ArgumentError, fn -> Sidereon.NIF.sbas_give_variance_m2_for_givei(value) end
      assert_raise ArgumentError, fn -> Sidereon.NIF.gnss_almanac_decode_gps_health(value) end
    end

    for value <- beyond(@u16, 120), do: assert_raise(ArgumentError, fn -> Sidereon.NIF.sbas_satellite_of_prn(value) end)
  end

  test "the SVN in the source of a constellation record" do
    record = %Constellation.Record{
      system: :gps,
      prn: 3,
      svn: 69,
      norad_id: 40_294,
      sp3_id: "G03",
      active?: true,
      usable?: true,
      source: %{}
    }

    status = %Constellation.NavcenStatus{system: :gps, prn: 3, svn: 69, usable?: true, active_nanu?: false}
    [%{source: %{navcen: source}}] = Constellation.merge_navcen([record], [status])
    assert source.svn == 69

    for value <- beyond(@u16, 69),
        bad <- [
          %{record | svn: value},
          %{record | source: %{navcen: %{source | svn: value}}},
          %{record | source: %{navcen_conflict: %{source | svn: value}}}
        ],
        call <- [
          &Constellation.merge_navcen([&1], [status]),
          &Constellation.validate([&1]),
          &Constellation.validate_sp3([&1], ["G03"]),
          &Constellation.validate_sp3!([&1], ["G03"]),
          &Constellation.diff([record], [&1]),
          &Constellation.to_csv([&1])
        ] do
      assert_raise ArgumentError, svn_refusal(value), fn -> call.(bad) end
    end

    stated = %{record | source: %{navcen: source}}
    assert [%{source: %{navcen: ^source}}] = Constellation.merge_navcen([stated], [status])

    # A record of a system without a status returns as it was, or is refused.
    other = %{record | source: %{note: "kept"}}
    assert Constellation.merge_navcen([other], []) == [other]

    for value <- beyond(@u16, 69) do
      assert_raise ArgumentError, svn_refusal(value), fn ->
        Constellation.merge_navcen([%{record | svn: value}], [])
      end

      assert_raise ArgumentError, svn_refusal(value), fn ->
        Constellation.merge_navcen([record], [%{status | svn: value}])
      end

      assert_raise ArgumentError, svn_refusal(value), fn ->
        Constellation.diff([record], [%{record | svn: value}])
      end
    end
  end

  test "the other fields of a constellation record" do
    record = %Constellation.Record{
      system: :glonass,
      prn: 1,
      svn: 730,
      norad_id: 36_111,
      sp3_id: "R01",
      fdma_channel: 1,
      active?: true,
      usable?: true,
      source: %{navcen: %{block_type: "M", active_nanu: false}, celestrak: %{group: "glo-ops"}}
    }

    assert %Constellation.Validation{} = Constellation.validate([record])

    for {field, range} <- [prn: @u16, norad_id: @u32, fdma_channel: @i8],
        value <- beyond(range, Map.fetch!(record, field)) do
      reason = if is_integer(value), do: "out of range", else: "is not an integer"

      assert_raise ArgumentError, ~r/#{field} #{reason}/, fn ->
        Constellation.validate([Map.put(record, field, value)])
      end
    end

    for {source, reason} <- [
          {%{navcen: %{block_type: 5}}, "block_type is not a text"},
          {%{navcen_conflict: %{plane: 1.0}}, "plane is not a text"},
          {%{navcen: %{active_nanu: "yes"}}, "active_nanu is not true or false"},
          {%{celestrak: %{group: 2 ** 64}}, "group is not a text"},
          {%{navcen: 5}, "navcen is not a map"},
          {%{celestrak: "x"}, "celestrak is not a map"},
          {5, "source is not a map"}
        ] do
      assert_raise ArgumentError, "invalid constellation record: #{reason}", fn ->
        Constellation.validate([%{record | source: source}])
      end
    end
  end

  test "the satellite of an orbit fit and of a repeat lag" do
    {:ok, sp3} = SP3.load(Path.join(@fixtures, "sp3/made_up_day_20201770000_06H_05M.sp3"))
    broadcast = Broadcast.load!(Path.join(@fixtures, "nav/BRDC00IGS_R_20201770000_01D_GEC.rnx"))
    # 2020-06-25 02:00:00
    epoch = 646_322_400.0
    {:ok, lag} = Sidereal.orbit_repeat_lag(broadcast, "G01", epoch)
    assert Sidereal.orbit_repeat_lag(broadcast, {:gps, 1}, epoch) == {:ok, lag}
    opts = [forces: [:twobody]]
    seed = {0.0, {7000.0, 0.0, 0.0}, {0.0, 7.5, 0.0}}

    one = [
      &OrbitDetermination.fit_sp3_precise_orbit(sp3, &1, opts),
      &OrbitDetermination.fit_sp3_precise_orbit_with_initial_state(sp3, &1, seed, opts),
      &OrbitDetermination.fit_sp3_ecef_precise_orbit(sp3, &1, opts),
      &OrbitDetermination.fit_precise_ephemeris_sample_orbit([], &1, opts),
      &OrbitDetermination.fit_precise_ephemeris_sample_orbit_with_initial_state([], &1, seed, opts),
      &OrbitDetermination.fit_precise_ephemeris_state_sample_orbit([], &1, opts),
      &Sidereal.orbit_repeat_lag(broadcast, &1, epoch)
    ]

    many = [
      &OrbitDetermination.fit_sp3_precise_orbits(sp3, &1, opts),
      &OrbitDetermination.fit_sp3_ecef_precise_orbits(sp3, &1, opts),
      &OrbitDetermination.fit_precise_ephemeris_sample_orbits([], &1, opts),
      &OrbitDetermination.fit_precise_ephemeris_state_sample_orbits([], &1, opts)
    ]

    pairs = for prn <- beyond(@u8, 1), do: {:gps, prn}
    ids = ["G256", "G257", "G-1", "G#{2 ** 64}", "G1.0", "Gx", "G", "", 1, 1.0, nil, {:gps}, {5, 1}, {nil, 1}]

    for id <- pairs ++ ids do
      for fit <- one, do: assert(fit.(id) == {:error, {:bad_sat_id, id}})
      for fit <- many, do: assert(fit.(["G01", id]) == {:error, {:bad_sat_id, id}})
    end

    for fit <- many, do: assert(fit.(["G01" | "G02"]) == {:error, {:bad_sat_id, "G02"}})
    assert OrbitDetermination.fit_sp3_precise_orbit(sp3, {:gps, 1}, opts) == hd(one).("G01")
  end

  test "the month, the day and the year of a date" do
    date = ~D[2020-01-02]
    {:ok, table} = SpaceWeather.load(Path.join(@fixtures, "space_weather/drag_arc.csv"))
    first = hd(SpaceWeather.days(table)).date
    {:ok, kernel} = Ephemeris.load(Path.join(@fixtures, "body_frames/moon_mars_de440s_excerpt.bsp"))
    time = ~N[2023-12-04 22:13:20]
    assert {:ok, _request} = SP3.ExactRequest.new(date, "01D", "05M")
    assert %SpaceWeather.Day{} = SpaceWeather.day(table, first)
    assert {:ok, _position} = Ephemeris.position(kernel, :moon, :emb, time)

    for {field, range} <- [month: @u8, day: @u8, year: @i32],
        value <- [0 | beyond(range, 1)],
        {field, value} != {:year, 0} do
      changed = Map.put(date, field, value)
      assert SP3.ExactRequest.new(changed, "01D", "05M") == {:error, :invalid_date}

      assert SP3.ExactRequest.new({changed.year, changed.month, changed.day}, "01D", "05M") ==
               {:error, :invalid_date}

      day = Map.put(first, field, value)

      if field == :year and is_integer(value),
        do: assert(SpaceWeather.day(table, day) == nil),
        else: assert_raise(ArgumentError, ~r/is no date/, fn -> SpaceWeather.day(table, day) end)

      changed = Map.put(time, field, value)
      assert Ephemeris.position(kernel, :moon, :emb, changed) == {:error, {:invalid_datetime, changed}}
    end

    for {field, value} <- [hour: 24, hour: 256, minute: 60, minute: 256, second: 61, hour: "1", minute: 1.0] do
      changed = Map.put(time, field, value)
      assert Ephemeris.position(kernel, :moon, :emb, changed) == {:error, {:invalid_datetime, changed}}
    end
  end

  test "the sentences of an NMEA epoch" do
    limit = 0..18_446_744_073_709_551_615

    refuses([
      {"max_sentences_per_epoch", limit, 16, &NMEA.accumulator(max_sentences_per_epoch: &1),
       {:error, {:invalid_option, :max_sentences_per_epoch}}}
    ])

    for value <- [0, 1], do: assert({:ok, _} = NMEA.accumulator(max_sentences_per_epoch: value))
    assert NMEA.accumulator(max_sentences_per_epoch: -5) == {:error, {:invalid_option, :max_sentences_per_epoch}}
  end

  defp svn_refusal(value) when is_integer(value), do: ~r/svn out of range for u16/
  defp svn_refusal(_value), do: ~r/svn is not an integer/

  # --- messages -------------------------------------------------------------

  defp get(value, []), do: value
  defp get(list, [index | path]) when is_integer(index), do: list |> Enum.at(index) |> get(path)
  defp get(map, [key | path]), do: map |> Map.fetch!(key) |> get(path)

  defp put(_value, [], new), do: new
  defp put(list, [index | path], new) when is_integer(index), do: List.update_at(list, index, &put(&1, path, new))
  defp put(map, [key | path], new), do: Map.update!(map, key, &put(&1, path, new))

  defp has_message do
    %HAS.Message{
      header: %HAS.Header{
        toh_s: 120,
        mask: true,
        orbit: true,
        clock_full_set: true,
        clock_subset: false,
        code_bias: true,
        phase_bias: true,
        reserved: 0,
        mask_id: 3,
        iod_set_id: 7
      },
      mask: %HAS.MaskBlock{
        systems: [%HAS.GnssMask{system: :gps, satellites: [1], signals: [0], cell_mask: nil, nav_message: 0}],
        reserved: 0
      },
      orbit: %HAS.OrbitBlock{
        validity_interval: 10,
        records: [
          %HAS.OrbitCorrection{sat: "G01", nav_message: 0, iode: 42, radial_m: 0.125, along_m: -0.24, cross_m: 0.16}
        ]
      },
      clock_full_set: %HAS.ClockBlock{
        validity_interval: 10,
        systems: [%HAS.ClockSystem{system: :gps, multiplier_index: 0}],
        records: [%HAS.ClockCorrection{sat: "G01", nav_message: 0, correction_m: 0.25, do_not_use: false}]
      },
      code_bias: %HAS.CodeBiasBlock{
        validity_interval: 10,
        records: [%HAS.CodeBias{sat: "G01", signal_id: 0, bias_m: -0.4}]
      },
      phase_bias: %HAS.PhaseBiasBlock{
        validity_interval: 10,
        records: [%HAS.PhaseBias{sat: "G01", signal_id: 0, bias_cycles: 0.25, discontinuity_indicator: 1}]
      }
    }
  end

  @scaled [:a_f1, :c_rs, :delta_n, :c_uc, :c_us, :c_ic, :c_is, :c_rc, :omega_dot, :idot]

  # Each message of navigation or station data: its type, its name in a refusal, valid fields
  # and the range of each field that is narrower than 64 bits.
  defp rtcm_messages do
    [
      {:gps_ephemeris, "GPS", gps_fields(),
       ranges(
         u8: [:satellite_id, :sv_accuracy, :code_on_l2, :iode, :sv_health],
         u16: [:week_number, :t_oc, :iodc, :t_oe],
         i16: [:a_f2, :t_gd],
         i32: [:a_f0 | @scaled]
       )},
      {:qzss_ephemeris, "QZSS", qzss_fields(),
       ranges(
         u8: [:satellite_id, :iode, :codes_on_l2, :ura, :sv_health],
         u16: [:t_oc, :t_oe, :week_number, :iodc],
         i16: [:a_f2, :t_gd],
         i32: [:a_f0 | @scaled]
       )},
      {:beidou_ephemeris, "BeiDou", beidou_fields(),
       ranges(
         u8: [:satellite_id, :sv_urai, :aode, :aodc],
         u16: [:week_number],
         u32: [:t_oc, :t_oe],
         i16: [:a_f2, :t_gd1, :t_gd2],
         i32: [:a_f0 | @scaled]
       )},
      {:galileo_fnav_ephemeris, "Galileo F/NAV", fnav_fields(),
       ranges(
         u8: [:satellite_id, :sisa, :e5a_signal_health, :reserved],
         u16: [:week_number, :iod_nav, :t_oc, :t_oe],
         i16: [:a_f2, :bgd_e5a_e1],
         i32: @scaled
       )},
      {:galileo_inav_ephemeris, "Galileo I/NAV", inav_fields(),
       ranges(
         u8: [:satellite_id, :sisa_index, :e5b_signal_health, :e1b_signal_health, :reserved],
         u16: [:week_number, :iod_nav, :t_oc, :t_oe],
         i16: [:a_f2, :bgd_e5a_e1, :bgd_e5b_e1],
         i32: @scaled
       )},
      {:station_coordinates, "station coordinates", station_fields(),
       ranges(
         u8: [:itrf_realization_year, :quarter_cycle_indicator],
         u16: [:message_number, :reference_station_id, :antenna_height]
       )},
      {:antenna_descriptor, "antenna descriptor", antenna_fields(),
       ranges(u8: [:antenna_setup_id], u16: [:message_number, :reference_station_id])}
    ]
  end

  defp rtcm_refusal(label, field, value) when not is_integer(value),
    do: "RTCM #{label} #{field} #{inspect(value)} is not valid"

  defp rtcm_refusal(_label, :satellite_id, value), do: "RTCM satellite id #{value} is outside 0..=255"
  defp rtcm_refusal(label, field, value), do: "RTCM #{label} #{field} #{value} is out of range"

  defp ranges(fields) do
    limits = %{u8: @u8, u16: @u16, u32: @u32, i16: @i16, i32: @i32}
    for {type, names} <- fields, name <- names, do: {name, limits[type]}
  end

  defp gps_fields do
    %{
      satellite_id: 5,
      week_number: 100,
      sv_accuracy: 1,
      code_on_l2: 1,
      idot: 1,
      iode: 1,
      t_oc: 1,
      a_f2: 1,
      a_f1: 1,
      a_f0: 1,
      iodc: 1,
      c_rs: 1,
      delta_n: 1,
      m0: 1,
      c_uc: 1,
      eccentricity: 1,
      c_us: 1,
      sqrt_a: 1,
      t_oe: 1,
      c_ic: 1,
      omega0: 1,
      c_is: 1,
      i0: 1,
      c_rc: 1,
      omega: 1,
      omega_dot: 1,
      t_gd: 1,
      sv_health: 1,
      l2_p_data_flag: false,
      fit_interval: false,
      trailing_bits: []
    }
  end

  defp qzss_fields do
    %{
      satellite_id: 3,
      t_oc: 7200,
      a_f2: 1,
      a_f1: 1,
      a_f0: 23_456,
      iode: 11,
      c_rs: 1,
      delta_n: 1,
      m0: 1,
      c_uc: 1,
      eccentricity: 1,
      c_us: 1,
      sqrt_a: 2_702_336_448,
      t_oe: 3600,
      c_ic: 1,
      omega0: 1,
      c_is: 1,
      i0: 1,
      c_rc: 1,
      omega: 1,
      omega_dot: 1,
      idot: 1,
      codes_on_l2: 1,
      week_number: 123,
      ura: 1,
      sv_health: 1,
      t_gd: 1,
      iodc: 1,
      fit_interval: false,
      trailing_bits: []
    }
  end

  defp beidou_fields do
    %{
      satellite_id: 19,
      week_number: 902,
      sv_urai: 1,
      idot: 1,
      aode: 17,
      t_oc: 12_000,
      a_f2: -3,
      a_f1: 12_345,
      a_f0: -45_678,
      aodc: 12,
      c_rs: -1000,
      delta_n: 100,
      m0: 1000,
      c_uc: -50,
      eccentricity: 4_459_564,
      c_us: 51,
      sqrt_a: 2_852_448_983,
      t_oe: 12_000,
      c_ic: -5,
      omega0: 1000,
      c_is: 6,
      i0: 1000,
      c_rc: 100,
      omega: 1000,
      omega_dot: -100,
      t_gd1: 5,
      t_gd2: 7,
      sv_health: false,
      trailing_bits: []
    }
  end

  defp fnav_fields do
    %{
      satellite_id: 12,
      week_number: 1402,
      iod_nav: 7,
      sisa: 42,
      idot: 434,
      t_oc: 5150,
      a_f2: 0,
      a_f1: -151,
      a_f0: -471_483,
      c_rs: -791,
      delta_n: 9274,
      m0: 1_630_831_142,
      c_uc: -707,
      eccentricity: 4_459_564,
      c_us: 3342,
      sqrt_a: 2_852_448_983,
      t_oe: 5150,
      c_ic: -5,
      omega0: 2_118_450_828,
      c_is: -11,
      i0: 662_506_241,
      c_rc: 6692,
      omega: 372_867_071,
      omega_dot: -15_832,
      bgd_e5a_e1: 5,
      e5a_signal_health: 0,
      e5a_data_validity: false,
      reserved: 0,
      trailing_bits: []
    }
  end

  defp inav_fields do
    %{
      satellite_id: 3,
      week_number: 1402,
      iod_nav: 7,
      sisa_index: 107,
      idot: 434,
      t_oc: 5150,
      a_f2: 0,
      a_f1: -151,
      a_f0: -471_483,
      c_rs: -791,
      delta_n: 9274,
      m0: 1_630_831_142,
      c_uc: -707,
      eccentricity: 4_459_564,
      c_us: 3342,
      sqrt_a: 2_852_448_983,
      t_oe: 5150,
      c_ic: -5,
      omega0: 2_118_450_828,
      c_is: -11,
      i0: 662_506_241,
      c_rc: 6692,
      omega: 372_867_071,
      omega_dot: -15_832,
      bgd_e5a_e1: 5,
      bgd_e5b_e1: 7,
      e5b_signal_health: 0,
      e5b_data_validity: false,
      e1b_signal_health: 0,
      e1b_data_validity: false,
      reserved: 0,
      trailing_bits: []
    }
  end

  defp station_fields do
    %{
      message_number: 1006,
      reference_station_id: 2003,
      itrf_realization_year: 0,
      gps_indicator: true,
      glonass_indicator: true,
      galileo_indicator: false,
      reference_station_indicator: false,
      ecef_x: 11_446_021_400,
      single_receiver_oscillator: false,
      reserved: false,
      ecef_y: -7_415_136_500,
      quarter_cycle_indicator: 0,
      ecef_z: 12_602_528_900,
      antenna_height: 15_000,
      trailing_bits: []
    }
  end

  defp antenna_fields do
    %{
      message_number: 1007,
      reference_station_id: 2003,
      antenna_descriptor: "ANTENNA",
      antenna_setup_id: 1,
      antenna_serial_number: nil,
      receiver_type: nil,
      receiver_firmware_version: nil,
      receiver_serial_number: nil,
      trailing_bits: []
    }
  end
end
