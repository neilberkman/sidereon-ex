defmodule Sidereon.GNSS.SBASTypedMessageTest do
  @moduledoc """
  Typed SBAS messages back into their bits, the state of a GEO from its navigation
  message, the PRNs, the sigmas of the error budget and the unusable grid points.
  """
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SBAS.DegradationParams
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.SBAS.Message

  @types [0, 1, 2, 3, 4, 5, 6, 7, 9, 12, 17, 18, 24, 25, 26, 63]

  # The block of a message type whose 212 bits come from a stated seed.
  defp block(type, seed, pad \\ 0) do
    <<bits::bitstring-size(212), _::bitstring>> = :crypto.hash(:sha256, <<type, seed>>)
    <<0x53, type::6, bits::bitstring, pad::6>>
  end

  defp decoded(type) do
    0..200
    |> Stream.map(&block(type, &1))
    |> Stream.map(&{&1, SBAS.decode(&1)})
    |> Stream.filter(&match?({_bytes, {:ok, _}}, &1))
    |> Enum.take(8)
  end

  test "a decoded message of every kind is written as the bits that it was read from" do
    kinds =
      for type <- @types do
        messages = decoded(type)
        assert length(messages) == 8, "type #{type}: #{inspect(SBAS.decode(block(type, 0)))}"

        for {bytes, {:ok, message}} <- messages do
          assert {:ok, ^bytes, []} = SBAS.encode(message)
          assert {:ok, framed, []} = SBAS.encode(message, form: :framed_250)
          assert {:ok, ^message} = SBAS.decode(framed, :framed_250)
        end

        messages |> hd() |> elem(1) |> elem(1) |> Map.fetch!(:kind)
      end

    assert kinds |> Enum.uniq() |> length() == 13
  end

  test "the padding bits of a block are written as stated" do
    bytes = block(2, 1, 0b101101)
    assert {:ok, message, %{pad_bits: 0b101101}} = SBAS.decode_with_policy(bytes, :body_226, :lenient)
    assert {:ok, ^bytes, _} = SBAS.encode(message, pad_bits: 0b101101)
    assert {:error, {:invalid_option, :pad_bits}} = SBAS.encode(message, pad_bits: 64)
  end

  test "a message made by hand states the fields of its kind" do
    prc = List.duplicate(8, 13)
    message = %Message{kind: :fast_corrections, message_type: 2, preamble: 0x9A, payload: fast(prc)}
    assert {:ok, bytes, []} = SBAS.encode(message)
    assert {:ok, %Message{kind: :fast_corrections, payload: %{prc: ^prc}}} = SBAS.decode(bytes)

    assert {:error, {:missing_field, :iodf}} = SBAS.encode(%{message | payload: Map.delete(fast(prc), :iodf)})
    assert {:error, {:invalid_field, :iodq}} = SBAS.encode(%{message | payload: Map.put(fast(prc), :iodq, 1)})
    assert {:error, {:invalid_field, :mask}} = SBAS.encode(%{message | payload: Map.put(fast(prc), :mask, [true])})
    assert {:error, {:invalid_field, :prc}} = SBAS.encode(%{message | payload: fast([1, 2])})
    assert {:error, {:invalid_field, :kind}} = SBAS.encode(%{message | kind: :other})
    assert {:error, {:invalid_field, :message_type}} = SBAS.encode(%{message | message_type: 64})
    assert {:error, _} = SBAS.encode(%{message | payload: fast([4000 | tl(prc)])})
    assert {:error, _} = SBAS.encode(%{message | message_type: 9})
    assert {:error, {:sbas_encode_error, %{variant: "unrecognized_preamble"}}} = SBAS.encode(%{message | preamble: 1})
    assert {:ok, _, [_departure]} = SBAS.encode(%{message | preamble: 1}, policy: :lenient)
  end

  defp fast(prc), do: %{iodf: 1, iodp: 2, prc: prc, udrei: List.duplicate(5, 13)}

  test "a satellite and its PRN" do
    for prn <- 120..158 do
      satellite = "S#{prn - 100}"
      assert {:ok, ^satellite} = SBAS.prn_to_satellite(prn)
      assert {:ok, ^prn} = SBAS.satellite_to_prn(satellite)
    end

    for prn <- [119, 159, 20, -1, nil], do: assert({:error, {:invalid_field, :prn}} = SBAS.prn_to_satellite(prn))

    for satellite <- ["S01", "G05", "", nil],
        do: assert({:error, {:invalid_field, :satellite_id}} = SBAS.satellite_to_prn(satellite))
  end

  test "the sigmas of the error budget are those of DO-229" do
    elevation = :math.pi() / 6
    sine = :math.sin(elevation)

    assert_in_delta SBAS.sigma_tropo_m(elevation), 0.12 * 1.001 / :math.sqrt(0.002001 + sine * sine), 1.0e-12
    assert_in_delta SBAS.sigma_air_multipath_m(elevation), 0.13 + 0.53 * :math.exp(-3.0), 1.0e-12
    ratio = 6378.1363 * :math.cos(elevation) / (6378.1363 + 350.0)
    assert_in_delta SBAS.obliquity_factor(elevation), 1 / :math.sqrt(1 - ratio * ratio), 1.0e-9
    assert SBAS.sigma_tropo_m(:none) == nil

    none = DegradationParams.none()
    assert_in_delta SBAS.sigma_flt_m(5, none), :math.sqrt(SBAS.udre_variance_m2_for_udrei(5)), 1.0e-12
    assert SBAS.sigma_flt_m(14, none) == nil
    assert SBAS.sigma_flt_m(-1, none) == nil
  end

  test "the state of a GEO moves by the terms of its message" do
    payload = %{
      time_of_day_s: 0,
      ura: 2,
      x_m: 500_000_000,
      y_m: 0,
      z_m: 5,
      x_rate_m_s: 1600,
      y_rate_m_s: 0,
      z_rate_m_s: -250,
      x_accel_m_s2: 0,
      y_accel_m_s2: 160,
      z_accel_m_s2: 0,
      a_gf0_s: 4,
      a_gf1_s_s: 1,
      reserved: [{0, 8}]
    }

    store = store([%Message{kind: :geo_nav, message_type: 9, preamble: 0x53, payload: payload}])
    assert {:ok, %{ura_index: 2, t0_j2000_s: t0} = geo} = SBAS.geo_nav(store, "S120")
    assert {:ok, ^geo} = SBAS.geo_nav(store, "S20")

    assert {:ok, %{position_ecef_m: {x, y, z}, clock_s: clock}} = SBAS.geo_state(geo, t0 + 10)
    assert_in_delta x, 40_000_010.0, 1.0e-6
    assert_in_delta y, 0.1, 1.0e-12
    assert_in_delta z, -8.0, 1.0e-12
    assert_in_delta clock, 4 / 2 ** 31 + 10 / 2 ** 40, 1.0e-18

    assert {:error, _} = SBAS.geo_state(geo, :now)
    assert {:error, _} = SBAS.geo_state(%{}, t0)
  end

  # A store of messages that a GEO sends in this order from the start of a day on.
  defp store(messages) do
    messages
    |> Enum.with_index(fn message, second ->
      {:ok, bytes, []} = SBAS.encode(message)
      {:binary.bin_to_list(bytes), :body_226, "S120", :gpst, 2111, 345_600 + second}
    end)
    |> SBAS.store_from_messages!()
  end

  test "a grid tells its unusable points" do
    mask = for index <- 1..201, do: index in 1..4
    delay = &%{vertical_delay: &1, givei: &2}
    entries = [delay.(16, 5), delay.(511, 5), delay.(8, 15), delay.(24, 5)] ++ List.duplicate(delay.(0, 0), 11)

    {:ok, grid} =
      [
        %Message{
          kind: :igp_mask,
          message_type: 18,
          preamble: 0x53,
          payload: %{band_number: 3, iodi: 1, mask: mask, reserved: [{0, 4}, {0, 1}]}
        },
        %Message{
          kind: :iono_delays,
          message_type: 26,
          preamble: 0x9A,
          payload: %{band_number: 3, block_id: 0, iodi: 1, entries: entries, reserved: [{0, 7}]}
        }
      ]
      |> store()
      |> IonoGrid.from_store("S120")

    info = IonoGrid.info(grid)
    assert length(info.igps) == 2

    assert [
             %{vertical_delay: 511, givei: 5, reason: :do_not_use, latitude_deg: first, longitude_deg: longitude},
             %{vertical_delay: 8, givei: 15, reason: :not_monitored, latitude_deg: second, longitude_deg: longitude}
           ] = Enum.sort_by(info.unavailable_igps, & &1.latitude_deg)

    assert first < second
  end

  test "the variance at a pierce point" do
    point = fn latitude, longitude, variance ->
      %{
        latitude_deg: latitude,
        longitude_deg: longitude,
        vertical_delay_m: 2.0,
        give_variance_m2: variance,
        t0_j2000_s: 0.0
      }
    end

    points = [point.(40.0, 0.0, 1.0), point.(45.0, 0.0, 1.0), point.(40.0, 5.0, 3.0), point.(45.0, 5.0, 3.0)]
    {:ok, grid} = IonoGrid.new(points, 0)

    assert {:ok, 2.0} = IonoGrid.variance_at_ipp(grid, 42.5, 2.5)
    assert {:ok, nil} = IonoGrid.variance_at_ipp(grid, -10, 100)
    assert {:error, _} = IonoGrid.variance_at_ipp(grid, nil, 0)
    assert %{unavailable_igps: []} = IonoGrid.info(grid)
  end
end
