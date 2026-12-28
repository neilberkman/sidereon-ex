defmodule Sidereon.GNSS.Velocity do
  @moduledoc """
  Recover receiver velocity and clock drift from one epoch of range-rate or
  Doppler observations against a precise SP3 or broadcast ephemeris source.

  The numerical model and least-squares solve live in the Rust GNSS core. This
  module preserves the Elixir API shape: input normalization, per-satellite
  option resolution, and public result/error maps.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.{Broadcast, SP3, Time}
  alias Sidereon.GNSS.Core.Types
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Validation.OptionKeys

  @typedoc "Three-component ECEF vector."
  @type vec3 :: {float(), float(), float()}

  @typedoc "Receiver ECEF position in metres."
  @type receiver :: vec3() | %{x_m: number(), y_m: number(), z_m: number()}

  @typedoc "One range-rate or Doppler observation."
  @type observation :: {String.t(), number()}

  @typedoc """
  Receiver velocity solve result with unit-variance state covariance.
  `extrapolated_sats` are the used satellites whose state was extrapolated past the
  records of the SP3 product.
  """
  @type result :: %{
          velocity_m_s: vec3(),
          speed_m_s: float(),
          clock_drift_s_s: float(),
          state_covariance: [[float()]],
          residuals_m_s: %{String.t() => float()},
          used_sats: [String.t()],
          extrapolated_sats: [String.t()],
          n_satellites: non_neg_integer()
        }

  @doc """
  Solve for receiver velocity and clock drift at one receive epoch.

  `observations` are `{satellite_id, value}` pairs. Values are pseudorange rates
  in m/s by default, or Doppler shifts in Hz with `observable: :doppler`.

  Doppler shifts need their carrier, and only they take it. State one of the two:

    * `:carrier_hz` - one carrier in Hz for every satellite
    * `:carrier_hz_by_sat` - a map from satellite id to the carrier in Hz, or a
      function of the satellite id that returns it. GLONASS satellites transmit on
      carriers of their own.

  A satellite without a carrier gives `{:error, {:missing_carrier, satellite_id}}`.
  """
  @spec solve(SP3.t() | Broadcast.t(), [observation()], NaiveDateTime.t(), receiver(), keyword()) ::
          {:ok, result()} | {:error, term()}
  @option_keys [:carrier_hz, :carrier_hz_by_sat, :light_time, :observable, :sagnac, :sat_clock_drift]
  def solve(source, observations, epoch, receiver_position, opts \\ [])

  def solve(%SP3{} = source, observations, %NaiveDateTime{} = epoch, receiver_position, opts)
      when is_list(observations) do
    do_solve(source, observations, epoch, receiver_position, opts)
  end

  def solve(%Broadcast{} = source, observations, %NaiveDateTime{} = epoch, receiver_position, opts)
      when is_list(observations) do
    do_solve(source, observations, epoch, receiver_position, opts)
  end

  def solve(%SP3{}, observations, %NaiveDateTime{}, _receiver, _opts) when not is_list(observations),
    do: {:error, :no_observations}

  def solve(%Broadcast{}, observations, %NaiveDateTime{}, _receiver, _opts) when not is_list(observations),
    do: {:error, :no_observations}

  defp do_solve(source, observations, epoch, receiver_position, opts) do
    observable = Keyword.get(opts, :observable, :range_rate)
    carrier_fun = carrier_hz_fun(Keyword.get(opts, :carrier_hz_by_sat), Keyword.get(opts, :carrier_hz))
    sat_drift_fun = sat_clock_drift_fun(Keyword.get(opts, :sat_clock_drift))
    light_time? = Keyword.get(opts, :light_time, CoreDefaults.get(:predict, :light_time))
    sagnac? = Keyword.get(opts, :sagnac, CoreDefaults.get(:predict, :sagnac))

    # Range rates have no carrier, and a carrier per satellite takes the place of the common one.
    idle =
      cond do
        observable == :range_rate -> [:carrier_hz_by_sat, :carrier_hz]
        opts[:carrier_hz_by_sat] != nil -> [:carrier_hz]
        true -> []
      end

    with :ok <- OptionKeys.idle(opts, idle),
         :ok <- ensure_nonempty(observations),
         {:ok, receiver} <- Types.normalize_ecef(receiver_position),
         {:ok, normalized} <- normalize_observations(observations, observable, carrier_fun),
         terms = observation_terms(normalized, sat_drift_fun),
         {:ok, core_result} <-
           core_solve(source, terms, epoch, receiver, observable, light_time?, sagnac?) do
      {:ok, to_result_map(core_result)}
    end
  end

  @doc """
  Convert a Doppler shift in Hz on the carrier `carrier_hz` to a pseudorange rate in m/s.

  A carrier that is not a positive number gives `{:error, {:invalid_carrier, carrier_hz}}`.
  """
  @spec doppler_to_range_rate(number(), number()) :: float() | {:error, term()}
  def doppler_to_range_rate(_doppler_hz, carrier_hz) when not is_number(carrier_hz) or carrier_hz <= 0,
    do: {:error, {:invalid_carrier, carrier_hz}}

  def doppler_to_range_rate(doppler_hz, carrier_hz) do
    NIF.velocity_doppler_to_range_rate(doppler_hz * 1.0, carrier_hz * 1.0)
  end

  @doc """
  Convert a pseudorange rate in m/s to a Doppler shift in Hz on the carrier `carrier_hz`.

  A carrier that is not a positive number gives `{:error, {:invalid_carrier, carrier_hz}}`.
  """
  @spec range_rate_to_doppler(number(), number()) :: float() | {:error, term()}
  def range_rate_to_doppler(_rho_dot_m_s, carrier_hz) when not is_number(carrier_hz) or carrier_hz <= 0,
    do: {:error, {:invalid_carrier, carrier_hz}}

  def range_rate_to_doppler(rho_dot_m_s, carrier_hz) do
    NIF.velocity_range_rate_to_doppler(rho_dot_m_s * 1.0, carrier_hz * 1.0)
  end

  defp ensure_nonempty([]), do: {:error, :no_observations}
  defp ensure_nonempty(_), do: :ok

  defp normalize_observations(observations, observable, carrier_fun) do
    Enum.reduce_while(observations, {:ok, [], MapSet.new()}, fn entry, {:ok, acc, seen} ->
      case normalize_one(entry, observable, carrier_fun) do
        {:ok, {sat, _system_letter, _prn, _value, _carrier} = normalized} ->
          if MapSet.member?(seen, sat) do
            {:halt, {:error, {:duplicate_observation, sat}}}
          else
            {:cont, {:ok, [normalized | acc], MapSet.put(seen, sat)}}
          end

        {:error, _} = err ->
          {:halt, err}
      end
    end)
    |> case do
      {:ok, acc, _seen} -> {:ok, Enum.reverse(acc)}
      {:error, _} = err -> err
    end
  end

  defp normalize_one({sat, value}, :range_rate, _carrier_fun) when is_binary(sat) and is_number(value) do
    with {:ok, system_letter, prn} <- Types.parse_sat_id(sat) do
      # The core does not read the carrier of a range rate.
      {:ok, {sat, system_letter, prn, value * 1.0, 0.0}}
    end
  end

  defp normalize_one({sat, value}, :doppler, carrier_fun) when is_binary(sat) and is_number(value) do
    with {:ok, system_letter, prn} <- Types.parse_sat_id(sat),
         {:ok, carrier} <- carrier_fun.(sat) do
      {:ok, {sat, system_letter, prn, value * 1.0, carrier}}
    end
  end

  defp normalize_one(entry, _observable, _carrier_fun), do: {:error, {:invalid_observation, entry}}

  defp observation_terms(normalized, sat_drift_fun) do
    Enum.map(normalized, fn {sat, system_letter, prn, value, carrier_hz} ->
      {system_letter, prn, value, carrier_hz, sat_drift_fun.(sat)}
    end)
  end

  defp core_solve(_source, [], _epoch, _receiver, _observable, _light_time?, _sagnac?),
    do: {:error, {:too_few_satellites, 0, 4}}

  defp core_solve(%SP3{handle: handle}, terms, epoch, receiver, observable, light_time?, sagnac?) do
    with {:ok, {jd_whole, jd_fraction}} <- Time.epoch_to_split_jd(epoch) do
      case NIF.sp3_velocity_solve(
             handle,
             terms,
             jd_whole,
             jd_fraction,
             receiver,
             Atom.to_string(observable),
             light_time?,
             sagnac?
           ) do
        {:ok, result} -> {:ok, result}
        {:error, _} = err -> err
        other -> {:error, other}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sp3_velocity_solve)
  end

  defp core_solve(%Broadcast{handle: handle}, terms, epoch, receiver, observable, light_time?, sagnac?) do
    with {:ok, t_j2000_s} <- Time.epoch_to_j2000_seconds_fractional(epoch) do
      case NIF.broadcast_velocity_solve(
             handle,
             terms,
             t_j2000_s,
             receiver,
             Atom.to_string(observable),
             light_time?,
             sagnac?
           ) do
        {:ok, result} -> {:ok, result}
        {:error, _} = err -> err
        other -> {:error, other}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_velocity_solve)
  end

  defp to_result_map({velocity, speed, clock_drift, state_covariance, residuals, used_sats, extrapolated}) do
    %{
      velocity_m_s: velocity,
      speed_m_s: speed,
      clock_drift_s_s: clock_drift,
      state_covariance: state_covariance,
      residuals_m_s: Map.new(residuals),
      used_sats: used_sats,
      extrapolated_sats: extrapolated,
      n_satellites: length(used_sats)
    }
  end

  defp carrier_hz_fun(nil, nil), do: fn sat -> {:error, {:missing_carrier, sat}} end
  defp carrier_hz_fun(nil, common_hz), do: fn sat -> normalize_carrier(common_hz, sat) end

  defp carrier_hz_fun(map, _common_hz) when is_map(map) do
    fn sat ->
      case Map.fetch(map, sat) do
        {:ok, nil} -> {:error, {:missing_carrier, sat}}
        {:ok, hz} -> normalize_carrier(hz, sat)
        :error -> {:error, {:missing_carrier, sat}}
      end
    end
  end

  defp carrier_hz_fun(fun, _common_hz) when is_function(fun, 1) do
    fn sat ->
      case fun.(sat) do
        nil -> {:error, {:missing_carrier, sat}}
        hz -> normalize_carrier(hz, sat)
      end
    end
  end

  defp normalize_carrier(carrier, _sat) when is_number(carrier) and carrier > 0, do: {:ok, carrier * 1.0}

  defp normalize_carrier(_carrier, sat), do: {:error, {:invalid_carrier, sat}}

  defp sat_clock_drift_fun(nil), do: fn _sat -> 0.0 end

  defp sat_clock_drift_fun(map) when is_map(map), do: fn sat -> (map[sat] || 0.0) * 1.0 end

  defp sat_clock_drift_fun(fun) when is_function(fun, 1), do: fn sat -> fun.(sat) * 1.0 end
end
