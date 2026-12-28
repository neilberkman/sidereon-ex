defmodule Sidereon.GNSS.Signal.Analysis do
  @moduledoc """
  Closed-form GNSS signal spectrum and tracking metrics.

  This module is a thin Elixir boundary over the core signal-analysis formulas.
  Modulations are plain maps built by the constructor functions; metric calls
  return `{:ok, value}` or `{:error, reason}`.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.GNSS.Signal.Analysis
  alias Sidereon.NIF

  @dll_jitter_keys [
    :cn0_db_hz,
    :correlator_spacing_chips,
    :integration_time_s,
    :loop_bandwidth_hz,
    :receiver_bandwidth_hz
  ]

  defmodule InterferenceTerm do
    @moduledoc """
    Interfering signal and received power for C/N0 degradation metrics.
    """

    @enforce_keys [:modulation, :power_ratio_to_carrier]
    defstruct [:modulation, :power_ratio_to_carrier]

    @type t :: %__MODULE__{
            modulation: Analysis.modulation(),
            power_ratio_to_carrier: number()
          }

    @doc """
    Build an interference term.
    """
    @spec new(Analysis.modulation(), number()) :: t()
    def new(modulation, power_ratio_to_carrier) do
      %__MODULE__{modulation: modulation, power_ratio_to_carrier: power_ratio_to_carrier}
    end
  end

  defmodule DllTrackingOptions do
    @moduledoc """
    Inputs for code-tracking thermal-noise metrics.
    """

    @enforce_keys [
      :cn0_db_hz,
      :loop_bandwidth_hz,
      :integration_time_s,
      :correlator_spacing_chips,
      :receiver_bandwidth_hz
    ]
    defstruct [
      :cn0_db_hz,
      :loop_bandwidth_hz,
      :integration_time_s,
      :correlator_spacing_chips,
      :receiver_bandwidth_hz
    ]

    @type t :: %__MODULE__{
            cn0_db_hz: number(),
            loop_bandwidth_hz: number(),
            integration_time_s: number(),
            correlator_spacing_chips: number(),
            receiver_bandwidth_hz: number()
          }

    @doc """
    Build DLL tracking options.
    """
    @spec new(number(), number(), number(), number(), number()) :: t()
    def new(cn0_db_hz, loop_bandwidth_hz, integration_time_s, correlator_spacing_chips, receiver_bandwidth_hz) do
      %__MODULE__{
        cn0_db_hz: cn0_db_hz,
        loop_bandwidth_hz: loop_bandwidth_hz,
        integration_time_s: integration_time_s,
        correlator_spacing_chips: correlator_spacing_chips,
        receiver_bandwidth_hz: receiver_bandwidth_hz
      }
    end
  end

  defmodule MultipathOptions do
    @moduledoc """
    Inputs for one-path specular multipath envelope metrics.
    """

    @enforce_keys [:multipath_to_direct_ratio, :correlator_spacing_chips, :receiver_bandwidth_hz]
    defstruct [:multipath_to_direct_ratio, :correlator_spacing_chips, :receiver_bandwidth_hz]

    @type t :: %__MODULE__{
            multipath_to_direct_ratio: number(),
            correlator_spacing_chips: number(),
            receiver_bandwidth_hz: number()
          }

    @doc """
    Build multipath-envelope options.
    """
    @spec new(number(), number(), number()) :: t()
    def new(multipath_to_direct_ratio, correlator_spacing_chips, receiver_bandwidth_hz) do
      %__MODULE__{
        multipath_to_direct_ratio: multipath_to_direct_ratio,
        correlator_spacing_chips: correlator_spacing_chips,
        receiver_bandwidth_hz: receiver_bandwidth_hz
      }
    end
  end

  @typedoc "Navigation-signal modulation descriptor."
  @type modulation ::
          %{kind: :bpsk, order: number()}
          | %{kind: :boc_sine, m: number(), n: number()}
          | %{kind: :boc_cosine, m: number(), n: number()}
          | %{kind: :mboc_6_1_1_over_11}
          | %{kind: :tmboc_6_1_4_over_33}
          | %{kind: :cboc_6_1_1_over_11, sign: :plus | :minus}
          | %{kind: :weighted, components: [{number(), modulation()}]}

  @typedoc "DLL thermal-noise options."
  @type dll_options ::
          DllTrackingOptions.t()
          | %{
              cn0_db_hz: number(),
              loop_bandwidth_hz: number(),
              integration_time_s: number(),
              correlator_spacing_chips: number(),
              receiver_bandwidth_hz: number()
            }

  @typedoc "Multipath-envelope options."
  @type multipath_options ::
          MultipathOptions.t()
          | %{
              multipath_to_direct_ratio: number(),
              correlator_spacing_chips: number(),
              receiver_bandwidth_hz: number()
            }

  @typedoc "DLL jitter result."
  @type jitter :: %{
          seconds: float(),
          chips: float(),
          meters: float(),
          squaring_loss: float()
        }

  @typedoc "One multipath-envelope point."
  @type multipath_point :: %{
          delay_chips: float(),
          delay_s: float(),
          in_phase_chips: float(),
          in_phase_s: float(),
          in_phase_m: float(),
          anti_phase_chips: float(),
          anti_phase_s: float(),
          anti_phase_m: float(),
          running_average_chips: float(),
          running_average_s: float(),
          running_average_m: float()
        }

  @doc """
  Build a BPSK(n) modulation descriptor.
  """
  @spec bpsk(number()) :: modulation()
  def bpsk(order), do: %{kind: :bpsk, order: order / 1.0}

  @doc """
  Build the BPSK(1) modulation descriptor.
  """
  @spec bpsk1() :: modulation()
  def bpsk1, do: %{kind: :bpsk, order: 1.0}

  @doc """
  Build a sine-phased BOC(m,n) modulation descriptor.
  """
  @spec boc_sine(number(), number()) :: modulation()
  def boc_sine(m, n), do: %{kind: :boc_sine, m: m / 1.0, n: n / 1.0}

  @doc """
  Build a cosine-phased BOC(m,n) modulation descriptor.
  """
  @spec boc_cosine(number(), number()) :: modulation()
  def boc_cosine(m, n), do: %{kind: :boc_cosine, m: m / 1.0, n: n / 1.0}

  @doc """
  Build the normalized MBOC(6,1,1/11) modulation descriptor.
  """
  @spec mboc_6_1_1_over_11() :: modulation()
  def mboc_6_1_1_over_11, do: %{kind: :mboc_6_1_1_over_11}

  @doc """
  Build the GPS L1C pilot TMBOC(6,1,4/33) modulation descriptor.
  """
  @spec tmboc_6_1_4_over_33() :: modulation()
  def tmboc_6_1_4_over_33, do: %{kind: :tmboc_6_1_4_over_33}

  @doc """
  Build the Galileo E1 CBOC(6,1,1/11) modulation descriptor.

  The E1-B data component adds its two subcarriers (`:plus`) and the E1-C pilot component
  subtracts them (`:minus`). `mboc_6_1_1_over_11/0` is the spectrum of both together.
  """
  @spec cboc_6_1_1_over_11(:plus | :minus) :: modulation()
  def cboc_6_1_1_over_11(sign) when sign in [:plus, :minus], do: %{kind: :cboc_6_1_1_over_11, sign: sign}

  @doc """
  Build a modulation descriptor from `{weight, modulation}` pairs, whose spectra add up with
  their weights.

  The weights are positive and add up to one; a function that evaluates others returns an error.
  """
  @spec weighted([{number(), modulation()}]) :: modulation()
  def weighted([{_weight, _modulation} | _] = components), do: %{kind: :weighted, components: components}

  @doc """
  Return the reference chipping-rate unit used by BPSK and BOC, in hertz.
  """
  @spec signal_reference_chip_rate_hz() :: float()
  def signal_reference_chip_rate_hz, do: NIF.signal_analysis_reference_chip_rate_hz()

  @doc """
  Return the receiver bandwidth used by the Betz L1 SSC fixture, in hertz.
  """
  @spec signal_betz_l1_receiver_bandwidth_hz() :: float()
  def signal_betz_l1_receiver_bandwidth_hz, do: NIF.signal_analysis_betz_l1_receiver_bandwidth_hz()

  @doc """
  Return the stable core label for a modulation descriptor.
  """
  @spec label(modulation()) :: {:ok, String.t()} | {:error, term()}
  def label(modulation), do: NIF.signal_analysis_modulation_label(modulation_term(modulation))

  @doc """
  Return the code rate in hertz when the modulation has one unambiguous rate.
  """
  @spec code_rate_hz(modulation()) :: {:ok, float()} | {:error, term()}
  def code_rate_hz(modulation), do: NIF.signal_analysis_modulation_code_rate_hz(modulation_term(modulation))

  @doc """
  Return normalized PSD values in `1/Hz` at one offset or a list of offsets.
  """
  @spec psd_hz(modulation(), number() | [number()]) :: {:ok, float() | [float()]} | {:error, term()}
  def psd_hz(modulation, offset_hz) when is_number(offset_hz) do
    case psd_hz(modulation, [offset_hz]) do
      {:ok, [value]} -> {:ok, value}
      other -> other
    end
  end

  def psd_hz(modulation, offsets_hz) when is_list(offsets_hz) do
    NIF.signal_analysis_psd_hz(modulation_term(modulation), Enum.map(offsets_hz, &(&1 / 1.0)))
  end

  @doc """
  Alias for `psd_hz/2` matching the Python module-level helper name.
  """
  @spec signal_psd_hz(modulation(), number()) :: {:ok, float()} | {:error, term()}
  def signal_psd_hz(modulation, offset_hz) when is_number(offset_hz), do: psd_hz(modulation, offset_hz)

  @doc """
  Alias for vector PSD evaluation matching the Python module-level helper name.
  """
  @spec signal_psd(modulation(), [number()]) :: {:ok, [float()]} | {:error, term()}
  def signal_psd(modulation, offsets_hz) when is_list(offsets_hz), do: psd_hz(modulation, offsets_hz)

  @doc """
  Return signal power inside a two-sided receiver bandwidth.
  """
  @spec power_in_band(modulation(), number()) :: {:ok, float()} | {:error, term()}
  def power_in_band(modulation, receiver_bandwidth_hz) do
    NIF.signal_analysis_power_in_band(modulation_term(modulation), receiver_bandwidth_hz / 1.0)
  end

  @doc """
  Alias for `power_in_band/2` matching the Python module-level helper name.
  """
  @spec signal_power_in_band(modulation(), number()) :: {:ok, float()} | {:error, term()}
  def signal_power_in_band(modulation, receiver_bandwidth_hz), do: power_in_band(modulation, receiver_bandwidth_hz)

  @doc """
  Return the fraction of total signal power inside a two-sided receiver bandwidth.
  """
  @spec fraction_power(modulation(), number()) :: {:ok, float()} | {:error, term()}
  def fraction_power(modulation, receiver_bandwidth_hz) do
    NIF.signal_analysis_fraction_power(modulation_term(modulation), receiver_bandwidth_hz / 1.0)
  end

  @doc """
  Alias for `fraction_power/2` matching the Python module-level helper name.
  """
  @spec signal_fraction_power_in_band(modulation(), number()) :: {:ok, float()} | {:error, term()}
  def signal_fraction_power_in_band(modulation, receiver_bandwidth_hz),
    do: fraction_power(modulation, receiver_bandwidth_hz)

  @doc """
  Return RMS bandwidth over a two-sided receiver bandwidth, in hertz.
  """
  @spec rms_bandwidth_hz(modulation(), number()) :: {:ok, float()} | {:error, term()}
  def rms_bandwidth_hz(modulation, receiver_bandwidth_hz) do
    NIF.signal_analysis_rms_bandwidth_hz(modulation_term(modulation), receiver_bandwidth_hz / 1.0)
  end

  @doc """
  Alias for `rms_bandwidth_hz/2` matching the Python module-level helper name.
  """
  @spec signal_rms_bandwidth_hz(modulation(), number()) :: {:ok, float()} | {:error, term()}
  def signal_rms_bandwidth_hz(modulation, receiver_bandwidth_hz),
    do: rms_bandwidth_hz(modulation, receiver_bandwidth_hz)

  @doc """
  Return spectral separation coefficient in hertz.
  """
  @spec ssc_hz(modulation(), modulation(), number()) :: {:ok, float()} | {:error, term()}
  def ssc_hz(desired, interference, receiver_bandwidth_hz) do
    NIF.signal_analysis_ssc_hz(
      modulation_term(desired),
      modulation_term(interference),
      receiver_bandwidth_hz / 1.0
    )
  end

  @doc """
  Alias for `ssc_hz/3` matching the Python module-level helper name.
  """
  @spec signal_spectral_separation_coefficient_hz(modulation(), modulation(), number()) ::
          {:ok, float()} | {:error, term()}
  def signal_spectral_separation_coefficient_hz(desired, interference, receiver_bandwidth_hz) do
    ssc_hz(desired, interference, receiver_bandwidth_hz)
  end

  @doc """
  Return spectral separation coefficient in decibel-hertz.
  """
  @spec ssc_db_hz(modulation(), modulation(), number()) :: {:ok, float()} | {:error, term()}
  def ssc_db_hz(desired, interference, receiver_bandwidth_hz) do
    NIF.signal_analysis_ssc_db_hz(
      modulation_term(desired),
      modulation_term(interference),
      receiver_bandwidth_hz / 1.0
    )
  end

  @doc """
  Alias for `ssc_db_hz/3` matching the Python module-level helper name.
  """
  @spec signal_spectral_separation_coefficient_db_hz(modulation(), modulation(), number()) ::
          {:ok, float()} | {:error, term()}
  def signal_spectral_separation_coefficient_db_hz(desired, interference, receiver_bandwidth_hz) do
    ssc_db_hz(desired, interference, receiver_bandwidth_hz)
  end

  @doc """
  Return the spectral separation coefficient against white interference.
  """
  @spec white_noise_spectral_separation_hz(modulation(), number()) :: {:ok, float()} | {:error, term()}
  def white_noise_spectral_separation_hz(desired, receiver_bandwidth_hz) do
    NIF.signal_analysis_white_noise_ssc_hz(modulation_term(desired), receiver_bandwidth_hz / 1.0)
  end

  @doc """
  Alias for `white_noise_spectral_separation_hz/2` matching the Python module-level helper name.
  """
  @spec signal_white_noise_spectral_separation_hz(modulation(), number()) :: {:ok, float()} | {:error, term()}
  def signal_white_noise_spectral_separation_hz(desired, receiver_bandwidth_hz) do
    white_noise_spectral_separation_hz(desired, receiver_bandwidth_hz)
  end

  @doc """
  Return effective C/N0 after finite-band interference terms.

  Each interference is a map with `:modulation` and
  `:power_ratio_to_carrier`.
  """
  @spec effective_cn0_degradation(modulation(), number(), number(), [map()]) ::
          {:ok, %{effective_cn0_hz: float(), effective_cn0_db_hz: float(), degradation_db: float()}}
          | {:error, term()}
  def effective_cn0_degradation(desired, cn0_db_hz, receiver_bandwidth_hz, interferences) do
    case NIF.signal_analysis_effective_cn0_degradation(
           modulation_term(desired),
           cn0_db_hz / 1.0,
           receiver_bandwidth_hz / 1.0,
           Enum.map(interferences, &interference_term/1)
         ) do
      {:ok, {effective_cn0_hz, effective_cn0_db_hz, degradation_db}} ->
        {:ok,
         %{
           effective_cn0_hz: effective_cn0_hz,
           effective_cn0_db_hz: effective_cn0_db_hz,
           degradation_db: degradation_db
         }}

      {:error, _reason} = err ->
        err
    end
  end

  @doc """
  Alias for `effective_cn0_degradation/4` matching the Python module-level helper name.
  """
  @spec signal_effective_cn0_degradation(modulation(), number(), number(), [map() | InterferenceTerm.t()]) ::
          {:ok, %{effective_cn0_hz: float(), effective_cn0_db_hz: float(), degradation_db: float()}}
          | {:error, term()}
  def signal_effective_cn0_degradation(desired, cn0_db_hz, receiver_bandwidth_hz, interferences) do
    effective_cn0_degradation(desired, cn0_db_hz, receiver_bandwidth_hz, interferences)
  end

  @doc """
  Return early-late DLL thermal-noise jitter.

  `processing` is `:coherent` or `:non_coherent`.
  """
  @spec dll_jitter(modulation(), dll_options(), :coherent | :non_coherent) :: {:ok, jitter()} | {:error, term()}
  @option_keys {@dll_jitter_keys, at: 1, other: true}
  def dll_jitter(modulation, options, processing \\ :coherent) do
    case NIF.signal_analysis_dll_jitter(
           modulation_term(modulation),
           dll_options_term(options),
           Atom.to_string(processing)
         ) do
      {:ok, tuple} -> {:ok, jitter_map(tuple)}
      {:error, _reason} = err -> err
    end
  end

  @doc """
  Alias for `dll_jitter/3` matching the Python module-level helper name.
  """
  @spec signal_dll_thermal_noise_jitter(modulation(), dll_options(), :coherent | :non_coherent) ::
          {:ok, jitter()} | {:error, term()}
  def signal_dll_thermal_noise_jitter(modulation, options, processing) do
    dll_jitter(modulation, options, processing)
  end

  @doc """
  Return the DLL lower bound for code-delay tracking jitter.
  """
  @spec dll_lower_bound(modulation(), dll_options()) :: {:ok, jitter()} | {:error, term()}
  @option_keys {@dll_jitter_keys, other: true}
  def dll_lower_bound(modulation, options) do
    case NIF.signal_analysis_dll_lower_bound(modulation_term(modulation), dll_options_term(options)) do
      {:ok, tuple} -> {:ok, jitter_map(tuple)}
      {:error, _reason} = err -> err
    end
  end

  @doc """
  Alias for `dll_lower_bound/2` matching the Python module-level helper name.
  """
  @spec signal_dll_lower_bound(modulation(), dll_options()) :: {:ok, jitter()} | {:error, term()}
  def signal_dll_lower_bound(modulation, options), do: dll_lower_bound(modulation, options)

  @doc """
  Return a one-path early-late multipath envelope on the supplied delay grid.
  """
  @spec multipath_envelope(modulation(), multipath_options(), [number()]) ::
          {:ok, [multipath_point()]} | {:error, term()}
  @option_keys {[:correlator_spacing_chips, :multipath_to_direct_ratio, :receiver_bandwidth_hz], at: 1, other: true}
  def multipath_envelope(modulation, options, delay_chips) when is_list(delay_chips) do
    case NIF.signal_analysis_multipath_envelope(
           modulation_term(modulation),
           multipath_options_term(options),
           Enum.map(delay_chips, &(&1 / 1.0))
         ) do
      {:ok, points} -> {:ok, Enum.map(points, &multipath_point_map/1)}
      {:error, _reason} = err -> err
    end
  end

  @doc """
  Alias for `multipath_envelope/3` matching the Python module-level helper name.
  """
  @spec signal_multipath_error_envelope(modulation(), multipath_options(), [number()]) ::
          {:ok, [multipath_point()]} | {:error, term()}
  def signal_multipath_error_envelope(modulation, options, delay_chips) do
    multipath_envelope(modulation, options, delay_chips)
  end

  defp modulation_term(%{kind: :bpsk, order: order}), do: native("bpsk", %{order: order / 1.0})
  defp modulation_term(%{kind: :boc_sine, m: m, n: n}), do: native("boc_sine", %{m: m / 1.0, n: n / 1.0})
  defp modulation_term(%{kind: :boc_cosine, m: m, n: n}), do: native("boc_cosine", %{m: m / 1.0, n: n / 1.0})
  defp modulation_term(%{kind: :mboc_6_1_1_over_11}), do: native("mboc_6_1_1_over_11")
  defp modulation_term(%{kind: :tmboc_6_1_4_over_33}), do: native("tmboc_6_1_4_over_33")

  defp modulation_term(%{kind: :cboc_6_1_1_over_11, sign: sign}),
    do: native("cboc_6_1_1_over_11", %{sign: Atom.to_string(sign)})

  defp modulation_term(%{kind: :weighted, components: components}) do
    native("weighted", %{
      components: Enum.map(components, fn {weight, part} -> {weight / 1.0, modulation_term(part)} end)
    })
  end

  defp modulation_term({:bpsk, order}), do: modulation_term(bpsk(order))
  defp modulation_term({:boc_sine, m, n}), do: modulation_term(boc_sine(m, n))
  defp modulation_term({:boc_cosine, m, n}), do: modulation_term(boc_cosine(m, n))
  defp modulation_term(:mboc_6_1_1_over_11), do: modulation_term(mboc_6_1_1_over_11())
  defp modulation_term(:tmboc_6_1_4_over_33), do: modulation_term(tmboc_6_1_4_over_33())

  defp native(kind, parameters \\ %{}),
    do: Map.merge(%{kind: kind, order: nil, m: nil, n: nil, sign: nil, components: nil}, parameters)

  defp interference_term(%{modulation: modulation, power_ratio_to_carrier: ratio}) do
    %{modulation: modulation_term(modulation), power_ratio_to_carrier: ratio / 1.0}
  end

  defp dll_options_term(options) do
    %{
      cn0_db_hz: field!(options, :cn0_db_hz) / 1.0,
      loop_bandwidth_hz: field!(options, :loop_bandwidth_hz) / 1.0,
      integration_time_s: field!(options, :integration_time_s) / 1.0,
      correlator_spacing_chips: field!(options, :correlator_spacing_chips) / 1.0,
      receiver_bandwidth_hz: field!(options, :receiver_bandwidth_hz) / 1.0
    }
  end

  defp multipath_options_term(options) do
    %{
      multipath_to_direct_ratio: field!(options, :multipath_to_direct_ratio) / 1.0,
      correlator_spacing_chips: field!(options, :correlator_spacing_chips) / 1.0,
      receiver_bandwidth_hz: field!(options, :receiver_bandwidth_hz) / 1.0
    }
  end

  defp jitter_map({seconds, chips, meters, squaring_loss}) do
    %{seconds: seconds, chips: chips, meters: meters, squaring_loss: squaring_loss}
  end

  defp multipath_point_map(point), do: point

  defp field!(map, key) when is_map(map), do: Map.fetch!(map, key)
  defp field!(keyword, key) when is_list(keyword), do: Keyword.fetch!(keyword, key)
end
