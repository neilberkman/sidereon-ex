defmodule Sidereon.OrbitDetermination do
  @moduledoc """
  Precise orbit fitting and residual ledgers.

  Positions supplied through SP3 or precise ephemeris samples are ECEF metres.
  Fitted initial states are GCRS kilometres and kilometres per second.
  """

  alias __MODULE__.OrbitFitCovariance
  alias __MODULE__.OrbitFitEstimator
  alias __MODULE__.OrbitFitOptions
  alias __MODULE__.OrbitFitReport
  alias __MODULE__.OrbitFitSolution
  alias __MODULE__.OrbitResidualLedger
  alias __MODULE__.OrbitResidualStats
  alias Sidereon.GNSS.PreciseEphemerisSample
  alias Sidereon.GNSS.SP3
  alias Sidereon.NIF
  alias Sidereon.NifCall

  defmodule OrbitFitCovariance do
    @moduledoc """
    Fitted state covariance or an unbounded marker.
    """

    @enforce_keys [:kind]
    defstruct [:kind, :matrix]

    @type t :: %__MODULE__{kind: :estimated | :unbounded, matrix: [[float()]] | nil}
  end

  defmodule OrbitFitSolution do
    @moduledoc """
    Initial-state orbit fit for one satellite.
    """

    @enforce_keys [
      :satellite,
      :initial_state,
      :covariance,
      :geometry_quality,
      :seed_rms_3d_m,
      :fit_rms_3d_m,
      :iterations
    ]
    defstruct [
      :satellite,
      :initial_state,
      :covariance,
      :geometry_quality,
      :seed_rms_3d_m,
      :fit_rms_3d_m,
      :iterations
    ]

    @type t :: %__MODULE__{
            satellite: String.t(),
            initial_state: map(),
            covariance: OrbitFitCovariance.t(),
            geometry_quality: map(),
            seed_rms_3d_m: float(),
            fit_rms_3d_m: float(),
            iterations: non_neg_integer()
          }
  end

  defmodule OrbitResidualStats do
    @moduledoc """
    RTN residual RMS summary.
    """

    @enforce_keys [:radial_rms_m, :along_rms_m, :cross_rms_m, :rms_3d_m, :n, :low_sample_count]
    defstruct [:radial_rms_m, :along_rms_m, :cross_rms_m, :rms_3d_m, :n, :low_sample_count]

    @type t :: %__MODULE__{
            radial_rms_m: float(),
            along_rms_m: float(),
            cross_rms_m: float(),
            rms_3d_m: float(),
            n: non_neg_integer(),
            low_sample_count: boolean()
          }
  end

  defmodule OrbitResidualLedger do
    @moduledoc """
    Residual summary grouped by satellite and constellation.
    """

    @enforce_keys [:per_sat, :per_constellation, :arc_span]
    defstruct [:per_sat, :per_constellation, :arc_span]

    @type t :: %__MODULE__{
            per_sat: %{String.t() => OrbitResidualStats.t()},
            per_constellation: %{String.t() => OrbitResidualStats.t()},
            arc_span: map()
          }
  end

  defmodule OrbitFitEstimator do
    @moduledoc """
    Least-squares estimator selection for state-only precise-orbit fits.

    Use `:auto` (the default, trying normalized QR and recovering via trust region),
    `:normalized_qr`, or `:trust_region`.
    """
    alias Sidereon.NIF

    @type t :: :auto | :normalized_qr | :trust_region

    @doc "Return the core default state-only orbit fit estimator."
    @spec default() :: t()
    def default, do: NIF.orbit_fit_state_estimator_default()

    @doc "Try normalized QR and fall back to trust region when QR fails."
    @spec auto() :: :auto
    def auto, do: :auto

    @doc "Run Orekit's normalized Gauss–Newton QR estimator without trust-region fallback."
    @spec normalized_qr() :: :normalized_qr
    def normalized_qr, do: :normalized_qr

    @doc "Run the damped finite-difference trust-region estimator."
    @spec trust_region() :: :trust_region
    def trust_region, do: :trust_region
  end

  defmodule OrbitFitOptions do
    @moduledoc """
    Options controlling a state-only precise-orbit fit.

    Pass either `%OrbitFitOptions{}` or a keyword list to the fit functions in
    `Sidereon.OrbitDetermination`.
    """

    alias Sidereon.OrbitDetermination.OrbitFitEstimator

    @type linear_solve :: :owned_gaussian_first_tie | :nalgebra_lu

    defstruct estimator: :auto,
              linear_solve: nil,
              forces: [:earth_phase_a],
              abs_tol: 1.0e-9,
              rel_tol: 1.0e-12,
              max_nfev: 500,
              min_ledger_samples: 3

    @type t :: %__MODULE__{
            estimator: OrbitFitEstimator.t(),
            linear_solve: linear_solve() | nil,
            forces: [atom() | String.t()],
            abs_tol: number(),
            rel_tol: number(),
            max_nfev: pos_integer(),
            min_ledger_samples: non_neg_integer()
          }

    @doc "Return default state-only orbit fit options (`estimator: :auto`)."
    @spec default() :: t()
    def default, do: %__MODULE__{}

    @doc """
    Build options selecting the damped finite-difference trust-region estimator
    with `linear_solve` (`:owned_gaussian_first_tie` by default, or `:nalgebra_lu`).
    """
    @spec trust_region(linear_solve()) :: t()
    def trust_region(linear_solve \\ :owned_gaussian_first_tie) do
      %__MODULE__{estimator: :trust_region, linear_solve: linear_solve}
    end
  end

  defmodule OrbitFitReport do
    @moduledoc """
    Batch orbit-fit report.
    """

    @enforce_keys [:fits, :ledger]
    defstruct [:fits, :ledger]

    @type t :: %__MODULE__{fits: [OrbitFitSolution.t()], ledger: OrbitResidualLedger.t()}
  end

  @type satellite_id :: String.t() | {String.t(), pos_integer()} | {atom(), pos_integer()}
  @type error_reason ::
          :empty_selection
          | :invalid_option
          | :too_few_samples
          | :non_monotonic_epochs
          | :mixed_timescales
          | :invalid_epoch
          | :invalid_observation
          | :frame
          | :propagation
          | :least_squares
          | :singular_geometry
          | :did_not_converge
          | :rtn_frame
          | {:ut1_outside_coverage, :before_coverage | :after_coverage}
          | :ut1_validity_mismatch
          | term()

  @type fit_options :: keyword() | OrbitFitOptions.t()

  @doc """
  Fit one satellite from a parsed SP3 product.
  """
  @spec fit_sp3_precise_orbit(SP3.t(), satellite_id(), fit_options()) ::
          {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_sp3_precise_orbit(%SP3{handle: handle}, satellite_id, opts \\ []) do
    {letter, prn} = satellite(satellite_id)

    with {:ok, nif_opts} <- options(opts) do
      case NIF.orbit_fit_sp3_precise_orbit(handle, letter, prn, nif_opts) do
        {:ok, report} -> {:ok, report(report)}
        {:error, _} = err -> err
        other -> {:error, other}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :orbit_fit_sp3_precise_orbit)
  end

  @doc """
  Fit one satellite from a parsed ECEF SP3 product.

  The Earth-orientation provider is supplied by the core side of the binding.
  """
  @spec fit_sp3_ecef_precise_orbit(SP3.t(), satellite_id(), fit_options()) ::
          {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_sp3_ecef_precise_orbit(%SP3{handle: handle}, satellite_id, opts \\ []) do
    {letter, prn} = satellite(satellite_id)

    with {:ok, nif_opts} <- options(opts) do
      case NIF.orbit_fit_sp3_ecef_precise_orbit(handle, letter, prn, nif_opts) do
        {:ok, report} -> {:ok, report(report)}
        {:error, _} = err -> err
        other -> {:error, other}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :orbit_fit_sp3_ecef_precise_orbit)
  end

  @doc """
  Fit selected satellites from a parsed ECEF SP3 product.
  """
  @spec fit_sp3_ecef_precise_orbits(SP3.t(), [satellite_id()], fit_options()) ::
          {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_sp3_ecef_precise_orbits(%SP3{handle: handle}, satellite_ids, opts \\ []) when is_list(satellite_ids) do
    with {:ok, nif_opts} <- options(opts) do
      case NIF.orbit_fit_sp3_ecef_precise_orbits(handle, Enum.map(satellite_ids, &satellite/1), nif_opts) do
        {:ok, report} -> {:ok, report(report)}
        {:error, _} = err -> err
        other -> {:error, other}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :orbit_fit_sp3_ecef_precise_orbits)
  end

  @doc """
  Fit every satellite declared in a parsed ECEF SP3 product.
  """
  @spec fit_all_sp3_ecef_precise_orbits(SP3.t(), fit_options()) ::
          {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_all_sp3_ecef_precise_orbits(%SP3{handle: handle}, opts \\ []) do
    with {:ok, nif_opts} <- options(opts) do
      case NIF.orbit_fit_all_sp3_ecef_precise_orbits(handle, nif_opts) do
        {:ok, report} -> {:ok, report(report)}
        {:error, _} = err -> err
        other -> {:error, other}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :orbit_fit_all_sp3_ecef_precise_orbits)
  end

  @doc """
  Fit one satellite from a precise-ephemeris sample slice.
  """
  @spec fit_precise_ephemeris_sample_orbit([PreciseEphemerisSample.t()], satellite_id(), fit_options()) ::
          {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_precise_ephemeris_sample_orbit(samples, satellite_id, opts \\ []) do
    {letter, prn} = satellite(satellite_id)

    with {:ok, nif_opts} <- options(opts),
         {:ok, sample_terms} <- sample_terms(samples) do
      case NIF.orbit_fit_precise_ephemeris_sample_orbit(sample_terms, letter, prn, nif_opts) do
        {:ok, report} -> {:ok, report(report)}
        {:error, _} = err -> err
        other -> {:error, other}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :orbit_fit_precise_ephemeris_sample_orbit)
  end

  defp options(%OrbitFitOptions{} = opts) do
    with {:ok, estimator} <- encode_estimator(opts.estimator),
         {:ok, linear_solve} <- encode_linear_solve(opts.linear_solve) do
      {:ok,
       {
         Enum.map(opts.forces, &Sidereon.Propagator.force_token/1),
         opts.abs_tol / 1.0,
         opts.rel_tol / 1.0,
         opts.max_nfev,
         opts.min_ledger_samples,
         estimator,
         linear_solve
       }}
    end
  end

  defp options(opts) when is_list(opts) do
    abs_default = Keyword.get(opts, :tolerance, 1.0e-9)
    rel_default = Keyword.get(opts, :tolerance, 1.0e-12)

    with {:ok, estimator} <- encode_estimator(Keyword.get(opts, :estimator, :auto)),
         {:ok, linear_solve} <- encode_linear_solve(Keyword.get(opts, :linear_solve)) do
      {:ok,
       {
         Keyword.get(opts, :forces, [:earth_phase_a]) |> Enum.map(&Sidereon.Propagator.force_token/1),
         Keyword.get(opts, :abs_tol, abs_default) / 1.0,
         Keyword.get(opts, :rel_tol, rel_default) / 1.0,
         Keyword.get(opts, :max_nfev, 500),
         Keyword.get(opts, :min_ledger_samples, 3),
         estimator,
         linear_solve
       }}
    end
  end

  defp options(_opts), do: {:error, :invalid_option}

  defp encode_estimator(:auto), do: {:ok, "auto"}
  defp encode_estimator(:normalized_qr), do: {:ok, "normalized_qr"}
  defp encode_estimator(:trust_region), do: {:ok, "trust_region"}
  defp encode_estimator(_), do: {:error, :invalid_option}

  defp encode_linear_solve(nil), do: {:ok, nil}
  defp encode_linear_solve(:nalgebra_lu), do: {:ok, "nalgebra_lu"}
  defp encode_linear_solve(:owned_gaussian_first_tie), do: {:ok, "owned_gaussian_first_tie"}
  defp encode_linear_solve(_), do: {:error, :invalid_option}

  defp sample_terms(samples) do
    samples
    |> Enum.reduce_while({:ok, []}, fn sample, {:ok, acc} ->
      case PreciseEphemerisSample.to_nif_tuple(sample) do
        {:ok, tuple} -> {:cont, {:ok, [tuple | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      {:error, _} = err -> err
    end
  end

  defp report(value) do
    %OrbitFitReport{
      fits: Enum.map(value.fits, &solution/1),
      ledger: ledger(value.ledger)
    }
  end

  defp solution(value) do
    %OrbitFitSolution{
      satellite: value.satellite,
      initial_state: value.initial_state,
      covariance: covariance(value.covariance),
      geometry_quality: value.geometry_quality,
      seed_rms_3d_m: value.seed_rms_3d_m,
      fit_rms_3d_m: value.fit_rms_3d_m,
      iterations: value.iterations
    }
  end

  defp covariance(value) do
    %OrbitFitCovariance{kind: String.to_atom(value.kind), matrix: value.matrix}
  end

  defp ledger(value) do
    %OrbitResidualLedger{
      per_sat: Map.new(value.per_sat, fn {sat, stats} -> {sat, stats(stats)} end),
      per_constellation: Map.new(value.per_constellation, fn {system, stats} -> {system, stats(stats)} end),
      arc_span: value.arc_span
    }
  end

  defp stats(value) do
    %OrbitResidualStats{
      radial_rms_m: value.radial_rms_m,
      along_rms_m: value.along_rms_m,
      cross_rms_m: value.cross_rms_m,
      rms_3d_m: value.rms_3d_m,
      n: value.n,
      low_sample_count: value.low_sample_count
    }
  end

  defp satellite(<<letter::binary-size(1), prn_text::binary>>) do
    {letter, String.to_integer(prn_text)}
  end

  defp satellite({system, prn}) when is_integer(prn), do: {system_letter(system), prn}

  defp system_letter(:bds), do: system_letter(:beidou)

  defp system_letter(system) when is_atom(system) do
    case Sidereon.GNSS.System.letter(system) do
      {:ok, letter} -> letter
      _ -> Atom.to_string(system)
    end
  end

  defp system_letter(<<letter::binary-size(1)>>), do: letter
  defp system_letter(system) when is_binary(system), do: system
end
