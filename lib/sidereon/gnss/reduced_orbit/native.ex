defmodule Sidereon.GNSS.ReducedOrbit.Native do
  @moduledoc false

  # What `Sidereon.GNSS.ReducedOrbit` and its piecewise form share: the terms of a
  # model and of a source for the native calls, and the results of them.

  alias Sidereon.CoreDefaults
  alias Sidereon.Elements
  alias Sidereon.GNSS.Core.Epoch
  alias Sidereon.GNSS.Core.Types
  alias Sidereon.GNSS.Core.Validation
  alias Sidereon.GNSS.ReducedOrbit
  alias Sidereon.GNSS.SP3
  alias Sidereon.NIF
  alias Sidereon.SGP4
  alias Sidereon.Validation.Numbers

  @max_u64 18_446_744_073_709_551_615

  def valid_model(model) when model in [:circular_secular, :eccentric_secular], do: {:ok, model}
  def valid_model(other), do: {:error, {:unsupported_model, other}}

  def frame_string(:ecef), do: {:ok, "ecef"}
  def frame_string(:gcrs), do: {:ok, "gcrs"}
  def frame_string(other), do: {:error, {:unsupported_frame, other}}

  def validity(opts) do
    case Keyword.get(opts, :validity, CoreDefaults.get(:time_tables, :validity)) do
      mode when mode in [:strict, :permissive] -> {:ok, Atom.to_string(mode)}
      _other -> {:error, {:invalid_option, :validity}}
    end
  end

  def sample_terms(samples) do
    Enum.map(samples, fn {epoch, {x, y, z}} ->
      {Epoch.datetime_tuple(epoch), x / 1.0, y / 1.0, z / 1.0}
    end)
  end

  # The flat element list of a native call: eight floats for a circular orbit, and
  # h and k after them for an eccentric one, which the native side tells by length.
  def elements(%ReducedOrbit{} = m) do
    circular = [
      m.a_m,
      m.e,
      m.i_rad,
      m.raan_rad,
      m.raan_rate_rad_s,
      m.raan_rate_j2_rad_s,
      m.arg_lat_rad,
      m.mean_motion_rad_s
    ]

    if m.model == "eccentric_secular", do: circular ++ [m.h, m.k], else: circular
  end

  # `fit` are the statistics known before the call.
  def orbit({model, epoch, elements, {rms_m, max_m, n_samples}}, scale, fit) do
    [a_m, e, i_rad, raan, raan_rate, raan_rate_j2, arg_lat, n | eccentric] = elements

    [h, k, arg_perigee_rad] =
      case eccentric do
        [] -> [nil, nil, nil]
        [_h, _k, _arg_perigee_rad] -> eccentric
      end

    %ReducedOrbit{
      model: Atom.to_string(model),
      # The fitter's t0, the earliest sample.
      epoch: Epoch.to_naive!(epoch),
      time_scale: scale,
      a_m: a_m,
      e: e,
      i_rad: i_rad,
      raan_rad: raan,
      raan_rate_rad_s: raan_rate,
      raan_rate_j2_rad_s: raan_rate_j2,
      arg_lat_rad: arg_lat,
      mean_motion_rad_s: n,
      h: h,
      k: k,
      arg_perigee_rad: arg_perigee_rad,
      fit: Map.merge(fit, %{rms_m: rms_m, max_m: max_m, n_samples: n_samples})
    }
  end

  def position({x, y, z}, degraded), do: %{x_m: x, y_m: y, z_m: z, degraded: degraded}

  def state({{x, y, z}, {vx, vy, vz}}, degraded) do
    %{
      position: %{x_m: x, y_m: y, z_m: z},
      velocity: %{vx_m_s: vx, vy_m_s: vy, vz_m_s: vz},
      degraded: degraded
    }
  end

  # `requested` beside `used` shows a report over a part of the samples.
  def drift({per_epoch, max_m, rms_m, index}, requested, degraded) do
    per_epoch = Enum.map(per_epoch, fn {epoch, error_m} -> %{epoch: Epoch.to_naive!(epoch), error_m: error_m} end)

    %{
      per_epoch: per_epoch,
      max_m: max_m,
      rms_m: rms_m,
      threshold_horizon: index && Enum.at(per_epoch, index).epoch,
      requested: requested,
      used: length(per_epoch),
      degraded: degraded
    }
  end

  # The term of a source, the name of its kind, and the time scale of its epochs.
  def source({%SP3{handle: handle}, satellite}, opts) when is_reference(handle) do
    cond do
      Keyword.has_key?(opts, :opsmode) ->
        {:error, {:unsupported_option, :opsmode}}

      match?({:ok, _system, _prn}, Types.parse_core_sat_id(satellite)) ->
        with_scale({handle, satellite}, "sp3")

      true ->
        {:error, {:bad_sat_id, satellite}}
    end
  end

  def source(%Elements{} = elements, opts) do
    with {:ok, opsmode} <- opsmode(opts),
         {:ok, elements_map} <- SGP4.to_nif_elements_map(elements),
         do: with_scale({elements_map, opsmode}, "sgp4")
  end

  def source(_other, _opts), do: {:error, :invalid_source}

  defp with_scale(term, kind) do
    case NIF.reduced_orbit_source_time_scale(term) do
      scale when is_binary(scale) -> {:ok, %{term: term, kind: kind, scale: scale}}
      {:error, _reason} = error -> error
    end
  end

  defp opsmode(opts) do
    case SGP4.opsmode_option(opts) do
      opsmode when opsmode in [:improved, :afspc] -> {:ok, opsmode}
      _other -> {:error, {:invalid_option, :opsmode}}
    end
  end

  # The epoch of the model is read in the time scale of the source.
  def same_scale(scale, scale), do: :ok
  def same_scale(model, source), do: {:error, {:time_scale_mismatch, model, source}}

  # `{start, end, cadence_s, max_steps}` and the window.
  def sampling(opts) do
    with {:ok, window} <- required(opts, :window),
         {:ok, {t0, t1} = window} <- Epoch.window(window),
         {:ok, cadence} <- required(opts, :cadence_s),
         {:ok, cadence_s} <- Validation.cadence(cadence),
         {:ok, max_steps} <- max_steps(Keyword.get(opts, :max_steps)) do
      {:ok, {Epoch.datetime_tuple(t0), Epoch.datetime_tuple(t1), cadence_s, max_steps}, window}
    end
  end

  def required(opts, key) do
    with :error <- Keyword.fetch(opts, key), do: {:error, {:missing_field, key}}
  end

  defp max_steps(nil), do: {:ok, nil}
  defp max_steps(steps) when is_integer(steps) and steps in 1..@max_u64, do: {:ok, steps}
  defp max_steps(_other), do: {:error, {:invalid_option, :max_steps}}

  def threshold(opts), do: Validation.threshold(Keyword.get(opts, :threshold_m, :infinity))

  def segment_s(value) do
    case Numbers.finite_float(value, on_error: :invalid_segment) do
      {:ok, segment_s} when segment_s > 0 -> {:ok, segment_s}
      _other -> {:error, :invalid_segment}
    end
  end
end
