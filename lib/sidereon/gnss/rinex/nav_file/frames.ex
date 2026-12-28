defmodule Sidereon.GNSS.RINEX.NavFile.SystemTimeOffset do
  @moduledoc """
  A RINEX 4 system time offset frame (`> STO`).

  `satellite_id` is the satellite that sent the parameters, `nil` where the frame states only
  a system, as `> STO R   FDMA` does; `system` is the letter of the system. A frame built
  with a satellite may leave `system` out.

  `offset_code` is the type of the offset (`"GPUT"`, `"GAUT"`, `"GAGP"`, ...), and `a0_s`,
  `a1_s_s` and `a2_s_s2` its polynomial about `reference_epoch`.
  `transmission_time_sow` is the transmission time as stated, in seconds of week;
  `known_transmission_time_sow/1` leaves out the value for an unknown time.
  """

  alias Sidereon.GNSS.Broadcast.NavEpoch
  alias Sidereon.GNSS.RINEX.NavFile.Codec

  @enforce_keys [:satellite_id, :message_token, :reference_epoch, :offset_code, :transmission_time_sow, :a0_s]
  defstruct [
    :satellite_id,
    :message_token,
    :reference_epoch,
    :offset_code,
    :transmission_time_sow,
    :a0_s,
    system: nil,
    sbas_id: nil,
    utc_id: nil,
    a1_s_s: nil,
    a2_s_s2: nil
  ]

  @type t :: %__MODULE__{
          satellite_id: String.t() | nil,
          system: String.t() | nil,
          message_token: String.t(),
          reference_epoch: NavEpoch.t(),
          offset_code: String.t(),
          sbas_id: String.t() | nil,
          utc_id: String.t() | nil,
          transmission_time_sow: float(),
          a0_s: float(),
          a1_s_s: float() | nil,
          a2_s_s2: float() | nil
        }

  @doc """
  The transmission time in seconds of week, `nil` where it is stated as not known.
  """
  @spec known_transmission_time_sow(t()) :: {:ok, float() | nil} | {:error, term()}
  def known_transmission_time_sow(%__MODULE__{} = frame), do: Codec.known_transmission_time_sow(frame)
end

defmodule Sidereon.GNSS.RINEX.NavFile.EarthOrientation do
  @moduledoc """
  A RINEX 4 Earth orientation frame (`> EOP`).

  `xp` and `yp` are the pole coordinates `{arcsec, arcsec/day, arcsec/day²}` and `dut1` is
  UT1 - UTC `{s, s/day, s/day²}`, each about `reference_epoch`, with `nil` for a blank value.
  `satellite_id`, `system` and `transmission_time_sow` are as in
  `Sidereon.GNSS.RINEX.NavFile.SystemTimeOffset`.
  """

  alias Sidereon.GNSS.Broadcast.NavEpoch
  alias Sidereon.GNSS.RINEX.NavFile.Codec

  @enforce_keys [:satellite_id, :message_token, :reference_epoch, :xp, :yp, :dut1, :transmission_time_sow]
  defstruct [
    :satellite_id,
    :message_token,
    :reference_epoch,
    :xp,
    :yp,
    :dut1,
    :transmission_time_sow,
    system: nil
  ]

  @type value_and_rates :: {float() | nil, float() | nil, float() | nil}
  @type t :: %__MODULE__{
          satellite_id: String.t() | nil,
          system: String.t() | nil,
          message_token: String.t(),
          reference_epoch: NavEpoch.t(),
          xp: value_and_rates(),
          yp: value_and_rates(),
          dut1: value_and_rates(),
          transmission_time_sow: float()
        }

  @doc """
  The transmission time in seconds of week, `nil` where it is stated as not known.
  """
  @spec known_transmission_time_sow(t()) :: {:ok, float() | nil} | {:error, term()}
  def known_transmission_time_sow(%__MODULE__{} = frame), do: Codec.known_transmission_time_sow(frame)
end

defmodule Sidereon.GNSS.RINEX.NavFile.IonosphereFrame do
  @moduledoc """
  A RINEX 4 ionosphere frame (`> ION`) with a Klobuchar, NeQuick-G or BDGIM set.

  `values` are the values of the frame in its order, `nil` for a blank one. The system and
  `message_token` say which model they form:

    * GPS and QZSS `"LNAV"` and `"CNVX"`, BeiDou `"D1D2"` and NavIC `"LNAV"`: the Klobuchar
      `alpha` and `beta`, eight values, and a ninth with the region code;
    * NavIC `"L1NV"`: the issue of data, two blanks, the eight Klobuchar values, and the
      limits of the area in degrees (least and greatest longitude, least and greatest
      latitude);
    * Galileo `"IFNV"`: `ai0`, `ai1`, `ai2` and the disturbance flags;
    * BeiDou `"CNVX"`: the nine BDGIM coefficients.

  `region_code` is the area a QZSS frame states in its marker since RINEX 4.02: `0.0` for the
  wide area (`WIDE`) and `1.0` for Japan (`JAPN`). It is `nil` where the ninth value states
  the area, as up to RINEX 4.01, where a blank ninth value is the wide area. From 4.02 on a
  QZSS frame without either, as every `"LNAV"` frame, states no area, and a solve takes no
  set from it. `satellite_id` and `system` are as in
  `Sidereon.GNSS.RINEX.NavFile.SystemTimeOffset`.

  `view/1` gives the model with its coefficients by name. The NavIC NeQuick-N frame is
  `Sidereon.GNSS.RINEX.NavFile.NavicNequick`.
  """

  alias Sidereon.GNSS.Broadcast.KlobucharAlphaBeta
  alias Sidereon.GNSS.Broadcast.NavEpoch
  alias Sidereon.GNSS.RINEX.NavFile.Codec

  @enforce_keys [:satellite_id, :message_token, :transmission_epoch, :values]
  defstruct [:satellite_id, :message_token, :transmission_epoch, :values, system: nil, region_code: nil]

  @type t :: %__MODULE__{
          satellite_id: String.t() | nil,
          system: String.t() | nil,
          message_token: String.t(),
          transmission_epoch: NavEpoch.t(),
          values: [float() | nil],
          region_code: float() | nil
        }

  @type limits :: {float(), float()}
  @type model ::
          %{model: :klobuchar, coefficients: KlobucharAlphaBeta.t(), region_code: float() | nil}
          | %{model: :nequick_g, coefficients: {float(), float(), float()}, disturbance_flags: float() | nil}
          | %{model: :bdgim, coefficients: [float()]}

  @type view :: %{
          model: model(),
          area: %{longitude_deg: limits(), latitude_deg: limits()} | nil,
          issue_of_data: float() | nil,
          transmission_gpst_j2000_s: float()
        }

  @doc """
  What the frame says, by name.

    * `:model` - a map with `:model` (`:klobuchar`, `:nequick_g` or `:bdgim`),
      `:coefficients` and, for Klobuchar, `:region_code` or, for NeQuick-G,
      `:disturbance_flags`;
    * `:area` - the area of a NavIC `"L1NV"` set, `nil` for another frame or where a limit
      is blank;
    * `:issue_of_data` - that of a NavIC `"L1NV"` set;
    * `:transmission_gpst_j2000_s` - the transmission epoch in GPS time, seconds since
      J2000.

  Values that form no model are refused with `{:error, {:invalid_input, text}}`.
  """
  @spec view(t()) :: {:ok, view()} | {:error, term()}
  def view(%__MODULE__{} = frame), do: Codec.ionosphere_view(frame)
end

defmodule Sidereon.GNSS.RINEX.NavFile.NavicNequick do
  @moduledoc """
  A NavIC NeQuick-N ionosphere frame (`> ION I   L1NV NEQN`, RINEX 4.02).

  `regions` are its three regions, each a map with

    * `:coefficients` - `{a0, a1, a2}` of the effective ionisation level
      `a0 + a1 μ + a2 μ²` in solar flux units at the modified dip latitude `μ` in degrees;
    * `:disturbance_flag` - as stated, `0.0` warns of a large error; `nil` where it is blank;
    * `:longitude_deg` and `:modip_deg` - the least and the greatest longitude and modified
      dip latitude of the region.

  `satellite_id` is `nil` where the frame states only its system. No solve uses the frame: the
  model reads the modified dip latitude from a file of its own.
  """

  alias Sidereon.GNSS.Broadcast.NavEpoch

  @enforce_keys [:transmission_epoch, :regions]
  defstruct [:transmission_epoch, :regions, satellite_id: nil, issue_of_data: nil]

  @type region :: %{
          coefficients: {float(), float(), float()},
          disturbance_flag: float() | nil,
          longitude_deg: {float(), float()},
          modip_deg: {float(), float()}
        }
  @type t :: %__MODULE__{
          satellite_id: String.t() | nil,
          transmission_epoch: NavEpoch.t(),
          issue_of_data: float() | nil,
          regions: [region()]
        }
end

defmodule Sidereon.GNSS.RINEX.NavFile.UndecodedBlock do
  @moduledoc """
  A block of a navigation file that is kept as text only; the lines are in the entry's
  `text`.

  `reason` is `:malformed` for a block that cannot be read, with the cause in `error`,
  `:not_decoded` for a message without a decoder, and `:stray` for lines that belong to no
  record. `satellite` is the satellite token as read, empty for stray lines.

  Only a file that was read has such blocks. A file is written with them as they are.
  """

  @enforce_keys [:satellite, :message_token, :reason, :error]
  defstruct [:satellite, :message_token, :reason, :error]

  @type t :: %__MODULE__{
          satellite: String.t(),
          message_token: String.t() | nil,
          reason: :malformed | :not_decoded | :stray,
          error: String.t() | nil
        }
end
