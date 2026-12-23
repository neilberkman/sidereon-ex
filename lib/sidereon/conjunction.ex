defmodule Sidereon.Conjunction do
  @moduledoc """
  Time-of-closest-approach and conjunction screening helpers.

  Both `:coarse_step_seconds` and `:time_tolerance_seconds` default to `0.0`,
  selecting Skyfield 1.54 TEME range minima. Setting either option to a
  positive value selects the fixed-step scan (where `0.0` for the other option
  uses the core fixed-step default: `60.0` s step or `1.0e-3` s tolerance).
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.Elements
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.SGP4
  alias Sidereon.Validation.{Numbers, Options, Terms}

  @find_tca_conjunctions_keys [
    :coarse_step_seconds,
    :method,
    :primary_covariance_km2,
    :secondary_covariance_km2,
    :time_tolerance_seconds
  ]

  @type split_jd :: {number(), number()}
  @type vec3 :: {float(), float(), float()}
  @type tle_pair :: {String.t(), String.t()}
  @type tca_candidate :: %{
          tca_time_jd_whole: float(),
          tca_time_jd_fraction: float(),
          tca_time_jd: float(),
          tca_seconds_since_window_start: float(),
          miss_distance_km: float(),
          relative_position_km: vec3(),
          relative_velocity_km_s: vec3()
        }
  @type tca_conjunction :: %{
          candidate: tca_candidate(),
          pc: float(),
          miss_km: float(),
          relative_speed_km_s: float(),
          sigma_x_km: float(),
          sigma_z_km: float()
        }

  defmodule TcaCatalogEntry do
    @moduledoc """
    One named satellite entry in an all-against-all TCA catalog screen.

    `elements` may be a `%Sidereon.Elements{}` struct or a `{line1, line2}` TLE
    line pair. `opsmode` is `:improved` or
    `:afspc`; `nil`, the default, takes the default of `sidereon-core`, `:improved`.
    """
    @enforce_keys [:name, :elements]
    defstruct [:name, :elements, :opsmode]

    @type t :: %__MODULE__{
            name: String.t(),
            elements: Sidereon.Elements.t() | {String.t(), String.t()},
            opsmode: :improved | :afspc | nil
          }
  end

  defmodule TcaCatalogScreeningOptions do
    @moduledoc """
    Configuration for `screen_tca_catalog_serial/4` and
    `screen_tca_catalog_parallel/4`.

    A field left at `nil` takes the default of `sidereon-core`:
    `coarse_step_seconds` `0.0`, `time_tolerance_seconds` `0.0`.
    """
    defstruct coarse_step_seconds: nil,
              time_tolerance_seconds: nil,
              max_grid_memory_bytes: nil

    @type t :: %__MODULE__{
            coarse_step_seconds: float() | nil,
            time_tolerance_seconds: float() | nil,
            max_grid_memory_bytes: pos_integer() | nil
          }
  end

  defmodule TcaCatalogHit do
    @moduledoc "One close approach reported by an all-against-all catalog screen (`primary_index < secondary_index`)."
    @enforce_keys [:primary_index, :primary_name, :secondary_index, :secondary_name, :candidate]
    defstruct [:primary_index, :primary_name, :secondary_index, :secondary_name, :candidate]

    @type t :: %__MODULE__{
            primary_index: non_neg_integer(),
            primary_name: String.t(),
            secondary_index: non_neg_integer(),
            secondary_name: String.t(),
            candidate: Sidereon.Conjunction.tca_candidate()
          }
  end

  defmodule TcaCatalogSatelliteError do
    @moduledoc "A catalog satellite refused by SGP4 initialization or failing inside the search window."
    @enforce_keys [:index, :name, :error]
    defstruct [:index, :name, :error]

    @type t :: %__MODULE__{
            index: non_neg_integer(),
            name: String.t(),
            error: String.t()
          }
  end

  defmodule TcaCatalogStageCounts do
    @moduledoc "Per-stage pair discard and search counts from an all-against-all catalog screen."
    @enforce_keys [
      :pairs_total,
      :discarded_radial,
      :discarded_orbit_geometry,
      :discarded_time_window,
      :discarded_grid,
      :searched_pairs,
      :unbounded_satellites,
      :time_tiles
    ]
    defstruct [
      :pairs_total,
      :discarded_radial,
      :discarded_orbit_geometry,
      :discarded_time_window,
      :discarded_grid,
      :searched_pairs,
      :unbounded_satellites,
      :time_tiles
    ]

    @type t :: %__MODULE__{
            pairs_total: non_neg_integer(),
            discarded_radial: non_neg_integer(),
            discarded_orbit_geometry: non_neg_integer(),
            discarded_time_window: non_neg_integer(),
            discarded_grid: non_neg_integer(),
            searched_pairs: non_neg_integer(),
            unbounded_satellites: non_neg_integer(),
            time_tiles: non_neg_integer()
          }
  end

  defmodule TcaCatalogScreeningReport do
    @moduledoc "Output of `screen_tca_catalog_serial/4` and `screen_tca_catalog_parallel/4`."
    @enforce_keys [:hits, :errors, :stats]
    defstruct [:hits, :errors, :stats]

    @type t :: %__MODULE__{
            hits: [TcaCatalogHit.t()],
            errors: [TcaCatalogSatelliteError.t()],
            stats: TcaCatalogStageCounts.t()
          }
  end

  @doc """
  Find local TCA candidates between two TLE line pairs.
  """
  @spec find_tca_candidates(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          split_jd(),
          split_jd(),
          keyword()
        ) :: {:ok, [tca_candidate()]} | {:error, term()}
  @option_keys [:coarse_step_seconds, :time_tolerance_seconds]
  def find_tca_candidates(
        primary_line1,
        primary_line2,
        secondary_line1,
        secondary_line2,
        window_start_jd,
        window_end_jd,
        opts \\ []
      )

  def find_tca_candidates(
        primary_line1,
        primary_line2,
        secondary_line1,
        secondary_line2,
        window_start_jd,
        window_end_jd,
        opts
      )
      when is_binary(primary_line1) and is_binary(primary_line2) and is_binary(secondary_line1) and
             is_binary(secondary_line2) and is_list(opts) do
    with {:ok, {start_whole, start_fraction}} <- split_jd(window_start_jd),
         {:ok, {end_whole, end_fraction}} <- split_jd(window_end_jd),
         {:ok, finder} <- finder_options(opts) do
      case NIF.tca_find_candidates(
             primary_line1,
             primary_line2,
             secondary_line1,
             secondary_line2,
             start_whole,
             start_fraction,
             end_whole,
             end_fraction,
             finder.coarse_step_seconds,
             finder.time_tolerance_seconds
           ) do
        {:ok, candidates} -> {:ok, Enum.map(candidates, &candidate/1)}
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tca_find_candidates)
  end

  @doc """
  Find local TCA candidates and compute collision probability at each TCA.

  Supplied `:primary_covariance_km2` and `:secondary_covariance_km2` matrices
  must be expressed in **GCRS** (km²), because each candidate's TEME relative
  position and velocity are transformed into GCRS before evaluating collision
  probability. Rotate TEME position covariances into GCRS at the TCA epoch with
  `teme_to_gcrs_position_covariance/2` (or `Sidereon.Coordinates.teme_to_gcrs_matrix/1`)
  before passing them here.
  """
  @spec find_tca_conjunctions(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          split_jd(),
          split_jd(),
          number(),
          keyword()
        ) :: {:ok, [tca_conjunction()]} | {:error, term()}
  @option_keys @find_tca_conjunctions_keys
  def find_tca_conjunctions(
        primary_line1,
        primary_line2,
        secondary_line1,
        secondary_line2,
        window_start_jd,
        window_end_jd,
        hard_body_radius_km,
        opts \\ []
      )

  def find_tca_conjunctions(
        primary_line1,
        primary_line2,
        secondary_line1,
        secondary_line2,
        window_start_jd,
        window_end_jd,
        hard_body_radius_km,
        opts
      )
      when is_binary(primary_line1) and is_binary(primary_line2) and is_binary(secondary_line1) and
             is_binary(secondary_line2) and is_number(hard_body_radius_km) and is_list(opts) do
    with {:ok, {start_whole, start_fraction}} <- split_jd(window_start_jd),
         {:ok, {end_whole, end_fraction}} <- split_jd(window_end_jd),
         {:ok, finder} <- finder_options(opts),
         {:ok, pc} <- pc_options(hard_body_radius_km, opts) do
      case NIF.tca_find_conjunctions(
             primary_line1,
             primary_line2,
             secondary_line1,
             secondary_line2,
             start_whole,
             start_fraction,
             end_whole,
             end_fraction,
             pc.hard_body_radius_km,
             pc.method,
             pc.primary_covariance_km2,
             pc.secondary_covariance_km2,
             finder.coarse_step_seconds,
             finder.time_tolerance_seconds
           ) do
        {:ok, conjunctions} -> {:ok, Enum.map(conjunctions, &conjunction/1)}
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tca_find_conjunctions)
  end

  @doc """
  Screen one primary TLE against a secondary TLE catalog by miss-distance threshold.
  """
  @spec screen_tca_candidates(
          String.t(),
          String.t(),
          [tle_pair()],
          split_jd(),
          split_jd(),
          number(),
          keyword()
        ) :: {:ok, [%{secondary_index: non_neg_integer(), candidate: tca_candidate()}]} | {:error, term()}
  @option_keys [:coarse_step_seconds, :time_tolerance_seconds]
  def screen_tca_candidates(
        primary_line1,
        primary_line2,
        secondaries,
        window_start_jd,
        window_end_jd,
        miss_distance_threshold_km,
        opts \\ []
      )

  def screen_tca_candidates(
        primary_line1,
        primary_line2,
        secondaries,
        window_start_jd,
        window_end_jd,
        miss_distance_threshold_km,
        opts
      )
      when is_binary(primary_line1) and is_binary(primary_line2) and is_list(secondaries) and
             is_number(miss_distance_threshold_km) and is_list(opts) do
    with {:ok, secondaries} <- tle_pairs(secondaries),
         {:ok, {start_whole, start_fraction}} <- split_jd(window_start_jd),
         {:ok, {end_whole, end_fraction}} <- split_jd(window_end_jd),
         {:ok, finder} <- finder_options(opts) do
      case NIF.tca_screen_candidates(
             primary_line1,
             primary_line2,
             secondaries,
             start_whole,
             start_fraction,
             end_whole,
             end_fraction,
             miss_distance_threshold_km / 1.0,
             finder.coarse_step_seconds,
             finder.time_tolerance_seconds
           ) do
        {:ok, hits} ->
          {:ok, Enum.map(hits, fn {idx, item} -> %{secondary_index: idx, candidate: candidate(item)} end)}

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tca_screen_candidates)
  end

  @doc """
  Screen one primary TLE against a secondary TLE catalog and compute collision probability for each hit.

  Supplied `:primary_covariance_km2` and `:secondary_covariance_km2` matrices
  must be expressed in **GCRS** (km²), because each candidate's TEME relative
  position and velocity are transformed into GCRS before evaluating collision
  probability. Rotate TEME position covariances into GCRS at the TCA epoch with
  `teme_to_gcrs_position_covariance/2` (or `Sidereon.Coordinates.teme_to_gcrs_matrix/1`)
  before passing them here.
  """
  @spec screen_tca_conjunctions(
          String.t(),
          String.t(),
          [tle_pair()],
          split_jd(),
          split_jd(),
          number(),
          number(),
          keyword()
        ) ::
          {:ok, [%{secondary_index: non_neg_integer(), conjunction: tca_conjunction()}]}
          | {:error, term()}
  @option_keys @find_tca_conjunctions_keys
  def screen_tca_conjunctions(
        primary_line1,
        primary_line2,
        secondaries,
        window_start_jd,
        window_end_jd,
        miss_distance_threshold_km,
        hard_body_radius_km,
        opts \\ []
      )

  def screen_tca_conjunctions(
        primary_line1,
        primary_line2,
        secondaries,
        window_start_jd,
        window_end_jd,
        miss_distance_threshold_km,
        hard_body_radius_km,
        opts
      )
      when is_binary(primary_line1) and is_binary(primary_line2) and is_list(secondaries) and
             is_number(miss_distance_threshold_km) and is_number(hard_body_radius_km) and is_list(opts) do
    with {:ok, secondaries} <- tle_pairs(secondaries),
         {:ok, {start_whole, start_fraction}} <- split_jd(window_start_jd),
         {:ok, {end_whole, end_fraction}} <- split_jd(window_end_jd),
         {:ok, finder} <- finder_options(opts),
         {:ok, pc} <- pc_options(hard_body_radius_km, opts) do
      case NIF.tca_screen_conjunctions(
             primary_line1,
             primary_line2,
             secondaries,
             start_whole,
             start_fraction,
             end_whole,
             end_fraction,
             miss_distance_threshold_km / 1.0,
             pc.hard_body_radius_km,
             pc.method,
             pc.primary_covariance_km2,
             pc.secondary_covariance_km2,
             finder.coarse_step_seconds,
             finder.time_tolerance_seconds
           ) do
        {:ok, hits} ->
          {:ok, Enum.map(hits, fn {idx, item} -> %{secondary_index: idx, conjunction: conjunction(item)} end)}

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tca_screen_conjunctions)
  end

  @doc """
  Default memory budget in bytes for the shared per-satellite sample grid
  (`DEFAULT_CATALOG_GRID_MEMORY_BYTES`, 64 MiB).
  """
  @spec default_catalog_grid_memory_bytes() :: pos_integer()
  def default_catalog_grid_memory_bytes, do: NIF.tca_default_catalog_grid_memory_bytes()

  @doc """
  Rotate a 3x3 Cartesian TEME position covariance matrix (km²) into **GCRS** at
  `time` (`P_gcrs = R * P_teme * R^T`).

  `time` is a split Julian date `{jd_whole, jd_fraction}` or a TCA candidate
  map containing `:tca_time_jd_whole` and `:tca_time_jd_fraction`. Uses the same
  TEME-to-GCRS rotation matrix applied by `find_tca_conjunctions/8` and
  `screen_tca_conjunctions/8`.
  """
  @spec teme_to_gcrs_position_covariance([[number()]], split_jd() | tca_candidate()) ::
          {:ok, [[float()]]} | {:error, term()}
  def teme_to_gcrs_position_covariance(covariance_teme_km2, time) do
    with {:ok, cov} <- validate_mat3(covariance_teme_km2),
         {:ok, {jd_whole, jd_fraction}} <- validate_tca_time(time) do
      NIF.tca_teme_to_gcrs_position_covariance(cov, jd_whole, jd_fraction)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tca_teme_to_gcrs_position_covariance)
  end

  @doc """
  Serially screen every unordered pair `(i, j)` (`i < j`) in a satellite catalog
  for close approaches within `miss_distance_threshold_km` over
  `{window_start_jd, window_end_jd}`.

  Each catalog item may be a `%TcaCatalogEntry{}`, a `%Sidereon.Elements{}`
  (using `object_name || catalog_number || "SAT-<idx>"`), or `{name, {line1, line2}}`.
  """
  @spec screen_tca_catalog_serial(
          [TcaCatalogEntry.t() | Elements.t() | {String.t(), tle_pair() | Elements.t()}],
          split_jd(),
          split_jd(),
          number(),
          TcaCatalogScreeningOptions.t() | keyword()
        ) :: {:ok, TcaCatalogScreeningReport.t()} | {:error, term()}
  def screen_tca_catalog_serial(catalog, window_start_jd, window_end_jd, miss_distance_threshold_km, opts \\ []) do
    screen_tca_catalog_impl(
      :tca_screen_catalog_serial,
      catalog,
      window_start_jd,
      window_end_jd,
      miss_distance_threshold_km,
      opts
    )
  end

  @doc """
  Parallel-screen every unordered pair `(i, j)` (`i < j`) in a satellite catalog,
  producing bit-for-bit identical hits, errors, and stage counts to
  `screen_tca_catalog_serial/5`.
  """
  @spec screen_tca_catalog_parallel(
          [TcaCatalogEntry.t() | Elements.t() | {String.t(), tle_pair() | Elements.t()}],
          split_jd(),
          split_jd(),
          number(),
          TcaCatalogScreeningOptions.t() | keyword()
        ) :: {:ok, TcaCatalogScreeningReport.t()} | {:error, term()}
  def screen_tca_catalog_parallel(catalog, window_start_jd, window_end_jd, miss_distance_threshold_km, opts \\ []) do
    screen_tca_catalog_impl(
      :tca_screen_catalog_parallel,
      catalog,
      window_start_jd,
      window_end_jd,
      miss_distance_threshold_km,
      opts
    )
  end

  defp screen_tca_catalog_impl(nif, catalog, window_start_jd, window_end_jd, miss_distance_threshold_km, opts) do
    with {:ok, catalog} <- Terms.list(catalog, fn _ -> :invalid_catalog end),
         {:ok, threshold_f} <- Numbers.finite_float(miss_distance_threshold_km, on_error: fn _ -> :invalid_input end),
         {:ok, entries} <- encode_catalog_entries(catalog),
         {:ok, {start_whole, start_fraction}} <- split_jd(window_start_jd),
         {:ok, {end_whole, end_fraction}} <- split_jd(window_end_jd),
         {:ok, %{coarse_step_seconds: step, time_tolerance_seconds: tol, max_grid_memory_bytes: mem}} <-
           catalog_options(opts) do
      case apply(NIF, nif, [
             entries,
             start_whole,
             start_fraction,
             end_whole,
             end_fraction,
             threshold_f,
             step,
             tol,
             mem
           ]) do
        {:ok, report} ->
          {:ok,
           %TcaCatalogScreeningReport{
             hits:
               Enum.map(report.hits, fn hit ->
                 %TcaCatalogHit{
                   primary_index: hit.primary_index,
                   primary_name: hit.primary_name,
                   secondary_index: hit.secondary_index,
                   secondary_name: hit.secondary_name,
                   candidate: candidate(hit.candidate)
                 }
               end),
             errors: Enum.map(report.errors, &struct!(TcaCatalogSatelliteError, &1)),
             stats: struct!(TcaCatalogStageCounts, report.stats)
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, nif)
  end

  defp encode_catalog_entries(catalog) do
    catalog
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {item, idx}, {:ok, acc} ->
      case encode_catalog_entry(item, idx) do
        {:ok, encoded} -> {:cont, {:ok, [encoded | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp encode_catalog_entry(%TcaCatalogEntry{name: name, elements: elements, opsmode: opsmode}, idx)
       when is_binary(name) and opsmode in [nil, :improved, :afspc] do
    encode_catalog_source(name, elements, opsmode, idx)
  end

  defp encode_catalog_entry(%Elements{} = elements, idx) do
    name = elements.object_name || elements.catalog_number || "SAT-#{idx}"
    encode_catalog_source(name, elements, nil, idx)
  end

  defp encode_catalog_entry({name, elements}, idx) when is_binary(name) do
    encode_catalog_source(name, elements, nil, idx)
  end

  defp encode_catalog_entry(other, idx), do: {:error, {:invalid_catalog_entry, idx, other}}

  defp encode_catalog_source(name, {line1, line2}, opsmode, _idx) when is_binary(line1) and is_binary(line2),
    do: {:ok, {name, {line1, line2}, opsmode}}

  defp encode_catalog_source(name, %Elements{} = elements, opsmode, idx) do
    case SGP4.to_nif_elements_map(elements) do
      {:ok, map} -> {:ok, {name, map, opsmode}}
      {:error, reason} -> {:error, {:invalid_elements, idx, reason}}
    end
  end

  defp encode_catalog_source(_name, other, _opsmode, idx), do: {:error, {:invalid_catalog_entry, idx, other}}

  @allowed_catalog_options [:coarse_step_seconds, :time_tolerance_seconds, :max_grid_memory_bytes]
  @unsupported_catalog_options [:method, :primary_covariance_km2, :secondary_covariance_km2]

  defp catalog_options(opts) do
    with {:ok, validated} <-
           Options.validate(opts,
             struct: TcaCatalogScreeningOptions,
             allowed: @allowed_catalog_options,
             unsupported: @unsupported_catalog_options,
             on_error: fn
               {:unsupported, key} -> {:invalid_option, key}
               {:unknown, key} -> {:invalid_option, key}
               _ -> {:invalid_option, :options}
             end
           ) do
      kw =
        case validated do
          %TcaCatalogScreeningOptions{} = s ->
            [
              coarse_step_seconds: CoreDefaults.option(s, :coarse_step_seconds, :tca, :coarse_step_seconds),
              time_tolerance_seconds: CoreDefaults.option(s, :time_tolerance_seconds, :tca, :time_tolerance_seconds),
              max_grid_memory_bytes: s.max_grid_memory_bytes
            ]

          list ->
            list
        end

      with {:ok, finder} <- finder_options(kw),
           {:ok, mem} <- validate_catalog_memory_bytes(kw) do
        {:ok, Map.put(finder, :max_grid_memory_bytes, mem)}
      end
    end
  end

  defp validate_catalog_memory_bytes(kw) do
    case Keyword.fetch(kw, :max_grid_memory_bytes) do
      :error -> {:ok, default_catalog_grid_memory_bytes()}
      {:ok, nil} -> {:ok, default_catalog_grid_memory_bytes()}
      {:ok, value} -> Numbers.integer(value, :usize, on_error: fn _ -> {:invalid_option, :max_grid_memory_bytes} end)
    end
  end

  defp split_jd({whole, fraction} = value) do
    Numbers.finite_pair({whole, fraction}, on_error: fn _ -> {:invalid_julian_date, value} end)
  end

  defp split_jd(value), do: {:error, {:invalid_julian_date, value}}

  defp finder_options(opts) do
    with {:ok, coarse_step_seconds} <-
           non_negative_number(opts, :coarse_step_seconds, CoreDefaults.get(:tca, :coarse_step_seconds)),
         {:ok, time_tolerance_seconds} <-
           non_negative_number(opts, :time_tolerance_seconds, CoreDefaults.get(:tca, :time_tolerance_seconds)) do
      {:ok,
       %{
         coarse_step_seconds: coarse_step_seconds,
         time_tolerance_seconds: time_tolerance_seconds
       }}
    end
  end

  defp pc_options(hard_body_radius_km, opts) do
    method = Keyword.get(opts, :method, CoreDefaults.get(:collision, :method))

    if method in [:equal_area, :numerical, :alfano_2005, :foster_equal_area, :foster_numerical] do
      {:ok,
       %{
         hard_body_radius_km: hard_body_radius_km / 1.0,
         method: method,
         primary_covariance_km2: Keyword.get(opts, :primary_covariance_km2),
         secondary_covariance_km2: Keyword.get(opts, :secondary_covariance_km2)
       }}
    else
      {:error, {:invalid_option, :method}}
    end
  end

  defp non_negative_number(opts, key, default) do
    value = Keyword.get(opts, key, default)

    case Numbers.finite_float(value) do
      {:ok, f} when f >= 0.0 -> {:ok, f}
      _ -> {:error, {:invalid_option, key}}
    end
  end

  defp tle_pairs(secondaries) do
    secondaries
    |> Enum.reduce_while({:ok, []}, fn
      {line1, line2}, {:ok, acc} when is_binary(line1) and is_binary(line2) ->
        {:cont, {:ok, [{line1, line2} | acc]}}

      %{line1: line1, line2: line2}, {:ok, acc} when is_binary(line1) and is_binary(line2) ->
        {:cont, {:ok, [{line1, line2} | acc]}}

      other, _acc ->
        {:halt, {:error, {:invalid_tle_pair, other}}}
    end)
    |> case do
      {:ok, pairs} -> {:ok, Enum.reverse(pairs)}
      {:error, _reason} = error -> error
    end
  end

  defp candidate(
         {tca_whole, tca_fraction, tca_jd, seconds_since_start, miss_distance_km, relative_position, relative_velocity}
       ) do
    %{
      tca_time_jd_whole: tca_whole,
      tca_time_jd_fraction: tca_fraction,
      tca_time_jd: tca_jd,
      tca_seconds_since_window_start: seconds_since_start,
      miss_distance_km: miss_distance_km,
      relative_position_km: relative_position,
      relative_velocity_km_s: relative_velocity
    }
  end

  defp conjunction({candidate, pc, miss_km, relative_speed_km_s, sigma_x_km, sigma_z_km}) do
    %{
      candidate: candidate(candidate),
      pc: pc,
      miss_km: miss_km,
      relative_speed_km_s: relative_speed_km_s,
      sigma_x_km: sigma_x_km,
      sigma_z_km: sigma_z_km
    }
  end

  defp validate_mat3(rows) when is_list(rows) and length(rows) == 3 do
    rows
    |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
      if is_list(row) and length(row) == 3 do
        case Numbers.finite_float_list(row, on_error: fn _ -> {:invalid_matrix, :covariance_teme_km2} end) do
          {:ok, floats} -> {:cont, {:ok, [floats | acc]}}
          {:error, _} = err -> {:halt, err}
        end
      else
        {:halt, {:error, {:invalid_matrix, :covariance_teme_km2}}}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      {:error, _} = err -> err
    end
  end

  defp validate_mat3(_other), do: {:error, {:invalid_matrix, :covariance_teme_km2}}

  defp validate_tca_time(%{tca_time_jd_whole: whole, tca_time_jd_fraction: fraction}) do
    validate_tca_time({whole, fraction})
  end

  defp validate_tca_time({whole, fraction}) do
    with {:ok, w} <- Numbers.finite_float(whole, on_error: fn _ -> {:invalid_split_jd, {whole, fraction}} end),
         {:ok, f} <- Numbers.finite_float(fraction, on_error: fn _ -> {:invalid_split_jd, {whole, fraction}} end) do
      {:ok, {w, f}}
    end
  end

  defp validate_tca_time(other), do: {:error, {:invalid_split_jd, other}}
end
