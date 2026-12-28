defmodule Sidereon.GNSS.ReducedOrbit do
  @moduledoc """
  A compact, fitted mean-element approximation of a satellite's orbit.

  `Sidereon.GNSS.ReducedOrbit` fits a list of ECEF position samples into a compact
  mean-element model that can be evaluated cheaply. It is **not** orbit
  determination and **not** a substitute for SGP4 or precise ephemeris: it
  deliberately discards short-period structure and reports the residual it leaves
  behind (`rms_m`/`max_m` on the fit, and sample-backed `drift/3`).

  ## Models

  Two models are available, chosen with the `:model` option on `fit/2`:

    * `:circular_secular` (the **default**) - a circular orbit intended for
      near-circular orbits (Galileo).
    * `:eccentric_secular` - adds eccentricity through a nonsingular `(h, k)`
      parameterization, recovering the radial `a·e` signal (~hundreds of km for
      GPS/BeiDou) while degrading smoothly to the circular model as `e -> 0`.

  ### `circular_secular`

  A circular orbit (eccentricity fixed at zero) whose orbital plane precesses at
  a constant nodal rate. At an offset `dt = t - t0` from the reference epoch the
  angles advance linearly,

      u(t)    = arg_lat0 + n * dt          # argument of latitude
      raan(t) = raan0    + raan_rate * dt
      e       = 0

  and the inertial (GCRS) position is the in-plane circle rotated by the node and
  inclination, `r = Rz(raan) * Rx(i) * a * [cos u, sin u, 0]`.

  The nodal rate `raan_rate` is **fitted**, but seeded from the first-order J2
  secular nodal regression:

      raan_rate_j2 = -1.5 * n * J2 * (Re / a)^2 * cos(i)

  Both the fitted value (`raan_rate_rad_s`) and the J2 seed (`raan_rate_j2_rad_s`)
  are kept; `raan_rate_mode` is `"fitted_j2_seeded"`. The model does not claim to
  be a pure J2 propagation.

  ### `eccentric_secular`

  Eight free elements: the four circular plane elements plus `h = e·sin ω`,
  `k = e·cos ω`, `L0` (mean argument of latitude at epoch), and `n`. The core
  fit returns `e` and `ω`. At an offset `dt` the model advances
  `λ = L0 + n·dt`, forms the mean anomaly `M = λ − ω`, solves Kepler's equation
  `E − e·sin E = M`, and places the satellite at radius `r = a(1 − e·cos E)` and
  argument of latitude `u = ω + ν`. The `(h, k)` form is nonsingular: at `e = 0`
  it reproduces `circular_secular` exactly with `arg_lat0 = L0`. The struct then
  carries `h`, `k`, `e`, and `arg_perigee_rad` (= ω).

  ## Frames

  Fitting and evaluation run internally in **GCRS**; positions are returned in
  **ECEF (ITRF) meters by default**, or GCRS via `frame: :gcrs`. ECEF velocity
  includes the Earth-rotation transport term. Sample/query epochs are interpreted
  consistently for the Earth-rotation conversion; the ECEF product (the primary
  output) is self-consistent across the fit, evaluation, and drift.

  The conversion between the frames reads UT1. An epoch outside the UT1 table is
  refused with `{:ut1_outside_coverage, :before_coverage | :after_coverage}`. With
  `validity: :permissive`, an option of every function here that converts, the
  long-term UT1 is used there, and `:degraded` of the result says so.

  ## Expected accuracy

  Representative drift values depend on the sample span, cadence, and orbit class.
  Measure a fitted model with `drift/3` against caller-provided truth samples.

  This is a compact approximation for caching or visibility, never a substitute
  for precise source data.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.GNSS.Core.Epoch
  alias Sidereon.GNSS.Core.Native
  alias Sidereon.GNSS.Core.Validation
  alias Sidereon.GNSS.ReducedOrbit
  alias Sidereon.GNSS.ReducedOrbit.Native, as: Terms
  alias Sidereon.GNSS.SP3
  alias Sidereon.NIF

  defmodule ReducedOrbitElements do
    @moduledoc """
    Mean-element parameters of a reduced orbit model at its reference epoch.
    This struct compares by value.
    """
    @enforce_keys [
      :model,
      :epoch,
      :a_m,
      :e,
      :i_rad,
      :raan_rad,
      :raan_rate_rad_s,
      :raan_rate_j2_rad_s,
      :arg_lat_rad,
      :mean_motion_rad_s,
      :h,
      :k,
      :arg_perigee_rad
    ]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            model: :circular_secular | :eccentric_secular | String.t(),
            epoch: ReducedOrbit.epoch(),
            a_m: float(),
            e: float(),
            i_rad: float(),
            raan_rad: float(),
            raan_rate_rad_s: float(),
            raan_rate_j2_rad_s: float(),
            arg_lat_rad: float(),
            mean_motion_rad_s: float(),
            h: float(),
            k: float(),
            arg_perigee_rad: float()
          }
  end

  defstruct version: 1,
            model: "circular_secular",
            frame: "GCRS",
            raan_rate_mode: "fitted_j2_seeded",
            time_scale: "UTC",
            epoch: nil,
            a_m: nil,
            e: 0.0,
            i_rad: nil,
            raan_rad: nil,
            raan_rate_rad_s: nil,
            raan_rate_j2_rad_s: nil,
            arg_lat_rad: nil,
            mean_motion_rad_s: nil,
            h: nil,
            k: nil,
            arg_perigee_rad: nil,
            fit: nil

  @type epoch ::
          NaiveDateTime.t()
          | {{integer(), integer(), integer()}, {integer(), integer(), number()}}
  @type vec3 :: %{x_m: float(), y_m: float(), z_m: float()}

  @typedoc """
  The side on which an epoch lies outside the UT1 table, for a result that
  `validity: :permissive` gave there. `nil` for a result within the table.
  """
  @type degraded :: nil | :before_coverage | :after_coverage

  @typedoc """
  What a fit or a drift can sample: a precise product with one of its satellites,
  or an element set, which SGP4 propagates.
  """
  @type source :: {SP3.t(), String.t()} | Sidereon.Elements.t()

  @type drift_report :: %{
          per_epoch: [%{epoch: NaiveDateTime.t(), error_m: float()}],
          max_m: float(),
          rms_m: float(),
          threshold_horizon: NaiveDateTime.t() | nil,
          requested: non_neg_integer(),
          used: non_neg_integer(),
          degraded: degraded()
        }

  @type t :: %__MODULE__{
          version: pos_integer(),
          model: String.t(),
          frame: String.t(),
          raan_rate_mode: String.t(),
          time_scale: String.t(),
          epoch: NaiveDateTime.t(),
          a_m: float(),
          e: float(),
          i_rad: float(),
          raan_rad: float(),
          raan_rate_rad_s: float(),
          raan_rate_j2_rad_s: float(),
          arg_lat_rad: float(),
          mean_motion_rad_s: float(),
          h: float() | nil,
          k: float() | nil,
          arg_perigee_rad: float() | nil,
          fit: map()
        }

  # ------------------------------------------------------------------------
  # Fit
  # ------------------------------------------------------------------------

  @doc """
  Fit a mean-element model to ECEF samples.

  Default fits use the unbounded trust-region reflective iteration of SciPy's
  `least_squares` with the step of MINPACK's `lmpar` and Reference BLAS/LAPACK
  3.12.1, including piecewise and orbit-source fits. The step has no option here.

  ## Options

    * `:model` - `:circular_secular` (**default**) or `:eccentric_secular`. The
      circular model fixes eccentricity at zero (suited to near-circular orbits);
      the eccentric model recovers the `a·e` radial signal for GPS and other
      eccentric orbits. See the moduledoc accuracy table.
    * `:frame` - `:ecef` (default)
    * `:time_scale` - the scale the sample epochs are in (`"UTC"` default)
    * `:validity` - `:strict` (default) or `:permissive`, for samples outside the UT1
      table. `fit.degraded` of the result has the side of the first one.

  Epochs are interpreted in the model's time scale (recorded on the result). The
  reference epoch `t0` is the earliest sample, so the result is independent of the
  caller's sample order.

  Returns `{:ok, %Sidereon.GNSS.ReducedOrbit{}}` or a tagged error:
  `{:too_few_samples, got, required}`, `:invalid_window`, `:invalid_cadence`,
  `:singular_plane_fit`, `:raan_ambiguous`, `{:unsupported_source_frame, frame}`,
  `{:unsupported_model, model}`, `:transform_unavailable`, `:fit_did_not_converge`,
  and `{:ut1_outside_coverage, :before_coverage | :after_coverage}` when a
  sample's frame transform needs UT1 outside the UT1 table.
  """
  @spec fit([{epoch(), {number(), number(), number()}}], keyword()) :: {:ok, t()} | {:error, term()}
  @option_keys [:frame, :model, :time_scale, :validity]
  def fit(source, opts \\ [])

  def fit(samples, opts) when is_list(samples) do
    scale_opt = Keyword.get(opts, :time_scale, "UTC")

    with {:ok, model} <- Terms.valid_model(Keyword.get(opts, :model, :circular_secular)),
         {:ok, validity} <- Terms.validity(opts),
         {:ok, scale} <- Validation.time_scale(scale_opt),
         :ecef <- Keyword.get(opts, :frame, :ecef) do
      run_fit(samples, scale, Atom.to_string(model), validity)
    else
      {:error, _} = err -> err
      :error -> {:error, {:unsupported_time_scale, scale_opt}}
      other -> {:error, {:unsupported_source_frame, other}}
    end
  end

  defp run_fit([], _scale, _model, _validity), do: {:error, {:too_few_samples, 0, 4}}

  defp run_fit(samples, scale, model, validity) do
    terms = Terms.sample_terms(samples)

    case Native.safe_nif(fn -> NIF.reduced_orbit_fit(terms, scale, model, validity) end) do
      {:ok, fitted, degraded} ->
        {:ok,
         Terms.orbit(fitted, scale, %{
           requested: length(samples),
           window: Epoch.window_of_samples(samples),
           cadence_s: nil,
           source: "samples",
           degraded: degraded
         })}

      {:error, reason} ->
        {:error, reason}

      {:nif_raised, _} ->
        {:error, :transform_unavailable}
    end
  end

  @doc """
  Fit a mean-element model to the positions of an SP3 product or an element set.

  `source` is `{sp3, satellite_id}` or a `%Sidereon.Elements{}`, which SGP4 propagates.
  It is sampled at equal steps over a window, and the model is fitted to the samples as
  by `fit/2`. The epochs of the window and of the model are in the time scale of the
  source: that of the header for a product, UTC for an element set.

  ## Options

    * `:window` - required, `{t0, t1}`, `t1` after `t0`
    * `:cadence_s` - required, the step in seconds. The epochs are rounded to whole
      seconds after `t0`.
    * `:model` - `:circular_secular` (default) or `:eccentric_secular`
    * `:max_steps` - the largest number of steps, 2^31 by default. A window with more is
      `:invalid_cadence`.
    * `:opsmode` - the SGP4 mode of an element set, `:improved` (default) or `:afspc`
    * `:validity` - as in `fit/2`

  A step at which the source has no position ends the fit with
  `{:error, {:invalid_input, "source", reason}}`, and a source without one at every step
  with `{:error, {:too_few_samples, 0, needed}}`. `sample_source/2` tells which steps
  have one; those can be fitted with `fit/2`.
  """
  @spec fit_source(source(), keyword()) :: {:ok, t()} | {:error, term()}
  @option_keys [:cadence_s, :max_steps, :model, :opsmode, :validity, :window]
  def fit_source(source, opts) do
    with {:ok, model} <- Terms.valid_model(Keyword.get(opts, :model, :circular_secular)),
         {:ok, validity} <- Terms.validity(opts),
         {:ok, {_t0, _t1, cadence_s, _max_steps} = sampling, window} <- Terms.sampling(opts),
         {:ok, source} <- Terms.source(source, opts),
         {:ok, fitted, requested, degraded} <-
           NIF.reduced_orbit_fit_source(source.term, sampling, Atom.to_string(model), validity) do
      {:ok,
       Terms.orbit(fitted, source.scale, %{
         requested: requested,
         window: window,
         cadence_s: cadence_s,
         source: source.kind,
         degraded: degraded
       })}
    end
  end

  @doc """
  The positions of an SP3 product or an element set at equal steps.

  The steps are those of `fit_source/2`, with the options `:window`, `:cadence_s`,
  `:max_steps`, `:opsmode` and `:validity` of it.

  Returns `{:ok, %{time_scale:, steps:, degraded:}}`, where each step is
  `%{epoch:, position:, error:}`: the ECEF position `{x_m, y_m, z_m}` in metres, or `nil`
  with the reason in `:error`. A reason is `{:no_position, message}` for a product without
  the satellite at that epoch, `{:propagate, reason}` where SGP4 refuses the epoch,
  `{:frame_transform, message}`, or `:no_instant` for a label that names no instant.
  """
  @spec sample_source(source(), keyword()) ::
          {:ok,
           %{
             time_scale: String.t(),
             steps: [%{epoch: NaiveDateTime.t(), position: {float(), float(), float()} | nil, error: term()}],
             degraded: degraded()
           }}
          | {:error, term()}
  @option_keys [:cadence_s, :max_steps, :opsmode, :validity, :window]
  def sample_source(source, opts) do
    with {:ok, validity} <- Terms.validity(opts),
         {:ok, sampling, _window} <- Terms.sampling(opts),
         {:ok, source} <- Terms.source(source, opts),
         {:ok, steps, degraded} <- NIF.reduced_orbit_sample_source(source.term, sampling, validity) do
      steps =
        Enum.map(steps, fn
          {epoch, {:ok, position}} -> %{epoch: Epoch.to_naive!(epoch), position: position, error: nil}
          {epoch, {:error, reason}} -> %{epoch: Epoch.to_naive!(epoch), position: nil, error: reason}
        end)

      {:ok, %{time_scale: source.scale, steps: steps, degraded: degraded}}
    end
  end

  # ------------------------------------------------------------------------
  # Evaluation
  # ------------------------------------------------------------------------

  @doc """
  Position of the model at `epoch`, ECEF (ITRF) meters by default.

  Pass `frame: :gcrs` for the inertial position, and `validity: :permissive` for an epoch
  outside the UT1 table. Returns `{:ok, %{x_m:, y_m:, z_m:, degraded:}}` or
  `{:error, reason}`.
  """
  @spec position(t(), epoch(), keyword()) ::
          {:ok, %{x_m: float(), y_m: float(), z_m: float(), degraded: degraded()}} | {:error, term()}
  @option_keys [:frame, :validity]
  def position(%__MODULE__{} = model, epoch, opts \\ []) do
    with {:ok, at, degraded} <- evaluate(&NIF.reduced_orbit_position/6, model, epoch, opts),
         do: {:ok, Terms.position(at, degraded)}
  end

  @doc """
  Position and velocity of the model at `epoch`.

  ECEF velocity includes the Earth-rotation transport term. Takes the options of
  `position/3` and returns
  `{:ok, %{position: %{x_m:, y_m:, z_m:}, velocity: %{vx_m_s:, vy_m_s:, vz_m_s:}, degraded:}}`.
  """
  @spec position_velocity(t(), epoch(), keyword()) :: {:ok, map()} | {:error, term()}
  @option_keys [:frame, :validity]
  def position_velocity(%__MODULE__{} = model, epoch, opts \\ []) do
    with {:ok, at, degraded} <- evaluate(&NIF.reduced_orbit_position_velocity/6, model, epoch, opts),
         do: {:ok, Terms.state(at, degraded)}
  end

  defp evaluate(nif, model, epoch, opts) do
    with {:ok, frame} <- Terms.frame_string(Keyword.get(opts, :frame, :ecef)),
         {:ok, validity} <- Terms.validity(opts) do
      case Native.safe_nif(fn ->
             nif.(
               Epoch.datetime_tuple(model.epoch),
               model.time_scale,
               Terms.elements(model),
               Epoch.datetime_tuple(epoch),
               frame,
               validity
             )
           end) do
        {:nif_raised, _} -> {:error, :transform_unavailable}
        result -> result
      end
    end
  end

  # ------------------------------------------------------------------------
  # Drift
  # ------------------------------------------------------------------------

  @doc """
  Evaluate the model error against truth samples.

  Returns

      {:ok, %{per_epoch: [%{epoch:, error_m:}], max_m:, rms_m:, threshold_horizon:,
              requested:, used:, degraded:}}

  where `threshold_horizon` is the first epoch the ECEF error exceeds
  `:threshold_m` (or `nil` if it never does / no threshold given). The epochs of the
  samples are in the time scale of the model. `:validity` is as in `fit/2`.
  """
  @spec drift(t(), [{epoch(), {number(), number(), number()}}], keyword()) ::
          {:ok, drift_report()} | {:error, term()}

  @option_keys [:threshold_m, :validity]
  def drift(%__MODULE__{} = model, samples, opts) when is_list(samples) do
    with {:ok, threshold_m} <- Terms.threshold(opts),
         {:ok, validity} <- Terms.validity(opts),
         do: run_drift(model, samples, threshold_m, validity)
  end

  defp run_drift(_model, [], _threshold_m, _validity), do: {:error, {:too_few_samples, 0, 1}}

  defp run_drift(model, samples, threshold_m, validity) do
    case Native.safe_nif(fn ->
           NIF.reduced_orbit_drift(
             Epoch.datetime_tuple(model.epoch),
             model.time_scale,
             Terms.elements(model),
             Terms.sample_terms(samples),
             threshold_m,
             validity
           )
         end) do
      {:ok, drift, degraded} -> {:ok, Terms.drift(drift, length(samples), degraded)}
      {:error, reason} -> {:error, reason}
      {:nif_raised, _} -> {:error, :transform_unavailable}
    end
  end

  @doc """
  Evaluate the model error against an SP3 product or an element set.

  `source` and the options `:window`, `:cadence_s`, `:max_steps`, `:opsmode` and
  `:validity` are those of `fit_source/2`, `:threshold_m` and the result those of
  `drift/3`.

  The epoch of the model is read in the time scale of the source. A model in another one
  returns `{:error, {:time_scale_mismatch, model_scale, source_scale}}`.
  """
  @spec drift_source(t(), source(), keyword()) :: {:ok, drift_report()} | {:error, term()}
  @option_keys [:cadence_s, :max_steps, :opsmode, :threshold_m, :validity, :window]
  def drift_source(%__MODULE__{} = model, source, opts) do
    with {:ok, threshold_m} <- Terms.threshold(opts),
         {:ok, validity} <- Terms.validity(opts),
         {:ok, sampling, _window} <- Terms.sampling(opts),
         {:ok, source} <- Terms.source(source, opts),
         :ok <- Terms.same_scale(model.time_scale, source.scale),
         {:ok, drift, requested, degraded} <-
           NIF.reduced_orbit_drift_source(
             Epoch.datetime_tuple(model.epoch),
             Terms.elements(model),
             source.term,
             sampling,
             threshold_m,
             validity
           ) do
      {:ok, Terms.drift(drift, requested, degraded)}
    end
  end

  @doc """
  Extract a `%Sidereon.GNSS.ReducedOrbit.ReducedOrbitElements{}` value from a
  fitted `%Sidereon.GNSS.ReducedOrbit{}`.
  """
  @spec elements(t()) :: ReducedOrbitElements.t()
  def elements(%__MODULE__{} = orbit) do
    %ReducedOrbitElements{
      model: orbit.model,
      epoch: orbit.epoch,
      a_m: orbit.a_m,
      e: orbit.e,
      i_rad: orbit.i_rad,
      raan_rad: orbit.raan_rad,
      raan_rate_rad_s: orbit.raan_rate_rad_s,
      raan_rate_j2_rad_s: orbit.raan_rate_j2_rad_s,
      arg_lat_rad: orbit.arg_lat_rad,
      mean_motion_rad_s: orbit.mean_motion_rad_s,
      h: orbit.h || 0.0,
      k: orbit.k || 0.0,
      arg_perigee_rad: orbit.arg_perigee_rad || 0.0
    }
  end

  @doc """
  Refine reduced-orbit elements directly against GCRS `{offset_seconds, {x_m, y_m, z_m}}`
  samples using trust-region least squares with caller-supplied parameter scales.

  Pass a `%ReducedOrbitElements{}` value as `initial`.

  ## Options

    * `:time_scale` - required time scale label of the reference epoch
    * `:gtol` - gradient tolerance override
    * `:ftol` - cost-change tolerance override
    * `:xtol` - step tolerance override
    * `:max_nfev` - positive maximum function evaluations override

  Refusals from input validation carry `{:invalid_input, field, reason}`.
  Least-squares failures carry `{:singular, source}`.
  """
  @spec fit_gcrs_trust_region(
          [{number(), {number(), number(), number()}}],
          ReducedOrbitElements.t(),
          [number()],
          keyword()
        ) :: {:ok, t()} | {:error, term()}
  @option_keys {[:ftol, :gtol, :max_nfev, :time_scale, :xtol], numbers: false}
  def fit_gcrs_trust_region(samples, %ReducedOrbitElements{} = initial, parameter_scales, opts)
      when is_list(samples) and is_list(parameter_scales) and is_list(opts) do
    with {:ok, scale} <- required_time_scale(opts),
         {:ok, gcrs_samples} <- normalize_gcrs_samples(samples),
         {:ok, scales} <- normalize_scales(parameter_scales),
         {:ok, gtol} <- optional_float_opt(opts, :gtol),
         {:ok, ftol} <- optional_float_opt(opts, :ftol),
         {:ok, xtol} <- optional_float_opt(opts, :xtol),
         {:ok, max_nfev} <- optional_evaluation_limit(opts) do
      initial_term = elements_to_nif(initial)

      case Native.safe_nif(fn ->
             NIF.reduced_orbit_fit_gcrs_trust_region(
               gcrs_samples,
               initial_term,
               scale,
               scales,
               gtol,
               ftol,
               xtol,
               max_nfev
             )
           end) do
        {:ok, fitted} ->
          {:ok,
           Terms.orbit(fitted, scale, %{
             requested: length(samples),
             window: nil,
             cadence_s: nil,
             source: "gcrs_samples",
             degraded: nil
           })}

        {:error, reason} ->
          {:error, reason}

        {:nif_raised, _} ->
          {:error, :transform_unavailable}
      end
    end
  end

  @doc """
  Evaluate GCRS position in metres and velocity in metres per second at
  `offset_seconds` past the elements' reference epoch. Pass the reference
  epoch's time scale as the required `:time_scale` option.
  """
  @spec position_velocity_gcrs_at_offset(ReducedOrbitElements.t(), number(), keyword()) ::
          {:ok, %{position: vec3(), velocity: %{vx_m_s: float(), vy_m_s: float(), vz_m_s: float()}}}
          | {:error, term()}
  @option_keys [:time_scale]
  def position_velocity_gcrs_at_offset(%ReducedOrbitElements{} = elem, offset_seconds, opts)
      when is_number(offset_seconds) and is_list(opts) do
    with {:ok, scale} <- required_time_scale(opts) do
      elem_term = elements_to_nif(elem)

      case Native.safe_nif(fn ->
             NIF.reduced_orbit_position_velocity_gcrs_at_offset(elem_term, offset_seconds / 1.0, scale)
           end) do
        {:ok, {{x, y, z}, {vx, vy, vz}}} ->
          {:ok,
           %{
             position: %{x_m: x, y_m: y, z_m: z},
             velocity: %{vx_m_s: vx, vy_m_s: vy, vz_m_s: vz}
           }}

        {:error, reason} ->
          {:error, reason}

        {:nif_raised, _} ->
          {:error, :transform_unavailable}
      end
    end
  end

  defp required_time_scale(opts) do
    case Keyword.fetch(opts, :time_scale) do
      {:ok, label} ->
        case Validation.time_scale(label) do
          {:ok, scale} -> {:ok, scale}
          :error -> {:error, {:unsupported_time_scale, label}}
        end

      :error ->
        {:error, {:invalid_input, "time_scale", "required"}}
    end
  end

  defp elements_to_nif(%ReducedOrbitElements{} = elem) do
    model =
      case elem.model do
        :circular_secular -> "circular_secular"
        :eccentric_secular -> "eccentric_secular"
        value when is_binary(value) -> value
        other -> to_string(other)
      end

    {{year, month, day}, {hour, minute, second, microsecond}} = Epoch.datetime_tuple(elem.epoch)

    %{
      model: model,
      year: year,
      month: month,
      day: day,
      hour: hour,
      minute: minute,
      second: second + microsecond / 1_000_000.0,
      a_m: elem.a_m / 1.0,
      e: elem.e / 1.0,
      i_rad: elem.i_rad / 1.0,
      raan_rad: elem.raan_rad / 1.0,
      raan_rate_rad_s: elem.raan_rate_rad_s / 1.0,
      raan_rate_j2_rad_s: elem.raan_rate_j2_rad_s / 1.0,
      arg_lat_rad: elem.arg_lat_rad / 1.0,
      mean_motion_rad_s: elem.mean_motion_rad_s / 1.0,
      h: elem.h / 1.0,
      k: elem.k / 1.0,
      arg_perigee_rad: elem.arg_perigee_rad / 1.0
    }
  end

  defp normalize_gcrs_samples(samples) do
    Enum.reduce_while(samples, {:ok, []}, fn
      {dt, {x, y, z}}, {:ok, acc}
      when is_number(dt) and is_number(x) and is_number(y) and is_number(z) ->
        {:cont, {:ok, [{dt / 1.0, {x / 1.0, y / 1.0, z / 1.0}} | acc]}}

      _other, _acc ->
        {:halt, {:error, :invalid_gcrs_sample}}
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, _} = err -> err
    end
  end

  defp normalize_scales(scales) do
    if Enum.all?(scales, &is_number/1) do
      {:ok, Enum.map(scales, &(&1 / 1.0))}
    else
      {:error, :invalid_parameter_scales}
    end
  end

  defp optional_float_opt(opts, key) do
    case Keyword.fetch(opts, key) do
      :error -> {:ok, nil}
      {:ok, value} when is_number(value) -> {:ok, value / 1.0}
      {:ok, _value} -> {:error, {:invalid_input, Atom.to_string(key), "expected a number"}}
    end
  rescue
    ArithmeticError -> {:error, {:invalid_input, Atom.to_string(key), "outside the float range"}}
  end

  defp optional_evaluation_limit(opts) do
    case Keyword.fetch(opts, :max_nfev) do
      :error -> {:ok, nil}
      {:ok, value} when is_integer(value) and value in 0..18_446_744_073_709_551_615 -> {:ok, value}
      {:ok, _value} -> {:error, {:invalid_input, "max_nfev", "expected an unsigned 64-bit integer"}}
    end
  end
end
