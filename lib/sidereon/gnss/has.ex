defmodule Sidereon.GNSS.HAS do
  @moduledoc """
  Galileo High Accuracy Service (HAS) MT1 message codec, mask context, sentinel
  constants, and reference-epoch / validity-interval helpers.
  """

  alias Sidereon.NIF

  @type system :: :gps | :glonass | :galileo | :beidou | :qzss | :sbas | :navic
  @type time_scale :: :gpst | :gst | :bdt | :utc | :tai | :tt | :tdb | :glonasst

  defmodule Header do
    @moduledoc "Galileo HAS MT1 header."
    @enforce_keys [
      :toh_s,
      :mask,
      :orbit,
      :clock_full_set,
      :clock_subset,
      :code_bias,
      :phase_bias,
      :reserved,
      :mask_id,
      :iod_set_id
    ]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            toh_s: non_neg_integer(),
            mask: boolean(),
            orbit: boolean(),
            clock_full_set: boolean(),
            clock_subset: boolean(),
            code_bias: boolean(),
            phase_bias: boolean(),
            reserved: non_neg_integer(),
            mask_id: non_neg_integer(),
            iod_set_id: non_neg_integer()
          }
  end

  defmodule GnssMask do
    @moduledoc "Per-constellation HAS MT1 satellite and signal mask."
    alias Sidereon.GNSS.HAS

    @enforce_keys [:system, :satellites, :signals, :cell_mask, :nav_message]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            system: HAS.system(),
            satellites: [pos_integer()],
            signals: [non_neg_integer()],
            cell_mask: [boolean()] | nil,
            nav_message: non_neg_integer()
          }
  end

  defmodule MaskBlock do
    @moduledoc "HAS MT1 mask block."
    @enforce_keys [:systems, :reserved]
    defstruct @enforce_keys

    @type t :: %__MODULE__{systems: [GnssMask.t()], reserved: non_neg_integer()}
  end

  defmodule OrbitCorrection do
    @moduledoc "Single-satellite HAS orbit correction."
    @enforce_keys [:sat, :nav_message, :iode, :radial_m, :along_m, :cross_m]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            sat: String.t(),
            nav_message: non_neg_integer(),
            iode: non_neg_integer(),
            radial_m: float() | nil,
            along_m: float() | nil,
            cross_m: float() | nil
          }
  end

  defmodule OrbitBlock do
    @moduledoc "HAS MT1 orbit correction block."
    @enforce_keys [:validity_interval, :records]
    defstruct @enforce_keys

    @type t :: %__MODULE__{validity_interval: non_neg_integer(), records: [OrbitCorrection.t()]}
  end

  defmodule ClockSystem do
    @moduledoc "Per-constellation HAS clock delta multiplier entry."
    alias Sidereon.GNSS.HAS

    @enforce_keys [:system, :multiplier_index]
    defstruct @enforce_keys

    @type t :: %__MODULE__{system: HAS.system(), multiplier_index: non_neg_integer()}
  end

  defmodule ClockCorrection do
    @moduledoc "Single-satellite HAS clock correction."
    @enforce_keys [:sat, :nav_message, :correction_m, :do_not_use]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            sat: String.t(),
            nav_message: non_neg_integer(),
            correction_m: float() | nil,
            do_not_use: boolean()
          }
  end

  defmodule ClockBlock do
    @moduledoc "HAS MT1 clock full-set or subset correction block."
    @enforce_keys [:validity_interval, :systems, :records]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            validity_interval: non_neg_integer(),
            systems: [ClockSystem.t()],
            records: [ClockCorrection.t()]
          }
  end

  defmodule CodeBias do
    @moduledoc "Single-cell HAS code bias correction."
    @enforce_keys [:sat, :signal_id, :bias_m]
    defstruct @enforce_keys

    @type t :: %__MODULE__{sat: String.t(), signal_id: non_neg_integer(), bias_m: float() | nil}
  end

  defmodule CodeBiasBlock do
    @moduledoc "HAS MT1 code-bias correction block."
    @enforce_keys [:validity_interval, :records]
    defstruct @enforce_keys

    @type t :: %__MODULE__{validity_interval: non_neg_integer(), records: [CodeBias.t()]}
  end

  defmodule PhaseBias do
    @moduledoc "Single-cell HAS phase bias correction."

    alias Sidereon.NIF

    @enforce_keys [:sat, :signal_id, :bias_cycles, :discontinuity_indicator]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            sat: String.t(),
            signal_id: non_neg_integer(),
            bias_cycles: float() | :nan | :infinity | :neg_infinity | nil,
            discontinuity_indicator: non_neg_integer()
          }

    @type conversion ::
            {:available, %{bias_m: float(), frequency_hz: float()}}
            | :transmitted_unavailable
            | :unknown_signal
            | :invalid_input

    @doc "Convert phase bias cycles to metres using the HAS carrier frequency table."
    @spec conversion(t()) :: conversion()
    def conversion(%__MODULE__{sat: sat, signal_id: signal_id, bias_cycles: bias_cycles, discontinuity_indicator: pdi}) do
      NIF.has_phase_bias_conversion(sat, signal_id, bias_cycles, pdi)
    end

    @doc "Derived phase bias in metres, or `nil` when unavailable, unknown signal, or invalid."
    @spec bias_m(t()) :: float() | nil
    def bias_m(%__MODULE__{sat: sat, signal_id: signal_id, bias_cycles: bias_cycles, discontinuity_indicator: pdi}) do
      NIF.has_phase_bias_m(sat, signal_id, bias_cycles, pdi)
    end
  end

  defmodule PhaseBiasBlock do
    @moduledoc "HAS MT1 phase-bias correction block."
    @enforce_keys [:validity_interval, :records]
    defstruct @enforce_keys

    @type t :: %__MODULE__{validity_interval: non_neg_integer(), records: [PhaseBias.t()]}
  end

  defmodule Message do
    @moduledoc "Decoded Galileo HAS MT1 payload."
    @enforce_keys [:header]
    defstruct [
      :header,
      mask: nil,
      orbit: nil,
      clock_full_set: nil,
      clock_subset: nil,
      code_bias: nil,
      phase_bias: nil,
      padding_bits: []
    ]

    @type t :: %__MODULE__{
            header: Header.t(),
            mask: MaskBlock.t() | nil,
            orbit: OrbitBlock.t() | nil,
            clock_full_set: ClockBlock.t() | nil,
            clock_subset: ClockBlock.t() | nil,
            code_bias: CodeBiasBlock.t() | nil,
            phase_bias: PhaseBiasBlock.t() | nil,
            padding_bits: [boolean()]
          }
  end

  defmodule Context do
    @moduledoc """
    Immutable validated HAS MT1 mask context produced exclusively by decoding
    an inline-mask MT1 payload via `Sidereon.GNSS.HAS.decode_with_context/2`.
    """

    alias Sidereon.GNSS.HAS
    alias Sidereon.NIF

    @derive {Inspect, except: [:handle]}
    @enforce_keys [:handle]
    defstruct [:handle]

    @opaque t :: %__MODULE__{handle: reference()}

    @doc "Mask identifier (5-bit, `0..31`)."
    @spec mask_id(t()) :: non_neg_integer()
    def mask_id(%__MODULE__{handle: handle}), do: NIF.has_mt1_context_info(handle).mask_id

    @doc "IOD set identifier (5-bit, `0..31`)."
    @spec iod_set_id(t()) :: non_neg_integer()
    def iod_set_id(%__MODULE__{handle: handle}), do: NIF.has_mt1_context_info(handle).iod_set_id

    @doc "Validated mask block carried by this context."
    @spec mask(t()) :: HAS.MaskBlock.t()
    def mask(%__MODULE__{handle: handle}), do: HAS.decode_mask_block(NIF.has_mt1_context_info(handle).mask)
  end

  @doc "Sentinel raw value for unavailable HAS radial orbit correction (`HAS_ORBIT_RADIAL_INVALID`)."
  @spec orbit_radial_invalid() :: integer()
  def orbit_radial_invalid, do: NIF.has_constants().orbit_radial_invalid

  @doc "Sentinel raw value for unavailable HAS along/cross orbit correction (`HAS_ORBIT_ALONG_CROSS_INVALID`)."
  @spec orbit_along_cross_invalid() :: integer()
  def orbit_along_cross_invalid, do: NIF.has_constants().orbit_along_cross_invalid

  @doc "Sentinel raw value for unavailable HAS clock correction (`HAS_CLOCK_INVALID`)."
  @spec clock_invalid() :: integer()
  def clock_invalid, do: NIF.has_constants().clock_invalid

  @doc "Sentinel raw value for do-not-use HAS clock correction (`HAS_CLOCK_DO_NOT_USE`)."
  @spec clock_do_not_use() :: integer()
  def clock_do_not_use, do: NIF.has_constants().clock_do_not_use

  @doc "Sentinel raw value for unavailable HAS code bias (`HAS_CODE_BIAS_INVALID`)."
  @spec code_bias_invalid() :: integer()
  def code_bias_invalid, do: NIF.has_constants().code_bias_invalid

  @doc "Sentinel raw value for unavailable HAS phase bias (`HAS_PHASE_BIAS_INVALID`)."
  @spec phase_bias_invalid() :: integer()
  def phase_bias_invalid, do: NIF.has_constants().phase_bias_invalid

  @doc "Decode one Galileo HAS MT1 payload without prior mask context."
  @spec decode(binary()) :: {:ok, Message.t()} | {:error, String.t()}
  def decode(body) when is_binary(body) do
    case NIF.has_mt1_decode(body) do
      {:ok, map} -> {:ok, decode_message(map)}
      {:error, _} = err -> err
    end
  end

  @doc "Decode one Galileo HAS MT1 payload using an optional prior validated mask context."
  @spec decode_with_context(binary(), Context.t() | nil) ::
          {:ok, {Message.t(), Context.t() | nil}} | {:error, String.t()}
  def decode_with_context(body, context \\ nil) when is_binary(body) do
    ctx_handle =
      case context do
        nil -> nil
        %Context{handle: handle} -> handle
      end

    case NIF.has_mt1_decode_with_context(body, ctx_handle) do
      {:ok, {map, nil}} -> {:ok, {decode_message(map), nil}}
      {:ok, {map, new_handle}} -> {:ok, {decode_message(map), %Context{handle: new_handle}}}
      {:error, _} = err -> err
    end
  end

  @doc "Encode a HAS MT1 message (with inline mask if corrections are present) to wire bytes."
  @spec encode(Message.t()) :: {:ok, binary()} | {:error, String.t()}
  def encode(%Message{} = message) do
    NIF.has_mt1_encode(encode_message(message))
  end

  @doc "Encode a HAS MT1 message using an optional prior validated mask context."
  @spec encode_with_context(Message.t(), Context.t() | nil) :: {:ok, binary()} | {:error, String.t()}
  def encode_with_context(%Message{} = message, context \\ nil) do
    ctx_handle =
      case context do
        nil -> nil
        %Context{handle: handle} -> handle
      end

    NIF.has_mt1_encode_with_context(encode_message(message), ctx_handle)
  end

  @doc """
  Resolve an HAS MT1 time-of-hour (`toh_s`) to a J2000 epoch in seconds from
  GST reception week and time of week.

  Pass `{week, tow_s}` (defaults to `:gst`) or `{scale, week, tow_s}`.
  """
  @spec has_mt1_reference_j2000_s(
          {non_neg_integer(), number()} | {time_scale() | String.t(), non_neg_integer(), number()},
          non_neg_integer()
        ) :: {:ok, float()} | {:error, String.t()}
  def has_mt1_reference_j2000_s({week, tow_s}, toh_s) when is_integer(week) and is_number(tow_s) do
    has_mt1_reference_j2000_s({:gst, week, tow_s}, toh_s)
  end

  def has_mt1_reference_j2000_s({scale, week, tow_s}, toh_s)
      when is_integer(week) and is_number(tow_s) and is_integer(toh_s) do
    NIF.has_mt1_reference_j2000_s(scale_string(scale), week, tow_s / 1.0, toh_s)
  end

  @doc "HAS validity interval in seconds for a 4-bit VI index (`0..14`), or `nil` for reserved."
  @spec has_validity_interval_s(non_neg_integer()) :: float() | nil
  def has_validity_interval_s(index) when is_integer(index) and index >= 0 and index <= 255 do
    NIF.has_validity_interval_s(index)
  end

  @doc "Delta clock multiplier (DCM) scaling factor for a 2-bit DCM index."
  @spec dcm_multiplier(non_neg_integer()) :: float()
  def dcm_multiplier(value) when is_integer(value) and value >= 0 and value <= 255 do
    NIF.has_dcm_multiplier(value)
  end

  @doc false
  @spec encode_message(Message.t()) :: map()
  def encode_message(%Message{} = msg) do
    %{
      header: Map.from_struct(msg.header),
      mask: encode_mask_block(msg.mask),
      orbit: encode_orbit_block(msg.orbit),
      clock_full_set: encode_clock_block(msg.clock_full_set),
      clock_subset: encode_clock_block(msg.clock_subset),
      code_bias: encode_code_bias_block(msg.code_bias),
      phase_bias: encode_phase_bias_block(msg.phase_bias),
      padding_bits: msg.padding_bits
    }
  end

  @doc false
  @spec decode_mask_block(map()) :: MaskBlock.t()
  def decode_mask_block(map) do
    %MaskBlock{
      systems:
        Enum.map(map.systems, fn sys ->
          %GnssMask{
            system: String.to_atom(sys.system),
            satellites: sys.satellites,
            signals: sys.signals,
            cell_mask: sys.cell_mask,
            nav_message: sys.nav_message
          }
        end),
      reserved: map.reserved
    }
  end

  defp decode_message(map) do
    %Message{
      header: struct!(Header, map.header),
      mask: if(map.mask, do: decode_mask_block(map.mask)),
      orbit: decode_orbit_block(map.orbit),
      clock_full_set: decode_clock_block(map.clock_full_set),
      clock_subset: decode_clock_block(map.clock_subset),
      code_bias: decode_code_bias_block(map.code_bias),
      phase_bias: decode_phase_bias_block(map.phase_bias),
      padding_bits: map.padding_bits
    }
  end

  defp decode_orbit_block(nil), do: nil

  defp decode_orbit_block(map) do
    %OrbitBlock{
      validity_interval: map.validity_interval,
      records: Enum.map(map.records, &struct!(OrbitCorrection, &1))
    }
  end

  defp decode_clock_block(nil), do: nil

  defp decode_clock_block(map) do
    %ClockBlock{
      validity_interval: map.validity_interval,
      systems:
        Enum.map(map.systems, fn sys ->
          %ClockSystem{system: String.to_atom(sys.system), multiplier_index: sys.multiplier_index}
        end),
      records: Enum.map(map.records, &struct!(ClockCorrection, &1))
    }
  end

  defp decode_code_bias_block(nil), do: nil

  defp decode_code_bias_block(map) do
    %CodeBiasBlock{
      validity_interval: map.validity_interval,
      records: Enum.map(map.records, &struct!(CodeBias, &1))
    }
  end

  defp decode_phase_bias_block(nil), do: nil

  defp decode_phase_bias_block(map) do
    %PhaseBiasBlock{
      validity_interval: map.validity_interval,
      records: Enum.map(map.records, &struct!(PhaseBias, &1))
    }
  end

  defp encode_mask_block(nil), do: nil

  defp encode_mask_block(%MaskBlock{systems: systems, reserved: reserved}) do
    %{
      systems:
        Enum.map(systems, fn %GnssMask{} = sys ->
          %{
            system: system_string(sys.system),
            satellites: sys.satellites,
            signals: sys.signals,
            cell_mask: sys.cell_mask,
            nav_message: sys.nav_message
          }
        end),
      reserved: reserved
    }
  end

  defp encode_orbit_block(nil), do: nil

  defp encode_orbit_block(%OrbitBlock{validity_interval: vi, records: records}) do
    %{
      validity_interval: vi,
      records:
        Enum.map(records, fn %OrbitCorrection{} = rec ->
          %{
            sat: rec.sat,
            nav_message: rec.nav_message,
            iode: rec.iode,
            radial_m: opt_float(rec.radial_m),
            along_m: opt_float(rec.along_m),
            cross_m: opt_float(rec.cross_m)
          }
        end)
    }
  end

  defp encode_clock_block(nil), do: nil

  defp encode_clock_block(%ClockBlock{validity_interval: vi, systems: systems, records: records}) do
    %{
      validity_interval: vi,
      systems:
        Enum.map(systems, fn %ClockSystem{system: system, multiplier_index: idx} ->
          %{system: system_string(system), multiplier_index: idx}
        end),
      records:
        Enum.map(records, fn %ClockCorrection{} = rec ->
          %{
            sat: rec.sat,
            nav_message: rec.nav_message,
            correction_m: opt_float(rec.correction_m),
            do_not_use: rec.do_not_use
          }
        end)
    }
  end

  defp encode_code_bias_block(nil), do: nil

  defp encode_code_bias_block(%CodeBiasBlock{validity_interval: vi, records: records}) do
    %{
      validity_interval: vi,
      records:
        Enum.map(records, fn %CodeBias{} = rec ->
          %{sat: rec.sat, signal_id: rec.signal_id, bias_m: opt_float(rec.bias_m)}
        end)
    }
  end

  defp encode_phase_bias_block(nil), do: nil

  defp encode_phase_bias_block(%PhaseBiasBlock{validity_interval: vi, records: records}) do
    %{
      validity_interval: vi,
      records:
        Enum.map(records, fn %PhaseBias{} = rec ->
          %{
            sat: rec.sat,
            signal_id: rec.signal_id,
            bias_cycles: opt_float(rec.bias_cycles),
            discontinuity_indicator: rec.discontinuity_indicator
          }
        end)
    }
  end

  defp opt_float(nil), do: nil
  defp opt_float(v) when is_number(v), do: v / 1.0
  defp opt_float(v) when v in [:nan, :infinity, :neg_infinity], do: v

  defp system_string(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp system_string(str) when is_binary(str), do: str

  defp scale_string(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp scale_string(str) when is_binary(str), do: str
end
