defmodule Sidereon.GNSS.ReducedOrbit.Piecewise do
  @moduledoc """
  A long position track approximated by a sequence of contiguous, independently
  fitted `Sidereon.GNSS.ReducedOrbit` segments.

  A single `Sidereon.GNSS.ReducedOrbit` distills a whole track into one set of mean
  elements. A `Piecewise` model instead splits the span `[t0, t1]` into
  contiguous segments of `:segment_s` seconds and fits each segment. Every query
  lands inside one fit window, so residuals are controlled by the samples in that
  segment. The orbit math, frames, and time scales are unchanged.

  This trades stored segment count for residual control. It is **not** orbit
  determination and **not** a substitute for source ephemeris data. Measure the
  residual with `drift/3` against caller-provided truth samples.

  ## Models

  Each segment is one of the two `Sidereon.GNSS.ReducedOrbit` models, selected with the
  same `:model` option:

    * `:circular_secular` (the **default**) - a circular orbit;
    * `:eccentric_secular` - recovers the radial `a·e` signal.

  See `Sidereon.GNSS.ReducedOrbit` for the per-model details.

  ## Size / residual tradeoff

  Storage grows roughly linearly with segment count. Shorter segments cost more
  memory but keep queries closer to a fit window center.

  ## Segment selection

  Segments tile `[t0, t1]` with no gaps. A query epoch is resolved by finding the
  segment whose half-open interval `[seg_t0, seg_t1)` contains it; the final
  segment is treated as inclusive at the very end so the exact end-of-span epoch
  resolves to the last segment. An epoch exactly on an interior boundary resolves
  to the **later** segment (where it is the in-window start), which is
  deterministic. Selection is `O(segments)`; the segment count is modest and the
  ordered list is binary-searchable if it ever grows large. An epoch before `t0`
  or after `t1` returns `{:error, :out_of_range}`.

  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.GNSS.Core.Epoch
  alias Sidereon.GNSS.Core.Native
  alias Sidereon.GNSS.Core.Validation
  alias Sidereon.GNSS.ReducedOrbit
  alias Sidereon.GNSS.ReducedOrbit.Native, as: Terms
  alias Sidereon.NIF

  defstruct version: 1,
            model: "circular_secular",
            frame: "GCRS",
            time_scale: "UTC",
            window: nil,
            segment_s: nil,
            segments: [],
            degraded: nil

  @type epoch :: ReducedOrbit.epoch()
  @type segment :: %{t0: NaiveDateTime.t(), t1: NaiveDateTime.t(), model: ReducedOrbit.t()}

  @type t :: %__MODULE__{
          version: pos_integer(),
          model: String.t(),
          frame: String.t(),
          time_scale: String.t(),
          window: {NaiveDateTime.t(), NaiveDateTime.t()},
          segment_s: number(),
          segments: [segment()],
          degraded: ReducedOrbit.degraded()
        }

  # The crate requires four samples to fit one segment; mirror that count for the
  # whole-thing "nothing fit" surface.
  @min_samples 4

  # ------------------------------------------------------------------------
  # Fit
  # ------------------------------------------------------------------------

  @doc """
  Fit a piecewise model over a span, one contiguous `Sidereon.GNSS.ReducedOrbit` segment
  per `:segment_s` seconds.

  Accepts a list of `{epoch, {x_m, y_m, z_m}}` ECEF samples.

  ## Options

    * `:window` - `{t0, t1}` epochs bounding the full span (`t1` strictly after
      `t0`, else `:invalid_window`)
    * `:segment_s` - positive segment length in seconds, e.g. `7200`
      (non-positive → `:invalid_segment`)
    * `:model` - `:circular_secular` (**default**) or `:eccentric_secular`
    * `:time_scale` - the scale the sample epochs are in
    * `:validity` - `:strict` (default) or `:permissive`, for samples outside the UT1
      table. `:degraded` of the result has the side of the first one.

  Segments are contiguous (`seg_t1` of one is `seg_t0` of the next); the final
  segment may be shorter. A `:segment_s` at least the full span yields a single
  segment equal to the whole window (piecewise with one segment ≡ single).

  Returns `{:ok, %Sidereon.GNSS.ReducedOrbit.Piecewise{}}` or a tagged error. The error
  set is exactly the single model's fit errors (`{:too_few_samples, got, req}`,
  `:invalid_window`, `{:unsupported_model, m}`, `{:unsupported_source_frame, f}`,
  `{:unsupported_time_scale, s}`, `:transform_unavailable`, …) plus
  `:invalid_segment`. A too-few-samples failure on a non-terminal segment is
  surfaced (a genuinely under-covered interior span is an error, not a silent
  hole); only the terminal short segment may be dropped. If nothing fits at all,
  `{:error, {:too_few_samples, 0, #{@min_samples}}}`.
  """
  @spec fit([{epoch(), {number(), number(), number()}}], keyword()) :: {:ok, t()} | {:error, term()}
  @option_keys [:frame, :model, :segment_s, :time_scale, :validity, :window]
  def fit(samples, opts \\ []) when is_list(samples) do
    with {:ok, {t0, t1}} <- Epoch.fetch_window(opts),
         {:ok, segment_s} <- validate_segment_s(Keyword.get(opts, :segment_s)),
         {:ok, validity} <- Terms.validity(opts),
         {:ok, {model, scale}} <- sample_meta(opts) do
      run_fit(samples, scale, Atom.to_string(model), {t0, t1}, segment_s, validity)
    end
  end

  # The segment length drives a second-resolution tiling, so it must round to at
  # least one whole second; otherwise the step is 0 and the tiling cannot
  # advance. Return the rounded integer so the stored length is the one used.
  defp validate_segment_s(s) when is_number(s) and s > 0 do
    step = round(s)
    if step >= 1, do: {:ok, step}, else: {:error, :invalid_segment}
  end

  defp validate_segment_s(_), do: {:error, :invalid_segment}

  defp sample_meta(opts) do
    scale_opt = Keyword.get(opts, :time_scale, "UTC")

    with {:ok, model} <- Terms.valid_model(Keyword.get(opts, :model, :circular_secular)),
         {:ok, scale} <- Validation.time_scale(scale_opt),
         :ecef <- Keyword.get(opts, :frame, :ecef) do
      {:ok, {model, scale}}
    else
      {:error, _} = err -> err
      :error -> {:error, {:unsupported_time_scale, scale_opt}}
      other -> {:error, {:unsupported_source_frame, other}}
    end
  end

  defp run_fit(samples, scale, model, {t0, t1} = window, segment_s, validity) do
    case Native.safe_nif(fn ->
           NIF.reduced_orbit_piecewise_fit(
             Terms.sample_terms(samples),
             scale,
             model,
             Epoch.datetime_tuple(t0),
             Epoch.datetime_tuple(t1),
             segment_s,
             validity
           )
         end) do
      {:ok, fitted, degraded} ->
        {:ok, piecewise(fitted, window, scale, %{cadence_s: nil, source: "samples"}, degraded)}

      {:error, reason} ->
        {:error, reason}

      {:nif_raised, _} ->
        {:error, :transform_unavailable}
    end
  end

  defp piecewise({coverage_end, segment_s, rows}, {t0, _t1}, scale, meta, degraded) do
    segments =
      Enum.map(rows, fn {seg_t0, seg_t1, model, epoch, elements, {_rms, _max, n_samples} = stats} ->
        seg_t0 = Epoch.to_naive!(seg_t0)
        seg_t1 = Epoch.to_naive!(seg_t1)
        fit = Map.merge(meta, %{requested: n_samples, window: {seg_t0, seg_t1}})
        %{t0: seg_t0, t1: seg_t1, model: Terms.orbit({model, epoch, elements, stats}, scale, fit)}
      end)

    first = hd(segments)

    %__MODULE__{
      model: first.model.model,
      frame: first.model.frame,
      time_scale: scale,
      window: {t0, Epoch.to_naive!(coverage_end)},
      segment_s: segment_s,
      segments: segments,
      degraded: degraded
    }
  end

  @doc """
  Fit a piecewise model to the positions of an SP3 product or an element set.

  `source` and the options are those of `Sidereon.GNSS.ReducedOrbit.fit_source/2`, with
  the required `:segment_s` of `fit/2` in addition. The window is the span of the
  segments.
  """
  @spec fit_source(ReducedOrbit.source(), keyword()) :: {:ok, t()} | {:error, term()}
  @option_keys [:cadence_s, :max_steps, :model, :opsmode, :segment_s, :validity, :window]
  def fit_source(source, opts) do
    with {:ok, model} <- Terms.valid_model(Keyword.get(opts, :model, :circular_secular)),
         {:ok, validity} <- Terms.validity(opts),
         {:ok, {_t0, _t1, cadence_s, _max_steps} = sampling, window} <- Terms.sampling(opts),
         {:ok, segment} <- Terms.required(opts, :segment_s),
         {:ok, segment_s} <- Terms.segment_s(segment),
         {:ok, source} <- Terms.source(source, opts),
         {:ok, fitted, _requested, degraded} <-
           NIF.reduced_orbit_piecewise_fit_source(
             source.term,
             sampling,
             Atom.to_string(model),
             segment_s,
             validity
           ) do
      {:ok, piecewise(fitted, window, source.scale, %{cadence_s: cadence_s, source: source.kind}, degraded)}
    end
  end

  # ------------------------------------------------------------------------
  # Evaluation
  # ------------------------------------------------------------------------

  @doc """
  Position of the piecewise model at `epoch`, ECEF (ITRF) meters by default.

  Selects the segment covering `epoch` and evaluates it as
  `Sidereon.GNSS.ReducedOrbit.position/3`, with the same options and result.
  An epoch outside the full span returns `{:error, :out_of_range}`.
  """
  @spec position(t(), epoch(), keyword()) ::
          {:ok, %{x_m: float(), y_m: float(), z_m: float(), degraded: ReducedOrbit.degraded()}}
          | {:error, term()}
  @option_keys [:frame, :validity]
  def position(%__MODULE__{} = pw, epoch, opts \\ []) do
    with {:ok, at, degraded} <- evaluate(&NIF.reduced_orbit_piecewise_position/8, pw, epoch, opts),
         do: {:ok, Terms.position(at, degraded)}
  end

  @doc """
  Position and velocity of the piecewise model at `epoch`.

  Selects the covering segment and evaluates it as
  `Sidereon.GNSS.ReducedOrbit.position_velocity/3`, with the same options and result. An
  epoch outside the full span returns `{:error, :out_of_range}`.
  """
  @spec position_velocity(t(), epoch(), keyword()) :: {:ok, map()} | {:error, term()}
  @option_keys [:frame, :validity]
  def position_velocity(%__MODULE__{} = pw, epoch, opts \\ []) do
    with {:ok, at, degraded} <- evaluate(&NIF.reduced_orbit_piecewise_position_velocity/8, pw, epoch, opts),
         do: {:ok, Terms.state(at, degraded)}
  end

  defp evaluate(nif, pw, epoch, opts) do
    with {:ok, frame} <- Terms.frame_string(Keyword.get(opts, :frame, :ecef)),
         {:ok, validity} <- Terms.validity(opts) do
      case Native.safe_nif(fn ->
             {w0, w1} = pw.window

             nif.(
               Epoch.datetime_tuple(w0),
               Epoch.datetime_tuple(w1),
               pw.segment_s,
               segment_terms(pw),
               pw.time_scale,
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

  @doc """
  Select the segment whose coverage interval contains `epoch`.

  Returns `{:ok, segment}` or `{:error, :out_of_range}`. Interior boundaries
  resolve to the later segment; the exact end-of-span epoch resolves to the last
  segment.
  """
  @spec select_segment(t(), epoch()) :: {:ok, segment()} | {:error, term()}
  def select_segment(%__MODULE__{} = pw, epoch) do
    case Native.safe_nif(fn ->
           {w0, w1} = pw.window

           NIF.reduced_orbit_piecewise_select_segment(
             Epoch.datetime_tuple(w0),
             Epoch.datetime_tuple(w1),
             pw.segment_s,
             segment_terms(pw),
             Epoch.datetime_tuple(epoch)
           )
         end) do
      {:ok, index} -> {:ok, Enum.at(pw.segments, index)}
      {:error, reason} -> {:error, reason}
      {:nif_raised, _} -> {:error, :transform_unavailable}
    end
  end

  # ------------------------------------------------------------------------
  # Drift
  # ------------------------------------------------------------------------

  @doc """
  Evaluate the piecewise model error against truth samples.

  Returns

      {:ok, %{per_epoch: [%{epoch:, error_m:}], max_m:, rms_m:, threshold_horizon:,
              requested:, used:, degraded:}}

  matching the single-segment `Sidereon.GNSS.ReducedOrbit.drift/3` report. Epochs outside
  the model's span are skipped (counted in `requested`, not `used`).
  `threshold_horizon` is the first epoch the ECEF error exceeds `:threshold_m`
  (or `nil`). `:validity` is as in `fit/2`.
  """
  @spec drift(t(), [{epoch(), {number(), number(), number()}}], keyword()) ::
          {:ok, ReducedOrbit.drift_report()} | {:error, term()}

  @option_keys [:threshold_m, :validity]
  def drift(%__MODULE__{} = pw, samples, opts) when is_list(samples) do
    with {:ok, threshold_m} <- Terms.threshold(opts),
         {:ok, validity} <- Terms.validity(opts),
         do: run_drift(pw, samples, threshold_m, validity)
  end

  defp run_drift(_pw, [], _threshold_m, _validity), do: {:error, {:too_few_samples, 0, 1}}

  defp run_drift(pw, samples, threshold_m, validity) do
    case Native.safe_nif(fn ->
           {w0, w1} = pw.window

           NIF.reduced_orbit_piecewise_drift(
             Epoch.datetime_tuple(w0),
             Epoch.datetime_tuple(w1),
             pw.segment_s,
             segment_terms(pw),
             pw.time_scale,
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
  Evaluate the piecewise model error against an SP3 product or an element set.

  The arguments, the options and the refusal of a source in another time scale are those
  of `Sidereon.GNSS.ReducedOrbit.drift_source/3`. Steps outside the span of the model are
  skipped, as by `drift/3`.
  """
  @spec drift_source(t(), ReducedOrbit.source(), keyword()) ::
          {:ok, ReducedOrbit.drift_report()} | {:error, term()}
  @option_keys [:cadence_s, :max_steps, :opsmode, :threshold_m, :validity, :window]
  def drift_source(%__MODULE__{window: {w0, w1}} = pw, source, opts) do
    with {:ok, threshold_m} <- Terms.threshold(opts),
         {:ok, validity} <- Terms.validity(opts),
         {:ok, sampling, _window} <- Terms.sampling(opts),
         {:ok, source} <- Terms.source(source, opts),
         :ok <- Terms.same_scale(pw.time_scale, source.scale),
         {:ok, drift, requested, degraded} <-
           NIF.reduced_orbit_piecewise_drift_source(
             Epoch.datetime_tuple(w0),
             Epoch.datetime_tuple(w1),
             pw.segment_s,
             segment_terms(pw),
             source.term,
             sampling,
             threshold_m,
             validity
           ) do
      {:ok, Terms.drift(drift, requested, degraded)}
    end
  end

  defp segment_terms(%__MODULE__{} = pw) do
    Enum.map(pw.segments, fn seg ->
      {
        Epoch.datetime_tuple(seg.t0),
        Epoch.datetime_tuple(seg.t1),
        Epoch.datetime_tuple(seg.model.epoch),
        Terms.elements(seg.model)
      }
    end)
  end
end
