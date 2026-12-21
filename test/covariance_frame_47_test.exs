defmodule Sidereon.CovarianceFrame47Test do
  use ExUnit.Case, async: true

  alias Sidereon.Conjunction
  alias Sidereon.Coordinates
  alias Sidereon.EOP.TimeScales
  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError
  alias Sidereon.Test.CoreGolden

  setup_all do
    %{golden: CoreGolden.load("covariance_frame_47.json")}
  end

  defp assert_mat3_tuples_bits(actual_rows, expected_hex_rows) do
    assert length(actual_rows) == 3

    Enum.zip(actual_rows, expected_hex_rows)
    |> Enum.each(fn {{a0, a1, a2}, [e0, e1, e2]} ->
      assert CoreGolden.bits(a0) == CoreGolden.bits(e0)
      assert CoreGolden.bits(a1) == CoreGolden.bits(e1)
      assert CoreGolden.bits(a2) == CoreGolden.bits(e2)
    end)
  end

  defp assert_mat3_lists_bits(actual_rows, expected_hex_rows) do
    assert length(actual_rows) == 3

    Enum.zip(actual_rows, expected_hex_rows)
    |> Enum.each(fn {actual_row, expected_row} ->
      assert length(actual_row) == 3

      Enum.zip(actual_row, expected_row)
      |> Enum.each(fn {a, e} ->
        assert CoreGolden.bits(a) == CoreGolden.bits(e)
      end)
    end)
  end

  test "Coordinates.teme_to_gcrs_matrix matches core bits for datetimes and TimeScales", %{golden: golden} do
    dt = ~U[2020-07-02 17:28:42Z]
    {:ok, r_dt} = Coordinates.teme_to_gcrs_matrix(dt)
    assert_mat3_tuples_bits(r_dt, golden["teme_to_gcrs_matrix_utc"])

    # Non-UTC offset DateTime maps to the exact same matrix
    shifted = %{DateTime.add(dt, -14_400, :second) | utc_offset: -14_400, time_zone: "Etc/GMT+4"}
    assert {:ok, ^r_dt} = Coordinates.teme_to_gcrs_matrix(shifted)

    # NaiveDateTime and civil tuple
    assert {:ok, ^r_dt} = Coordinates.teme_to_gcrs_matrix(~N[2020-07-02 17:28:42])
    assert {:ok, ^r_dt} = Coordinates.teme_to_gcrs_matrix({{2020, 7, 2}, {17, 28, 42}})

    # Direct TimeScales input
    ts_json = golden["ts_tt"]

    ts = %TimeScales{
      jd_whole: CoreGolden.f(ts_json["jd_whole"]),
      ut1_fraction: CoreGolden.f(ts_json["ut1_fraction"]),
      tt_fraction: CoreGolden.f(ts_json["tt_fraction"]),
      tdb_fraction: CoreGolden.f(ts_json["tdb_fraction"]),
      jd_ut1: CoreGolden.f(ts_json["jd_ut1"]),
      jd_tt: CoreGolden.f(ts_json["jd_tt"]),
      jd_tdb: CoreGolden.f(ts_json["jd_tdb"]),
      ut1_degraded: nil
    }

    {:ok, r_ts} = Coordinates.teme_to_gcrs_matrix(ts)
    assert_mat3_tuples_bits(r_ts, golden["teme_to_gcrs_matrix_tt"])

    # Invalid inputs return typed FrameTransformError
    assert {:error, %FrameTransformError{kind: :invalid_input}} = Coordinates.teme_to_gcrs_matrix(:not_a_datetime)
    assert {:error, %FrameTransformError{kind: :invalid_input}} = Coordinates.teme_to_gcrs_matrix(%URI{})
    assert {:error, %FrameTransformError{}} = Coordinates.teme_to_gcrs_matrix({{2020, 2, 30}, {0, 0, 0}})
    assert {:error, %FrameTransformError{}} = Coordinates.teme_to_gcrs_matrix(~U[1950-01-01 00:00:00Z])

    assert {:error, %FrameTransformError{kind: :invalid_input}} =
             Coordinates.teme_to_gcrs_matrix(%{ts | jd_whole: :nan})
  end

  test "Conjunction.teme_to_gcrs_position_covariance matches core bits and refuses bad inputs", %{golden: golden} do
    cov_teme = CoreGolden.f(golden["cov_teme"])
    [jd_whole, jd_fraction] = CoreGolden.f(golden["tca_jd"])

    {:ok, cov_gcrs} = Conjunction.teme_to_gcrs_position_covariance(cov_teme, {jd_whole, jd_fraction})
    assert_mat3_lists_bits(cov_gcrs, golden["cov_gcrs"])

    # Root delegate and candidate-map form produce identical bits
    assert {:ok, ^cov_gcrs} = Sidereon.teme_to_gcrs_position_covariance(cov_teme, {jd_whole, jd_fraction})

    assert {:ok, ^cov_gcrs} =
             Conjunction.teme_to_gcrs_position_covariance(cov_teme, %{
               tca_time_jd_whole: jd_whole,
               tca_time_jd_fraction: jd_fraction
             })

    # Error paths
    assert {:error, {:invalid_matrix, :covariance_teme_km2}} =
             Conjunction.teme_to_gcrs_position_covariance([[1.0, 2.0]], {jd_whole, jd_fraction})

    assert {:error, {:invalid_matrix, :covariance_teme_km2}} =
             Conjunction.teme_to_gcrs_position_covariance(
               [[:nan, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]],
               {jd_whole, jd_fraction}
             )

    assert {:error, {:invalid_split_jd, :bad_time}} =
             Conjunction.teme_to_gcrs_position_covariance(cov_teme, :bad_time)

    assert {:error, msg} = Conjunction.teme_to_gcrs_position_covariance(cov_teme, {1.0e12, 0.0})
    assert is_binary(msg)
  end
end
