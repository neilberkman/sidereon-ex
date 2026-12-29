defmodule Sidereon.GNSS.PPPCorrections do
  @moduledoc """
  Precomputed, state-independent PPP per-range corrections for the static-arc
  float/fixed solve: solid-earth tide, carrier-phase wind-up, and satellite
  antenna PCO/PCV.

  All three depend only on epoch geometry (Sun/Moon direction, satellite
  position, and a fixed reference receiver position), not on the estimated
  receiver coordinates, so they are computed once before the Gauss-Newton loop
  at the seed/approx position and looked up by the row builders and the shared
  `range_corrections_m` chokepoint. The Rust core owns the modeling and
  orchestration; this module keeps the Sidereon API shape, marshals parsed ANTEX
  calibration data across the NIF, and rebuilds the unchanged public maps.
  """

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Antex
  alias Sidereon.GNSS.Bias
  alias Sidereon.GNSS.Core.AntennaTerms
  alias Sidereon.GNSS.Core.Epoch
  alias Sidereon.GNSS.Core.Types
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SSR
  alias Sidereon.GNSS.System, as: GnssSystem
  alias Sidereon.GNSS.Time
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.OptionKeys

  @type vec3 :: {float(), float(), float()}

  @type t :: %{
          required(:tide) => %{optional(NaiveDateTime.t()) => vec3()},
          required(:windup_m) => %{optional({String.t(), NaiveDateTime.t()}) => float()},
          required(:sat_pco_ecef) => %{optional({String.t(), NaiveDateTime.t()}) => vec3()},
          required(:sat_pcv_m) => %{optional({String.t(), NaiveDateTime.t()}) => float()},
          required(:pole_tide) => %{optional(NaiveDateTime.t()) => vec3()},
          required(:ocean_loading) => %{optional(NaiveDateTime.t()) => vec3()},
          required(:code_bias_m) => %{optional({String.t(), NaiveDateTime.t()}) => float()},
          required(:diagnostics) => %{skips: [map()], warnings: [map()]},
          optional(:valid) => boolean(),
          optional(:degraded) => :before_coverage | :after_coverage | nil
        }

  @allowed_config_keys [
    :solid_earth_tide,
    :phase_windup,
    :satellite_antenna,
    :pole_tide,
    :ocean_loading,
    :code_bias,
    :validity,
    :solid_earth_tide_constants
  ]

  @allowed_code_bias_keys [
    :bias_set,
    :used_observables_per_sat,
    :used_observables_default,
    :clock_reference
  ]

  @doc """
  Build the precomputed correction tables for the arc.

  `config` keys (all optional; absent = that correction is off):

    * `:solid_earth_tide` - `true` to compute the per-epoch tide displacement.
    * `:phase_windup` - `true` to compute per-(sat,epoch) wind-up metres.
    * `:satellite_antenna` - `%{antex: %Antex{}, freq1: "G01", freq2: "G02"}` to
      compute per-(sat,epoch) satellite PCO (ECEF vector) and nadir PCV (metres).
    * `:pole_tide` - `%{xp_arcsec:, yp_arcsec:}` IERS polar-motion of the date to
      add the solid-earth pole-tide displacement (folded into the `tide` table).
    * `:ocean_loading` - `%{amplitude_m: rows, phase_deg: rows}` BLQ block, three
      rows (radial, west, south) of constituent coefficients, to add the ocean
      tide loading displacement (folded into the `tide` table). The engine does
      not embed BLQ data; the caller supplies the per-station block.
    * `:code_bias` - map or keyword list with `:bias_set` (`%Sidereon.GNSS.Bias.Set{}`),
      optional `:used_observables_per_sat` (`%{sat_id => {obs1, obs2}}`),
      optional `:used_observables_default` (`%{system => {obs1, obs2}}`), and
      optional `:clock_reference` (`nil` or `%{system => {obs1, obs2}}`).
      Computes per-(sat,epoch) clock-datum code-bias corrections in `:code_bias_m`
      and records missing-metadata or mismatch warnings in `:diagnostics`.
      Per-observation maps may also carry `:glonass_channel` (`-128..127` or `nil`).
    * `:validity` - `:strict` (default) or `:permissive` for UT1 table coverage.
    * `:solid_earth_tide_constants` - `:conventions` (default) or `:iers_routine`.

  The solves of `Sidereon.GNSS.PrecisePositioning` take the same options and compute these
  tables themselves. With `validity: :permissive` the `:degraded` key of the result here
  tells on which side of the UT1 table an instant lay.

  `ref_pos` is the reference receiver ECEF `{x,y,z}` (the solve seed/approx).
  """
  @spec build(SP3.t(), [map()], vec3(), keyword() | map()) :: {:ok, t()} | {:error, term()}
  def build(%SP3{handle: handle}, epochs, ref_pos, config) do
    with {:ok, config} <- normalize_config(config),
         {:ok, config} <- stated_config(config),
         {:ok, ref_pos} <- ecef_tuple(ref_pos, :ref_pos),
         {:ok, tide?} <- boolean_option(config, :solid_earth_tide, false),
         {:ok, windup?} <- boolean_option(config, :phase_windup, false),
         {:ok, sat_ant_term} <- satellite_antenna_term(Map.get(config, :satellite_antenna)),
         {:ok, pole_tide_term} <- normalize_pole_tide_option(Map.get(config, :pole_tide)),
         {:ok, ocean_loading_term} <- normalize_ocean_loading_option(Map.get(config, :ocean_loading)),
         {:ok, code_bias_term} <- normalize_code_bias_option(Map.get(config, :code_bias)),
         {:ok, {validity, tide_constants}} <- rules(config),
         {:ok, core_epochs} <- epoch_terms(epochs, windup? and is_nil(sat_ant_term)) do
      if not tide? and not windup? and is_nil(sat_ant_term) and is_nil(pole_tide_term) and
           is_nil(ocean_loading_term) and is_nil(code_bias_term) do
        {:ok, if(Map.has_key?(config, :validity), do: Map.merge(empty(), %{valid: true, degraded: nil}), else: empty())}
      else
        case NIF.ppp_corrections_build(
               handle,
               core_epochs,
               ref_pos,
               tide?,
               windup?,
               sat_ant_term,
               pole_tide_term,
               ocean_loading_term,
               code_bias_term,
               validity,
               tide_constants
             ) do
          {:ok,
           {tide, windup_m, sat_pco_ecef, sat_pcv_m, pole_tide, ocean_loading, {code_bias_m, diagnostics, degraded}}} ->
            epoch_by_index = epoch_index(epochs)

            result = %{
              tide: tide_map(tide, epoch_by_index),
              windup_m: sat_scalar_map(windup_m, epoch_by_index),
              sat_pco_ecef: sat_vector_map(sat_pco_ecef, epoch_by_index),
              sat_pcv_m: sat_scalar_map(sat_pcv_m, epoch_by_index),
              pole_tide: tide_map(pole_tide, epoch_by_index),
              ocean_loading: tide_map(ocean_loading, epoch_by_index),
              code_bias_m: sat_scalar_map(code_bias_m, epoch_by_index),
              diagnostics: diagnostics
            }

            result =
              if Map.has_key?(config, :validity) do
                Map.merge(result, %{valid: is_nil(degraded), degraded: degrade_reason(degraded)})
              else
                result
              end

            {:ok, result}

          {:error, _reason} = err ->
            err
        end
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ppp_corrections_build)
  end

  def build(_sp3, _epochs, _ref_pos, _config), do: {:error, :invalid_arguments}

  @doc "Empty correction tables (no precomputed corrections)."
  @spec empty() :: t()
  def empty do
    %{
      tide: %{},
      windup_m: %{},
      sat_pco_ecef: %{},
      sat_pcv_m: %{},
      pole_tide: %{},
      ocean_loading: %{},
      code_bias_m: %{},
      diagnostics: %{skips: [], warnings: []}
    }
  end

  defp normalize_config(config) when is_map(config) and not is_struct(config), do: {:ok, config}

  defp normalize_config(config) when is_list(config) do
    if Keyword.keyword?(config) do
      {:ok, Map.new(config)}
    else
      {:error, {:invalid_argument, :config}}
    end
  end

  defp normalize_config(_config), do: {:error, {:invalid_argument, :config}}

  defp stated_config(config) do
    with {:unknown, key} <- OptionKeys.only(config, @allowed_config_keys), do: {:error, {:invalid_option, key}}
  end

  defp validity_mode(:strict), do: {:ok, "strict"}
  defp validity_mode(:permissive), do: {:ok, "permissive"}
  defp validity_mode(_), do: {:error, {:invalid_argument, :validity}}

  defp tide_constants(:conventions), do: {:ok, "conventions"}
  defp tide_constants(:iers_routine), do: {:ok, "iers_routine"}
  defp tide_constants(_), do: {:error, {:invalid_argument, :solid_earth_tide_constants}}

  defp degrade_reason("before_coverage"), do: :before_coverage
  defp degrade_reason("after_coverage"), do: :after_coverage
  defp degrade_reason(_), do: nil

  defp boolean_option(config, key, default) do
    case Map.get(config, key, default) do
      value when is_boolean(value) -> {:ok, value}
      _other -> {:error, {:invalid_option, key}}
    end
  end

  defp ecef_tuple({x, y, z} = value, field) do
    Numbers.finite_vec3({x, y, z}, on_error: fn _ -> {:invalid_field, field, value} end)
  end

  defp ecef_tuple(value, field), do: {:error, {:invalid_field, field, value}}

  @doc false
  def normalize_pole_tide_option(nil), do: {:ok, nil}

  def normalize_pole_tide_option(%{xp_arcsec: xp, yp_arcsec: yp}) do
    with {:ok, xp_f} <- Numbers.finite_float(xp, on_error: fn _ -> {:invalid_option, :pole_tide} end),
         {:ok, yp_f} <- Numbers.finite_float(yp, on_error: fn _ -> {:invalid_option, :pole_tide} end) do
      {:ok, {xp_f, yp_f}}
    end
  end

  def normalize_pole_tide_option(_other), do: {:error, {:invalid_option, :pole_tide}}

  @doc false
  def normalize_ocean_loading_option(nil), do: {:ok, nil}

  def normalize_ocean_loading_option(%{amplitude_m: amplitude, phase_deg: phase})
      when is_list(amplitude) and is_list(phase) do
    with {:ok, amplitude} <- blq_rows(amplitude, :amplitude_m),
         {:ok, phase} <- blq_rows(phase, :phase_deg) do
      {:ok, {amplitude, phase}}
    end
  end

  def normalize_ocean_loading_option(_other), do: {:error, {:invalid_option, :ocean_loading}}

  # Three rows (radial, west, south); the core validates the per-row coefficient
  # count, so this only coerces finite numbers to floats and forwards.
  defp blq_rows(rows, field) when length(rows) == 3 do
    rows
    |> Enum.reduce_while({:ok, []}, fn
      row, {:ok, acc} when is_list(row) ->
        case blq_row(row, field) do
          {:ok, floats} -> {:cont, {:ok, [floats | acc]}}
          {:error, _} = err -> {:halt, err}
        end

      _row, _acc ->
        {:halt, {:error, {:invalid_option, field}}}
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      {:error, _} = err -> err
    end
  end

  defp blq_rows(_rows, field), do: {:error, {:invalid_option, field}}

  defp blq_row(row, field) do
    row
    |> Enum.reduce_while({:ok, []}, fn value, {:ok, acc} ->
      case Numbers.finite_float(value, on_error: fn _ -> {:invalid_option, field} end) do
        {:ok, float} -> {:cont, {:ok, [float | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, floats} -> {:ok, Enum.reverse(floats)}
      {:error, _} = err -> err
    end
  end

  @doc false
  def normalize_code_bias_option(nil), do: {:ok, nil}

  def normalize_code_bias_option(opt) when is_list(opt) do
    if Keyword.keyword?(opt),
      do: normalize_code_bias_option(Map.new(opt)),
      else: {:error, {:invalid_option, :code_bias}}
  end

  def normalize_code_bias_option(opt) when is_map(opt) and not is_struct(opt) do
    case OptionKeys.only(opt, @allowed_code_bias_keys) do
      {:ok, opt} ->
        with {:ok, handle} <- code_bias_set_handle(Map.get(opt, :bias_set)),
             {:ok, per_sat} <- code_bias_per_sat(Map.get(opt, :used_observables_per_sat, %{})),
             {:ok, defaults} <- code_bias_per_system(Map.get(opt, :used_observables_default, %{})),
             {:ok, clock_ref} <- code_bias_clock_reference(Map.get(opt, :clock_reference)) do
          {:ok, {handle, per_sat, defaults, clock_ref}}
        end

      {:unknown, _key} ->
        {:error, {:invalid_option, :code_bias}}
    end
  end

  def normalize_code_bias_option(_other), do: {:error, {:invalid_option, :code_bias}}

  defp code_bias_set_handle(%Bias.Set{handle: handle}) when is_reference(handle), do: {:ok, handle}
  defp code_bias_set_handle(_other), do: {:error, {:invalid_option, :code_bias}}

  defp code_bias_per_sat(map) when is_map(map) do
    map
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn
      {sat, {obs1, obs2}}, {:ok, acc, seen}
      when is_binary(sat) and is_binary(obs1) and is_binary(obs2) ->
        with {:ok, letter, prn} <- Types.parse_core_sat_id(sat),
             true <- String.trim(obs1) != "" and String.trim(obs2) != "",
             false <- MapSet.member?(seen, {letter, prn}) do
          canonical = letter <> String.pad_leading(Integer.to_string(prn), 2, "0")
          {:cont, {:ok, [{canonical, obs1, obs2} | acc], MapSet.put(seen, {letter, prn})}}
        else
          _ -> {:halt, {:error, {:invalid_option, :code_bias}}}
        end

      _other, _state ->
        {:halt, {:error, {:invalid_option, :code_bias}}}
    end)
    |> case do
      {:ok, entries, _seen} -> {:ok, Enum.reverse(entries)}
      {:error, _} = err -> err
    end
  end

  defp code_bias_per_sat(_other), do: {:error, {:invalid_option, :code_bias}}

  defp code_bias_clock_reference(nil), do: {:ok, nil}
  defp code_bias_clock_reference(map) when is_map(map), do: code_bias_per_system(map)
  defp code_bias_clock_reference(_other), do: {:error, {:invalid_option, :code_bias}}

  defp code_bias_per_system(map) when is_map(map) do
    map
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn
      {system, {obs1, obs2}}, {:ok, acc, seen}
      when is_binary(obs1) and is_binary(obs2) ->
        with {:ok, letter} <- GnssSystem.letter(system),
             true <- String.trim(obs1) != "" and String.trim(obs2) != "",
             false <- MapSet.member?(seen, letter) do
          {:cont, {:ok, [{letter, obs1, obs2} | acc], MapSet.put(seen, letter)}}
        else
          _ -> {:halt, {:error, {:invalid_option, :code_bias}}}
        end

      _other, _state ->
        {:halt, {:error, {:invalid_option, :code_bias}}}
    end)
    |> case do
      {:ok, entries, _seen} -> {:ok, Enum.reverse(entries)}
      {:error, _} = err -> err
    end
  end

  defp code_bias_per_system(_other), do: {:error, {:invalid_option, :code_bias}}

  # The rule for instants outside the UT1 table and the constants of the station tide, as the
  # labels the native functions read.
  @doc false
  def rules(config) do
    with {:ok, validity} <- validity_mode(Map.get(config, :validity, CoreDefaults.get(:time_tables, :validity))),
         {:ok, constants} <- tide_constants(Map.get(config, :solid_earth_tide_constants, :conventions)),
         do: {:ok, {validity, constants}}
  end

  @ssr_bias_keys [:code, :phase, :continuity]
  @stated_bias_keys [:epoch_index, :satellite_id, :ambiguity_id, :code_bias_m, :phase_bias_m]

  @doc false
  def normalize_ssr_biases_option(unstated) when unstated in [nil, false], do: {:ok, nil}
  def normalize_ssr_biases_option(true), do: stored_biases(%{})

  def normalize_ssr_biases_option({:stated, [_ | _] = rows}) do
    rows
    |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
      case stated_bias(row) do
        {:ok, term} -> {:cont, {:ok, [term | acc]}}
        :error -> {:halt, {:error, {:invalid_option, :ssr_biases}}}
      end
    end)
    |> case do
      {:ok, terms} -> {:ok, Enum.reverse(terms)}
      {:error, _} = error -> error
    end
  end

  def normalize_ssr_biases_option([]), do: stored_biases(%{})

  def normalize_ssr_biases_option(opts) when is_list(opts) do
    if Keyword.keyword?(opts),
      do: stored_biases(Map.new(opts)),
      else: {:error, {:invalid_option, :ssr_biases}}
  end

  def normalize_ssr_biases_option(opts) when is_map(opts) and not is_struct(opts), do: stored_biases(opts)
  def normalize_ssr_biases_option(_other), do: {:error, {:invalid_option, :ssr_biases}}

  # The biases of an SSR store that an arc asks for: `{code?, phase?, [{ambiguity, signal, token}]}`.
  @doc false
  def stored_biases(opts) do
    {default_code, default_phase} = NIF.precise_positioning_ssr_bias_options_default()

    with {:ok, opts} <- known_bias_options(opts),
         {:ok, code?} <- boolean_option(opts, :code, default_code),
         {:ok, phase?} <- boolean_option(opts, :phase, default_phase),
         {:ok, continuity} <- continuity_terms(Map.get(opts, :continuity, %{})),
         :ok <- if(phase? or continuity == [], do: :ok, else: {:error, {:option_requires, :continuity, :phase}}) do
      {:ok, {code?, phase?, continuity}}
    end
  end

  defp known_bias_options(opts) do
    with {:unknown, key} <- OptionKeys.only(opts, @ssr_bias_keys), do: {:error, {:invalid_option, key}}
  end

  defp continuity_terms(tokens) when is_map(tokens) and not is_struct(tokens) do
    tokens
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, terms} ->
      case continuity_term(entry) do
        {:error, _reason} = error -> {:halt, error}
        term -> {:cont, {:ok, [term | terms]}}
      end
    end)
    |> case do
      {:ok, terms} -> {:ok, Enum.reverse(terms)}
      {:error, _reason} = error -> error
    end
  end

  defp continuity_terms(_other), do: {:error, {:invalid_option, :continuity}}

  defp continuity_term({{ambiguity_id, signal}, token}) when is_binary(ambiguity_id) and is_binary(signal),
    do:
      if(SSR.continuity_token?(token),
        do: {ambiguity_id, signal, token},
        else: {:error, {:invalid_option, :acknowledged_token}}
      )

  defp continuity_term(_other), do: {:error, {:invalid_option, :continuity}}

  defp stated_bias(%{epoch_index: index, satellite_id: satellite} = row)
       when is_integer(index) and index >= 0 and is_binary(satellite) do
    ambiguity_id = Map.get(row, :ambiguity_id) || satellite

    with {:ok, row} <- OptionKeys.only(row, @stated_bias_keys),
         true <- is_binary(ambiguity_id) and valid_satellite_id?(satellite),
         {:ok, code_m} <- stated_metres(row[:code_bias_m]),
         {:ok, phase_m} <- stated_metres(row[:phase_bias_m]),
         false <- is_nil(code_m) and is_nil(phase_m) do
      {:ok, {index, satellite, ambiguity_id, code_m, phase_m}}
    else
      _ -> :error
    end
  end

  defp stated_bias(_other), do: :error

  defp stated_metres(nil), do: {:ok, nil}
  defp stated_metres(value), do: Numbers.finite_float(value, on_error: fn _ -> :ssr_biases end)

  @doc false
  def normalize_glonass_channel(nil), do: {:ok, nil}
  def normalize_glonass_channel(v) when is_integer(v) and v >= -128 and v <= 127, do: {:ok, v}
  def normalize_glonass_channel(value), do: {:error, {:invalid_field, :glonass_channel, value}}

  defp epoch_terms(epochs, needs_observation_frequency?) when is_list(epochs) do
    epochs
    |> Enum.reduce_while({:ok, []}, fn epoch, {:ok, acc} ->
      case epoch_term(epoch, needs_observation_frequency?) do
        {:ok, term} -> {:cont, {:ok, [term | acc]}}
        {:error, _reason} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, terms} -> {:ok, Enum.reverse(terms)}
      {:error, _reason} = err -> err
    end
  end

  defp epoch_terms(_epochs, _needs_observation_frequency?), do: {:error, {:invalid_argument, :epochs}}

  defp epoch_term(%{epoch: %NaiveDateTime{} = epoch, observations: observations}, needs_frequency?)
       when is_list(observations) do
    with {:ok, observation_terms} <- observation_terms(observations, needs_frequency?),
         {:ok, {jd_whole, jd_fraction}} <- Time.epoch_to_split_jd(epoch) do
      {:ok, {Epoch.datetime_tuple(epoch), jd_whole, jd_fraction, observation_terms}}
    end
  end

  defp epoch_term(epoch, _needs_frequency?), do: {:error, {:invalid_epoch, epoch}}

  defp observation_terms(observations, needs_frequency?) do
    observations
    |> Enum.reduce_while({:ok, []}, fn observation, {:ok, acc} ->
      case observation_term(observation, needs_frequency?) do
        {:ok, term} -> {:cont, {:ok, [term | acc]}}
        {:error, _reason} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, terms} -> {:ok, Enum.reverse(terms)}
      {:error, _reason} = err -> err
    end
  end

  defp observation_term(observation, needs_frequency?) when is_map(observation) do
    raw = Map.get(observation, :raw, observation)
    raw_channel = if is_map(raw), do: Map.get(raw, :glonass_channel)
    channel_in = if is_nil(raw_channel), do: Map.get(observation, :glonass_channel), else: raw_channel

    with {:ok, sat} <- satellite_id(observation),
         {:ok, f1} <- observation_frequency(raw, :f1_hz, needs_frequency?),
         {:ok, f2} <- observation_frequency(raw, :f2_hz, needs_frequency?),
         {:ok, channel} <- normalize_glonass_channel(channel_in) do
      {:ok, {sat, f1, f2, channel}}
    end
  end

  defp observation_term(observation, _needs_frequency?), do: {:error, {:invalid_observation, observation}}

  defp satellite_id(observation) do
    case Map.fetch(observation, :satellite_id) do
      {:ok, sat} when is_binary(sat) ->
        if valid_satellite_id?(sat) do
          {:ok, sat}
        else
          {:error, {:invalid_field, :satellite_id, sat}}
        end

      {:ok, value} ->
        {:error, {:invalid_field, :satellite_id, value}}

      :error ->
        {:error, {:missing_field, :satellite_id}}
    end
  end

  defp valid_satellite_id?(<<system::binary-size(1), prn::binary>>) do
    case {GnssSystem.letter(system), Integer.parse(prn)} do
      {{:ok, ^system}, {value, ""}} when value > 0 -> true
      _other -> false
    end
  end

  defp valid_satellite_id?(_sat), do: false

  defp observation_frequency(raw, key, true) when is_map(raw) do
    case Map.fetch(raw, key) do
      {:ok, value} ->
        with {:ok, float} <- Numbers.finite_float(value, on_error: fn _ -> {:invalid_field, key, value} end) do
          if float > 0.0, do: {:ok, float}, else: {:error, {:invalid_field, key, value}}
        end

      :error ->
        {:error, {:missing_field, key}}
    end
  end

  defp observation_frequency(raw, key, false) when is_map(raw) do
    case Map.get(raw, key, 0.0) do
      nil -> {:ok, 0.0}
      value -> Numbers.finite_float(value, on_error: fn _ -> {:invalid_field, key, value} end)
    end
  end

  defp observation_frequency(raw, _key, _required?), do: {:error, {:invalid_observation, raw}}

  defp satellite_antenna_term(nil), do: {:ok, nil}

  defp satellite_antenna_term(%{antex: %Antex{} = antex, freq1: freq1, freq2: freq2})
       when is_binary(freq1) and is_binary(freq2) do
    with {:ok, freq1_hz} <- AntennaTerms.frequency_hz(freq1),
         {:ok, freq2_hz} <- AntennaTerms.frequency_hz(freq2) do
      {:ok, {freq1, freq1_hz, freq2, freq2_hz, AntennaTerms.satellite_terms(antex)}}
    end
  end

  defp satellite_antenna_term(_sat_ant), do: {:error, {:invalid_option, :satellite_antenna}}

  defp epoch_index(epochs) do
    epochs
    |> Enum.with_index()
    |> Map.new(fn {%{epoch: epoch}, index} -> {index, epoch} end)
  end

  defp tide_map(entries, epoch_by_index) do
    Map.new(entries, fn {index, d_tide} -> {Map.fetch!(epoch_by_index, index), d_tide} end)
  end

  defp sat_scalar_map(entries, epoch_by_index) do
    Map.new(entries, fn {sat, index, value} ->
      {{sat, Map.fetch!(epoch_by_index, index)}, value}
    end)
  end

  defp sat_vector_map(entries, epoch_by_index) do
    Map.new(entries, fn {sat, index, vector} ->
      {{sat, Map.fetch!(epoch_by_index, index)}, vector}
    end)
  end
end
