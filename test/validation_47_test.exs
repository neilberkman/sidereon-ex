defmodule Sidereon.Validation47Test do
  use ExUnit.Case, async: true

  import Bitwise

  alias Sidereon.Astro.Almanac, as: AstroAlmanac
  alias Sidereon.Conjunction
  alias Sidereon.EOP
  alias Sidereon.EOP.{C04ConversionOptions, EopFileError, FinalsConversionOptions, FinalsTable}
  alias Sidereon.GNSS.Almanac, as: GnssAlmanac
  alias Sidereon.GNSS.Almanac.AlmanacError
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.IgsErp
  alias Sidereon.GNSS.IgsErp.ErpError
  alias Sidereon.GNSS.NMEA
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError
  alias Sidereon.ILS
  alias Sidereon.ILS.LambdaSearchOptions
  alias Sidereon.LeastSquares
  alias Sidereon.LeastSquares.{BvlsOptions, NnlsOptions, QpOptions}

  @eop_dir Path.expand("fixtures/eop", __DIR__)
  @almanac_dir Path.expand("fixtures/gnss_almanac", __DIR__)
  @igs_erp_dir Path.expand("fixtures/igs_erp", __DIR__)

  describe "LeastSquares option validation, row mismatch, and non-finite/range errors" do
    test "refuses cross-mode and unknown options across BVLS, NNLS, QP, TRF, and step helpers" do
      a = [[1.0, 2.0], [3.0, 4.0]]
      b = [1.0, 2.0]
      lb = [0.0, 0.0]
      ub = [5.0, 5.0]
      h = [[2.0, 0.0], [0.0, 2.0]]
      c = [-1.0, -1.0]

      assert {:error, {:invalid_argument, "options", _}} = LeastSquares.nnls_with_options(a, b, tol: 1.0e-12)
      assert {:error, {:invalid_argument, "options", _}} = LeastSquares.nnls_with_options(a, b, tolerance: 1.0e-12)
      assert {:error, {:invalid_argument, "options", _}} = LeastSquares.nnls_with_options(a, b, unknown: 1)

      assert_raise ArgumentError, fn -> NnlsOptions.new(tol: 1.0e-12) end
      assert_raise ArgumentError, fn -> BvlsOptions.new(tolerance: 1.0e-12) end
      assert_raise ArgumentError, fn -> BvlsOptions.new(max_steps: 5) end
      assert_raise ArgumentError, fn -> QpOptions.new(tol: 1.0e-12) end
      assert_raise ArgumentError, fn -> QpOptions.new(max_iter: 5) end

      assert {:error, {:invalid_argument, "options", _}} =
               LeastSquares.lsq_linear_bvls(a, b, lb, ub, tolerance: 1.0e-12)

      assert {:error, {:invalid_argument, "options", _}} =
               LeastSquares.lsq_linear_bvls(a, b, lb, ub, max_steps: 5)

      assert {:error, {:invalid_argument, "options", _}} =
               LeastSquares.solve_dense_qp(h, c, nil, nil, lb, ub, tol: 1.0e-12)

      assert {:error, {:invalid_argument, "options", _}} =
               LeastSquares.solve_dense_qp(h, c, nil, nil, lb, ub, max_iter: 5)

      assert {:error, {:invalid_option, :unknown_opt}} =
               LeastSquares.compute_absolute_step_2point([1.0], [1.0], unknown_opt: 1)

      spec = %{kind: :linear, a: a, b: b}
      assert {:error, {:invalid_option, :unknown_opt}} = LeastSquares.least_squares(spec, unknown_opt: 1)
      assert {:error, {:invalid_option, :unknown_opt}} = LeastSquares.least_squares_drop_one(spec, unknown_opt: 1)
    end

    test "refuses zero-column row-count mismatches in BVLS and NNLS" do
      assert {:error, {:invalid_argument, "a", "row count mismatch"}} =
               LeastSquares.lsq_linear_bvls([[], []], [1.0], [], [])

      assert {:error, {:invalid_argument, "a", "row count mismatch"}} =
               LeastSquares.lsq_linear_bvls([], [1.0], [], [])

      assert {:error, {:invalid_argument, "a", "row count mismatch"}} =
               LeastSquares.nnls([[], []], [1.0])

      assert {:error, {:invalid_argument, "a", "row count mismatch"}} =
               LeastSquares.nnls([], [1.0])
    end

    test "refuses ragged 2D vt matrices and nested lists in matrix arguments" do
      # Ragged / wrong-shape 2D vt in solve_lsq_trust_region_lmpar
      assert {:error, {:invalid_argument, "vt", _}} =
               LeastSquares.solve_lsq_trust_region_lmpar(2, 2, [1.0, 2.0], [1.0, 2.0], [[1.0, 2.0, 3.0], [4.0]], 1.0)

      assert {:error, {:invalid_argument, "vt", _}} =
               LeastSquares.solve_lsq_trust_region_lmpar(2, 2, [1.0, 2.0], [1.0, 2.0], [[1.0, 2.0, 3.0, 4.0]], 1.0)

      assert {:error, {:invalid_argument, "vt", _}} =
               LeastSquares.solve_lsq_trust_region_lmpar(2, 2, [1.0, 2.0], [1.0, 2.0], [[1.0, [2.0]], [3.0, 4.0]], 1.0)

      assert {:error, {:invalid_argument, "vt", _}} =
               LeastSquares.solve_lsq_trust_region_lmpar(2, 2, [1.0, 2.0], [1.0, 2.0], [1.0, [2.0], 3.0, 4.0], 1.0)

      # Valid rectangular (k = min(m, n) = 2, n = 3) 2D vt succeeds
      assert {:ok, {step, _alpha}} =
               LeastSquares.solve_lsq_trust_region_lmpar(
                 3,
                 2,
                 [1.0, 2.0],
                 [1.0, 2.0],
                 [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0]],
                 1.0
               )

      assert length(step) == 3

      # Arbitrarily nested lists in BVLS, NNLS, QP, and TRF linear specs
      assert {:error, {:invalid_argument, "a", _}} =
               LeastSquares.lsq_linear_bvls([[[1.0, 2.0], []]], [1.0], [0.0, 0.0], [2.0, 2.0])

      assert {:error, {:invalid_argument, "a", _}} =
               LeastSquares.lsq_linear_bvls([[[1.0]]], [1.0], [0.0], [2.0])

      assert {:error, {:invalid_argument, "a", _}} =
               LeastSquares.nnls([[[1.0]]], [1.0])

      assert {:error, {:invalid_argument, "h", _}} =
               LeastSquares.solve_dense_qp([[[2.0]]], [-2.0], nil, nil, [0.0], [2.0])

      assert {:error, {:invalid_argument, "eq", _}} =
               LeastSquares.solve_dense_qp([[2.0]], [-2.0], {[[[1.0]]], [1.0]}, nil, [0.0], [2.0])

      assert {:error, {:invalid_argument, "ineq", _}} =
               LeastSquares.solve_dense_qp([[2.0]], [-2.0], nil, {[[[1.0]]], [1.0]}, [0.0], [2.0])

      assert {:error, {:invalid_argument, "a", _}} =
               LeastSquares.least_squares(%{kind: :linear, a: [[[1.0]]], b: [1.0]})

      assert {:error, {:invalid_argument, "a", _}} =
               LeastSquares.least_squares_drop_one(%{kind: :linear, a: [[[1.0]], [[1.0]]], b: [1.0, 2.0]})
    end

    test "returns typed errors on non-finite inputs and integers exceeding usize range" do
      huge = 1 <<< 100

      assert {:error, {:invalid_argument, "c", _}} =
               LeastSquares.solve_dense_qp([[2.0]], [:nan], nil, nil, [:neg_infinity], [:infinity])

      assert {:error, {:invalid_argument, "c", _}} =
               LeastSquares.solve_dense_qp([[2.0]], [:infinity], nil, nil, [:neg_infinity], [:infinity])

      assert {:error, {:invalid_argument, "max_steps", _}} =
               LeastSquares.solve_dense_qp([[2.0]], [0.0], nil, nil, [:neg_infinity], [:infinity], max_steps: huge)

      assert {:error, {:invalid_argument, "max_iter", _}} =
               LeastSquares.lsq_linear_bvls([[1.0]], [1.0], [0.0], [1.0], max_iter: huge)

      assert {:error, {:invalid_argument, "max_iter", _}} =
               LeastSquares.nnls_with_options([[1.0]], [1.0], max_iter: huge)

      assert {:error, {:invalid_argument, "x0", _}} = LeastSquares.compute_absolute_step_2point([:nan], [0.0])
      assert {:error, {:invalid_argument, "f0", _}} = LeastSquares.compute_absolute_step_2point([0.0], [:infinity])

      assert {:error, {:invalid_argument, "uf", _}} =
               LeastSquares.solve_lsq_trust_region_lmpar(1, 1, [:nan], [1.0], [[1.0]], 1.0, 0.0)

      assert {:error, {:invalid_argument, "s", _}} =
               LeastSquares.solve_lsq_trust_region_lmpar(1, 1, [1.0], [:infinity], [[1.0]], 1.0, 0.0)

      assert {:error, {:invalid_argument, "vt", _}} =
               LeastSquares.solve_lsq_trust_region_lmpar(1, 1, [1.0], [1.0], [[:nan]], 1.0, 0.0)

      assert {:error, {:invalid_argument, "delta", _}} =
               LeastSquares.solve_lsq_trust_region_lmpar(1, 1, [1.0], [1.0], [[1.0]], :nan, 0.0)

      assert {:error, {:invalid_argument, "initial_alpha", _}} =
               LeastSquares.solve_lsq_trust_region_lmpar(1, 1, [1.0], [1.0], [[1.0]], 1.0, :infinity)

      assert {:error, {:invalid_argument, "x0", _}} =
               LeastSquares.least_squares(%{kind: :linear, a: [[1.0]], b: [1.0]}, x0: [:nan])
    end
  end

  describe "ILS, Conjunction, Broadcast, SBAS, Astro.Almanac, and NMEA option validation" do
    test "ILS refuses unknown option keys" do
      assert_raise ArgumentError, fn -> LambdaSearchOptions.new(max_iterations: 1) end

      assert {:error, {:invalid_option, :max_iterations}} =
               ILS.lambda_ils_search_with_options([1.2, -2.7], [[4.0, 1.0], [1.0, 3.0]], 3.0, max_iterations: 1)
    end

    test "Conjunction catalog screening refuses false max_grid_memory_bytes and non-keyword options" do
      start_jd = {2_458_303.0, 0.0}
      end_jd = {2_458_303.0, 0.1}

      assert {:error, {:invalid_option, :max_grid_memory_bytes}} =
               Conjunction.screen_tca_catalog_serial([], start_jd, end_jd, 30.0, max_grid_memory_bytes: false)

      assert {:error, {:invalid_option, :options}} =
               Conjunction.screen_tca_catalog_serial([], start_jd, end_jd, 30.0, %{})

      assert {:error, {:invalid_option, :options}} =
               Conjunction.screen_tca_catalog_serial([], start_jd, end_jd, 30.0, [:not_kw])
    end

    test "Broadcast.parse, SBAS.IonoGrid.new, and Astro.Almanac *_jd refuse unknown options" do
      assert {:error, {:invalid_option, :unknown_opt}} = Broadcast.parse("", unknown_opt: true)
      assert {:error, {:invalid_option, :unknown_opt}} = IonoGrid.new([], 1, unknown_opt: true)

      assert {:error, {:invalid_option, :unknown_opt}} =
               AstroAlmanac.seasons_jd(:tt, {{2_460_676.5, 0.0}, {2_460_700.5, 0.0}}, unknown_opt: 1)
    end

    test "NMEA writers refuse unknown fields, conflicting aliases, and invalid ROT status without raising" do
      assert {:error, _} = NMEA.write_rot("AP", rate_of_turn_deg_min: 0.01, status: :invalid)
      assert {:error, _} = NMEA.write_hdt("GP", heading_true_deg: 10.0, unknown_field: 1)
      assert {:error, _} = NMEA.write_ths("GN", heading_true_deg: 10.0, unknown_field: 1)
      assert {:error, _} = NMEA.write_vtg("GP", speed_kn: 5.0, unknown_field: 1)
      assert {:error, _} = NMEA.write_gns("GN", unknown_field: 1)

      assert {:error, msg} = NMEA.write_gns("GN", time: "120000.00", time_seconds_of_day: 43_200.0)
      assert msg =~ "conflicting"

      assert {:error, msg} = NMEA.write_gns("GN", latitude: %{degrees: 10.0}, latitude_deg: 10.0)
      assert msg =~ "conflicting"

      assert {:error, msg} = NMEA.write_gns("GN", longitude: %{degrees: 10.0}, longitude_deg: 10.0)
      assert msg =~ "conflicting"

      assert {:error, msg} = NMEA.write_gst("GN", time: "181141.00", time_seconds_of_day: 65_501.0)
      assert msg =~ "conflicting"

      assert {:error, msg} =
               NMEA.write_proprietary(talker: "PUBX", fields: ["00"], checksum: :valid, include_checksum: false)

      assert msg =~ "conflicting"
    end
  end

  describe "EOP, Almanac, and IgsErp typed error contracts" do
    test "EOP refuses cross-mode options, negative row indices, and returns typed FrameTransformError on table errors" do
      {:ok, finals} = Path.join(@eop_dir, "finals2000A_all_excerpt.txt") |> File.read!() |> EOP.parse_finals2000a()
      {:ok, c04} = Path.join(@eop_dir, "eopc04_20_excerpt.txt") |> File.read!() |> EOP.parse_eop_20_c04()
      {:ok, leap_list} = Path.join(@eop_dir, "iers_leap-seconds.list") |> File.read!() |> EOP.parse_leap_seconds_list()
      {:ok, ut1} = FinalsTable.to_ut1_entries(finals)
      {:ok, tables} = EOP.time_tables_new(leap_list, ut1)

      assert {:error, %EopFileError{kind: :conversion}} =
               EOP.finals_to_iers2010_samples(finals, %C04ConversionOptions{})

      assert {:error, %EopFileError{kind: :conversion}} =
               EOP.c04_to_iers2010_samples(c04, %FinalsConversionOptions{})

      assert {:error, %EopFileError{kind: :index_out_of_range}} = EOP.finals_row_at(finals, -1)
      assert {:error, %EopFileError{kind: :index_out_of_range}} = EOP.c04_row_at(c04, -1)
      assert {:error, %EopFileError{kind: :index_out_of_range}} = EOP.finals_row_resolved(finals, -1)

      assert {:error, %FrameTransformError{}} = EOP.time_tables_new([], [])

      assert {:error, %FrameTransformError{}} =
               EOP.time_scales_from_utc_with_tables(tables, 1900, 1, 1, 0, 0, 0.0, :strict)

      assert {:error, %FrameTransformError{}} =
               EOP.time_scales_from_scale_validated_with_tables(tables, :bad_scale, 2024, 1, 1, 0, 0, 0.0, :strict)
    end

    test "Almanac and IgsErp return typed errors on non-keyword options and bad policy terms" do
      yuma_bytes = Path.join(@almanac_dir, "navcen_2026_w402.alm") |> File.read!()
      {:ok, yuma} = GnssAlmanac.parse_yuma_with_reference_week(yuma_bytes, 2400)

      assert {:error, %AlmanacError{}} = GnssAlmanac.parse_yuma_with_reference_week(yuma_bytes, 2400, %{})
      assert {:error, %AlmanacError{}} = GnssAlmanac.parse_yuma_with_reference_week(yuma_bytes, 2400, [:bad])
      assert {:error, %AlmanacError{}} = GnssAlmanac.to_yuma(yuma, %{})

      {:ok, igs} =
        Path.join(@igs_erp_dir, "IGS0OPSFIN_20240350000_07D_01D_ERP.ERP")
        |> File.read!()
        |> IgsErp.parse()

      assert {:error, %ErpError{kind: :invalid_input}} = IgsErp.to_iers2010_provider(igs, "bad")
      assert {:error, %ErpError{kind: :invalid_input}} = IgsErp.to_iers2010_eop_samples(igs, "bad")

      assert {:error, %ErpError{kind: :invalid_input}} =
               IgsErp.evaluate_with_options(igs, ~U[2024-02-05 00:00:00Z], %{})

      assert {:error, %ErpError{kind: :invalid_input}} =
               IgsErp.evaluate_with_options(igs, ~U[2024-02-05 00:00:00Z], [:bad])
    end
  end
end
