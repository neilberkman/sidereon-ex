defmodule Sidereon.GNSS.Time.Ccsds do
  @moduledoc """
  CCSDS 301.0-B-4 binary time codes: Day Segmented (CDS, UTC) and Unsegmented
  (CUC, continuous time scales), with 1- and 2-octet preamble fields (P-fields)
  and structured errors.
  """

  alias Sidereon.CoreDefaults
  alias Sidereon.NIF
  alias Sidereon.Validation.{Numbers, Options, Terms}

  defmodule Error do
    @moduledoc "Structured error returned by CCSDS CDS/CUC binary time code operations."

    @enforce_keys [:kind, :message]
    defstruct [
      :kind,
      :expected,
      :actual,
      :expected_bytes,
      :actual_bytes,
      :code_id,
      :field,
      :value,
      :max,
      :reason,
      :mjd,
      :millis_of_day,
      :message
    ]

    @type kind ::
            :empty_input
            | :truncated
            | :trailing_bytes
            | :unsupported_code_id
            | :unsupported_extension
            | :reserved_submillis_code
            | :missing_agency_epoch
            | :invalid_counter
            | :invalid_format
            | :unsupported_scale
            | :invalid_leap_second
            | :out_of_range

    @type t :: %__MODULE__{
            kind: kind(),
            expected: String.t() | nil,
            actual: String.t() | nil,
            expected_bytes: non_neg_integer() | nil,
            actual_bytes: non_neg_integer() | nil,
            code_id: non_neg_integer() | nil,
            field: String.t() | nil,
            value: non_neg_integer() | nil,
            max: non_neg_integer() | nil,
            reason: String.t() | nil,
            mjd: integer() | nil,
            millis_of_day: non_neg_integer() | nil,
            message: String.t()
          }

    @doc false
    def from_nif_map(map) when is_map(map), do: struct!(__MODULE__, map)

    @doc false
    def invalid_format(field, reason) do
      %__MODULE__{
        kind: :invalid_format,
        field: field,
        reason: reason,
        message: "invalid CCSDS format parameter #{field}: #{reason}"
      }
    end
  end

  defmodule CdsPField do
    @moduledoc "Decoded 1-octet preamble field (P-field) for CCSDS Day Segmented (CDS) time."
    @enforce_keys [:agency_epoch, :day_width, :submillis_resolution, :t_field_len]
    defstruct [:agency_epoch, :day_width, :submillis_resolution, :t_field_len]

    @type day_width :: :bits_16 | :bits_24
    @type submillis_resolution :: :none | :microseconds | :picoseconds

    @type t :: %__MODULE__{
            agency_epoch: boolean(),
            day_width: day_width(),
            submillis_resolution: submillis_resolution(),
            t_field_len: pos_integer()
          }
  end

  defmodule CdsTime do
    @moduledoc "CCSDS 301.0-B-4 Day Segmented (CDS) UTC timestamp."
    @enforce_keys [:epoch, :day_width, :days, :millis_of_day, :sub_millis]
    defstruct [:epoch, :day_width, :days, :millis_of_day, :sub_millis]

    @type epoch :: :standard_1958 | {:agency, integer()}
    @type sub_millis :: :none | {:microseconds, non_neg_integer()} | {:picoseconds, non_neg_integer()}

    @type t :: %__MODULE__{
            epoch: epoch(),
            day_width: CdsPField.day_width(),
            days: non_neg_integer(),
            millis_of_day: non_neg_integer(),
            sub_millis: sub_millis()
          }
  end

  defmodule CucPField do
    @moduledoc "Decoded 1- or 2-octet preamble field (P-field) for CCSDS Unsegmented (CUC) time."
    @enforce_keys [:agency_epoch, :coarse_octets, :fine_octets, :agency_reserved_bits, :t_field_len]
    defstruct [:agency_epoch, :coarse_octets, :fine_octets, :agency_reserved_bits, :t_field_len]

    @type t :: %__MODULE__{
            agency_epoch: boolean(),
            coarse_octets: 1..7,
            fine_octets: 0..10,
            agency_reserved_bits: 0..3,
            t_field_len: pos_integer()
          }
  end

  defmodule CucTime do
    @moduledoc "CCSDS 301.0-B-4 Unsegmented (CUC) binary timestamp in a continuous scale."
    @enforce_keys [:epoch, :coarse_octets, :fine_octets, :coarse_seconds, :fine_fraction]
    defstruct [:epoch, :coarse_octets, :fine_octets, :coarse_seconds, :fine_fraction]

    @type epoch :: :standard_1958_tai | {:agency, String.t() | atom(), integer()}

    @type t :: %__MODULE__{
            epoch: epoch(),
            coarse_octets: 1..7,
            fine_octets: 0..10,
            coarse_seconds: non_neg_integer(),
            fine_fraction: non_neg_integer()
          }
  end

  @doc "Modified Julian Date of the CCSDS standard Level 1 epoch (`1958-01-01`, `36_204`)."
  @spec epoch_mjd() :: integer()
  def epoch_mjd, do: elem(NIF.ccsds_time_constants(), 0)

  @doc "Julian Date of the CCSDS standard Level 1 epoch (`2_436_204.5`)."
  @spec epoch_jd() :: float()
  def epoch_jd, do: elem(NIF.ccsds_time_constants(), 1)

  @doc "Modified Julian Date of the CCSDS Annex B3.2 1950 agency epoch (`33_282`)."
  @spec agency_1950_epoch_mjd() :: integer()
  def agency_1950_epoch_mjd, do: elem(NIF.ccsds_time_constants(), 2)

  # --- CDS P-field ----------------------------------------------------------

  @doc "Construct a CCSDS CDS P-field descriptor."
  @spec cds_p_field_new(boolean(), CdsPField.day_width(), CdsPField.submillis_resolution()) ::
          {:ok, CdsPField.t()} | {:error, Error.t()}
  def cds_p_field_new(agency_epoch, day_width, submillis_resolution) do
    with {:ok, agency} <-
           Terms.boolean(agency_epoch, fn _ -> Error.invalid_format("agency_epoch", "must be boolean") end),
         {:ok, width} <-
           Terms.member(day_width, [:bits_16, :bits_24], fn _ ->
             Error.invalid_format("day_width", "must be :bits_16 or :bits_24")
           end),
         {:ok, res} <-
           Terms.member(submillis_resolution, [:none, :microseconds, :picoseconds], fn _ ->
             Error.invalid_format("submillis_resolution", "must be :none, :microseconds, or :picoseconds")
           end) do
      case NIF.ccsds_cds_p_field_new(agency, width, res) do
        {:ok, tuple} -> {:ok, decode_cds_p_field(tuple)}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc "Decode a 1-octet CCSDS CDS P-field byte."
  @spec cds_p_field_from_byte(non_neg_integer()) :: {:ok, CdsPField.t()} | {:error, Error.t()}
  def cds_p_field_from_byte(byte) do
    with {:ok, b} <- Numbers.integer(byte, :u8, on_error: fn _ -> Error.invalid_format("byte", "must fit u8") end) do
      case NIF.ccsds_cds_p_field_from_byte(b) do
        {:ok, tuple} -> {:ok, decode_cds_p_field(tuple)}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc "Encode a `%CdsPField{}` to its 1-octet wire byte."
  @spec cds_p_field_to_byte(CdsPField.t()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def cds_p_field_to_byte(p_field) do
    with {:ok, %CdsPField{agency_epoch: a, day_width: w, submillis_resolution: r}} <-
           Terms.struct_of(p_field, CdsPField, fn _ -> Error.invalid_format("p_field", "expected Ccsds.CdsPField") end),
         {:ok, a} <- Terms.boolean(a, fn _ -> Error.invalid_format("agency_epoch", "must be boolean") end),
         {:ok, w} <-
           Terms.member(w, [:bits_16, :bits_24], fn _ ->
             Error.invalid_format("day_width", "must be :bits_16 or :bits_24")
           end),
         {:ok, r} <-
           Terms.member(r, [:none, :microseconds, :picoseconds], fn _ ->
             Error.invalid_format("submillis_resolution", "must be :none, :microseconds, or :picoseconds")
           end) do
      case NIF.ccsds_cds_p_field_to_byte(a, w, r) do
        {:ok, byte} -> {:ok, byte}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  # --- CDS Time -------------------------------------------------------------

  @doc "Construct and structurally validate a `%CdsTime{}`."
  @spec cds_new(
          CdsTime.epoch(),
          CdsPField.day_width(),
          non_neg_integer(),
          non_neg_integer(),
          CdsTime.sub_millis()
        ) :: {:ok, CdsTime.t()} | {:error, Error.t()}
  def cds_new(epoch, day_width, days, millis_of_day, sub_millis \\ :none) do
    with {:ok, ep} <- validate_cds_epoch(epoch),
         {:ok, w} <-
           Terms.member(day_width, [:bits_16, :bits_24], fn _ ->
             Error.invalid_format("day_width", "must be :bits_16 or :bits_24")
           end),
         {:ok, d} <- Numbers.integer(days, :u32, on_error: fn _ -> Error.invalid_format("days", "must fit u32") end),
         {:ok, ms} <-
           Numbers.integer(millis_of_day, :u32,
             on_error: fn _ -> Error.invalid_format("millis_of_day", "must fit u32") end
           ),
         {:ok, sub} <- validate_cds_submillis(sub_millis) do
      case NIF.ccsds_cds_new(ep, w, d, ms, sub) do
        {:ok, tuple} -> {:ok, decode_cds_time(tuple)}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc "Return the `%CdsPField{}` corresponding to a `%CdsTime{}`."
  @spec cds_p_field(CdsTime.t()) :: {:ok, CdsPField.t()} | {:error, Error.t()}
  def cds_p_field(cds) do
    with {:ok, {ep, w, d, ms, sub}} <- validate_cds_struct(cds) do
      case NIF.ccsds_cds_meta(ep, w, d, ms, sub) do
        {:ok, {p_tuple, _byte, _mjd}} -> {:ok, decode_cds_p_field(p_tuple)}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc "Return the encoded 1-octet P-field byte of a `%CdsTime{}`."
  @spec cds_p_field_byte(CdsTime.t()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def cds_p_field_byte(cds) do
    with {:ok, {ep, w, d, ms, sub}} <- validate_cds_struct(cds) do
      case NIF.ccsds_cds_meta(ep, w, d, ms, sub) do
        {:ok, {_p_tuple, byte, _mjd}} -> {:ok, byte}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc "Return the integer MJD of a `%CdsTime{}`'s reference epoch."
  @spec cds_epoch_mjd(CdsTime.t()) :: {:ok, integer()} | {:error, Error.t()}
  def cds_epoch_mjd(cds) do
    with {:ok, {ep, w, d, ms, sub}} <- validate_cds_struct(cds) do
      case NIF.ccsds_cds_meta(ep, w, d, ms, sub) do
        {:ok, {_p_tuple, _byte, mjd}} -> {:ok, mjd}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc "Convert a `%CdsTime{}` into a UTC instant (`{:julian_date, \"UTC\", jd_whole, fraction}`)."
  @spec cds_to_instant(CdsTime.t()) :: {:ok, tuple()} | {:error, Error.t()}
  def cds_to_instant(cds) do
    with {:ok, {ep, w, d, ms, sub}} <- validate_cds_struct(cds) do
      case NIF.ccsds_cds_to_instant(ep, w, d, ms, sub) do
        {:ok, instant} -> {:ok, instant}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc """
  Convert a UTC instant into a `%CdsTime{}`.

  ## Options

    * `:epoch` - `:standard_1958` (default) or `{:agency, mjd}`
    * `:day_width` - `:bits_16` (default) or `:bits_24`
    * `:resolution` - `:none` (default), `:microseconds`, or `:picoseconds`
  """
  @spec cds_from_instant(Sidereon.Passes.instant_input(), keyword()) ::
          {:ok, CdsTime.t()} | {:error, Error.t()}
  def cds_from_instant(instant, opts \\ []) do
    with {:ok, instant_term} <-
           Terms.gnss_instant(instant, fn _ -> Error.invalid_format("instant", "invalid instant") end),
         {:ok, opts} <-
           Options.validate(opts,
             allowed: [:epoch, :day_width, :resolution],
             on_error: &format_opt_error/1
           ),
         {:ok, ep} <- validate_cds_epoch(Keyword.get(opts, :epoch, :standard_1958)),
         {:ok, w} <-
           Terms.member(Keyword.get(opts, :day_width, CoreDefaults.get(:cds, :day_width)), [:bits_16, :bits_24], fn _ ->
             Error.invalid_format("day_width", "must be :bits_16 or :bits_24")
           end),
         {:ok, res} <-
           Terms.member(
             Keyword.get(opts, :resolution, CoreDefaults.get(:cds, :resolution)),
             [:none, :microseconds, :picoseconds],
             fn _ ->
               Error.invalid_format("resolution", "must be :none, :microseconds, or :picoseconds")
             end
           ) do
      case NIF.ccsds_cds_from_instant(instant_term, ep, w, res) do
        {:ok, tuple} -> {:ok, decode_cds_time(tuple)}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc """
  Decode big-endian CCSDS CDS wire bytes into `%CdsTime{}`.

  ## Options

    * `:implicit_p_field` - optional `0..255` P-field byte when omitted from `bytes`
    * `:agency_epoch_mjd` - integer MJD required when decoding a Level 2 agency epoch
  """
  @spec decode_cds(binary(), keyword()) :: {:ok, CdsTime.t()} | {:error, Error.t()}
  def decode_cds(bytes, opts \\ []) do
    with {:ok, bin} <- Terms.binary(bytes, fn _ -> Error.invalid_format("bytes", "must be a binary") end),
         {:ok, opts} <-
           Options.validate(opts,
             allowed: [:implicit_p_field, :agency_epoch_mjd],
             on_error: &format_opt_error/1
           ),
         {:ok, implicit_p} <-
           Numbers.optional_integer(Keyword.get(opts, :implicit_p_field), :u8,
             on_error: fn _ -> Error.invalid_format("implicit_p_field", "must be nil or u8") end
           ),
         {:ok, agency_mjd} <-
           Numbers.optional_integer(Keyword.get(opts, :agency_epoch_mjd), :i32,
             on_error: fn _ -> Error.invalid_format("agency_epoch_mjd", "must be nil or i32") end
           ) do
      case NIF.ccsds_cds_decode(bin, implicit_p, agency_mjd) do
        {:ok, tuple} -> {:ok, decode_cds_time(tuple)}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc """
  Encode a `%CdsTime{}` into big-endian CCSDS wire bytes.

  ## Options

    * `:include_p_field` - boolean (default `true`)
  """
  @spec encode_cds(CdsTime.t(), keyword()) :: {:ok, binary()} | {:error, Error.t()}
  def encode_cds(cds, opts \\ []) do
    with {:ok, {ep, w, d, ms, sub}} <- validate_cds_struct(cds),
         {:ok, opts} <-
           Options.validate(opts,
             allowed: [:include_p_field],
             on_error: &format_opt_error/1
           ),
         {:ok, include_p} <-
           Terms.boolean(Keyword.get(opts, :include_p_field, true), fn _ ->
             Error.invalid_format("include_p_field", "must be boolean")
           end) do
      case NIF.ccsds_cds_encode(ep, w, d, ms, sub, include_p) do
        {:ok, bin} -> {:ok, bin}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  # --- CUC P-field ----------------------------------------------------------

  @doc """
  Construct and validate a CCSDS CUC P-field descriptor (`coarse_octets` in
  `1..7`, `fine_octets` in `0..10`).

  ## Options

    * `:agency_reserved_bits` - optional `0..3` mission-reserved bits for the
      second P-field octet (default `0`)
  """
  @spec cuc_p_field_new(boolean(), pos_integer(), non_neg_integer(), keyword()) ::
          {:ok, CucPField.t()} | {:error, Error.t()}
  def cuc_p_field_new(agency_epoch, coarse_octets, fine_octets, opts \\ []) do
    with {:ok, agency} <-
           Terms.boolean(agency_epoch, fn _ -> Error.invalid_format("agency_epoch", "must be boolean") end),
         {:ok, coarse} <-
           Numbers.integer(coarse_octets, :u8,
             on_error: fn _ -> Error.invalid_format("coarse_octets", "must fit u8") end
           ),
         {:ok, fine} <-
           Numbers.integer(fine_octets, :u8, on_error: fn _ -> Error.invalid_format("fine_octets", "must fit u8") end),
         {:ok, opts} <-
           Options.validate(opts,
             allowed: [:agency_reserved_bits],
             on_error: &format_opt_error/1
           ),
         {:ok, reserved} <-
           Numbers.integer(Keyword.get(opts, :agency_reserved_bits, 0), :u8,
             on_error: fn _ -> Error.invalid_format("agency_reserved_bits", "must fit u8") end
           ) do
      case NIF.ccsds_cuc_p_field_new(agency, coarse, fine, reserved) do
        {:ok, tuple} -> {:ok, decode_cuc_p_field(tuple)}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc "Decode a 1- or 2-octet CUC P-field from the front of `bytes`, returning `{:ok, {%CucPField{}, p_field_len}}`."
  @spec cuc_p_field_from_bytes(binary()) :: {:ok, {CucPField.t(), pos_integer()}} | {:error, Error.t()}
  def cuc_p_field_from_bytes(bytes) do
    with {:ok, bin} <- Terms.binary(bytes, fn _ -> Error.invalid_format("bytes", "must be a binary") end) do
      case NIF.ccsds_cuc_p_field_from_bytes(bin) do
        {:ok, {tuple, len}} -> {:ok, {decode_cuc_p_field(tuple), len}}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc "Encode a `%CucPField{}` to 1 or 2 wire octets."
  @spec cuc_p_field_to_bytes(CucPField.t()) :: {:ok, binary()} | {:error, Error.t()}
  def cuc_p_field_to_bytes(p_field) do
    with {:ok, {a, c, f, r}} <- validate_cuc_p_field_struct(p_field) do
      case NIF.ccsds_cuc_p_field_to_bytes(a, c, f, r) do
        {:ok, bin} -> {:ok, bin}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  # --- CUC Time -------------------------------------------------------------

  @doc "Construct and validate a `%CucTime{}`."
  @spec cuc_new(
          CucTime.epoch(),
          pos_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {:ok, CucTime.t()} | {:error, Error.t()}
  def cuc_new(epoch, coarse_octets, fine_octets, coarse_seconds, fine_fraction \\ 0) do
    with {:ok, ep} <- validate_cuc_epoch(epoch),
         {:ok, c} <-
           Numbers.integer(coarse_octets, :u8,
             on_error: fn _ -> Error.invalid_format("coarse_octets", "must fit u8") end
           ),
         {:ok, f} <-
           Numbers.integer(fine_octets, :u8, on_error: fn _ -> Error.invalid_format("fine_octets", "must fit u8") end),
         {:ok, cs} <-
           Numbers.integer(coarse_seconds, :u64,
             on_error: fn _ -> Error.invalid_format("coarse_seconds", "must fit u64") end
           ),
         {:ok, ff} <-
           Numbers.integer(fine_fraction, :i128,
             min: 0,
             on_error: fn _ -> Error.invalid_format("fine_fraction", "must be a non-negative integer") end
           ) do
      case NIF.ccsds_cuc_new(ep, c, f, cs, ff) do
        {:ok, tuple} -> {:ok, decode_cuc_time(tuple)}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc "Return the `%CucPField{}` corresponding to a `%CucTime{}`."
  @spec cuc_p_field(CucTime.t()) :: {:ok, CucPField.t()} | {:error, Error.t()}
  def cuc_p_field(cuc) do
    with {:ok, {ep, c, f, cs, ff}} <- validate_cuc_struct(cuc) do
      case NIF.ccsds_cuc_p_field(ep, c, f, cs, ff) do
        {:ok, tuple} -> {:ok, decode_cuc_p_field(tuple)}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc "Convert a `%CucTime{}` into a continuous-scale instant."
  @spec cuc_to_instant(CucTime.t()) :: {:ok, tuple()} | {:error, Error.t()}
  def cuc_to_instant(cuc) do
    with {:ok, {ep, c, f, cs, ff}} <- validate_cuc_struct(cuc) do
      case NIF.ccsds_cuc_to_instant(ep, c, f, cs, ff) do
        {:ok, instant} -> {:ok, instant}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc """
  Convert a continuous-scale instant into a `%CucTime{}`.

  ## Options

    * `:epoch` - `:standard_1958_tai` (default) or `{:agency, scale, epoch_mjd}`
    * `:coarse_octets` - `1..7` (default `4`)
    * `:fine_octets` - `0..10` (default `2`)
  """
  @spec cuc_from_instant(Sidereon.Passes.instant_input(), keyword()) ::
          {:ok, CucTime.t()} | {:error, Error.t()}
  def cuc_from_instant(instant, opts \\ []) do
    with {:ok, instant_term} <-
           Terms.gnss_instant(instant, fn _ -> Error.invalid_format("instant", "invalid instant") end),
         {:ok, opts} <-
           Options.validate(opts,
             allowed: [:epoch, :coarse_octets, :fine_octets],
             on_error: &format_opt_error/1
           ),
         {:ok, ep} <- validate_cuc_epoch(Keyword.get(opts, :epoch, :standard_1958_tai)),
         {:ok, c} <-
           Numbers.integer(Keyword.get(opts, :coarse_octets, 4), :u8,
             on_error: fn _ -> Error.invalid_format("coarse_octets", "must fit u8") end
           ),
         {:ok, f} <-
           Numbers.integer(Keyword.get(opts, :fine_octets, 2), :u8,
             on_error: fn _ -> Error.invalid_format("fine_octets", "must fit u8") end
           ) do
      case NIF.ccsds_cuc_from_instant(instant_term, ep, c, f) do
        {:ok, tuple} -> {:ok, decode_cuc_time(tuple)}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc """
  Decode big-endian CCSDS CUC wire bytes into `%CucTime{}`.

  ## Options

    * `:implicit_p_field` - optional `%CucPField{}` when the P-field is omitted from `bytes`
    * `:agency_epoch` - optional `{scale, epoch_mjd}` required for Level 2 agency epochs
  """
  @spec decode_cuc(binary(), keyword()) :: {:ok, CucTime.t()} | {:error, Error.t()}
  def decode_cuc(bytes, opts \\ []) do
    with {:ok, bin} <- Terms.binary(bytes, fn _ -> Error.invalid_format("bytes", "must be a binary") end),
         {:ok, opts} <-
           Options.validate(opts,
             allowed: [:implicit_p_field, :agency_epoch],
             on_error: &format_opt_error/1
           ),
         {:ok, implicit_p} <- validate_optional_cuc_p_field(Keyword.get(opts, :implicit_p_field)),
         {:ok, agency_ep} <- validate_optional_cuc_agency(Keyword.get(opts, :agency_epoch)) do
      case NIF.ccsds_cuc_decode(bin, implicit_p, agency_ep) do
        {:ok, tuple} -> {:ok, decode_cuc_time(tuple)}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc """
  Encode a `%CucTime{}` into big-endian CCSDS wire bytes.

  ## Options

    * `:include_p_field` - boolean (default `true`)
  """
  @spec encode_cuc(CucTime.t(), keyword()) :: {:ok, binary()} | {:error, Error.t()}
  def encode_cuc(cuc, opts \\ []) do
    with {:ok, {ep, c, f, cs, ff}} <- validate_cuc_struct(cuc),
         {:ok, opts} <-
           Options.validate(opts,
             allowed: [:include_p_field],
             on_error: &format_opt_error/1
           ),
         {:ok, include_p} <-
           Terms.boolean(Keyword.get(opts, :include_p_field, true), fn _ ->
             Error.invalid_format("include_p_field", "must be boolean")
           end) do
      case NIF.ccsds_cuc_encode(ep, c, f, cs, ff, include_p) do
        {:ok, bin} -> {:ok, bin}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  # --- Private helpers ------------------------------------------------------

  defp decode_cds_p_field({agency_epoch, day_width, submillis_resolution, t_field_len}) do
    %CdsPField{
      agency_epoch: agency_epoch,
      day_width: day_width,
      submillis_resolution: submillis_resolution,
      t_field_len: t_field_len
    }
  end

  defp decode_cds_time({epoch, day_width, days, millis_of_day, sub_millis}) do
    %CdsTime{
      epoch: epoch,
      day_width: day_width,
      days: days,
      millis_of_day: millis_of_day,
      sub_millis: sub_millis
    }
  end

  defp decode_cuc_p_field({agency_epoch, coarse_octets, fine_octets, agency_reserved_bits, t_field_len}) do
    %CucPField{
      agency_epoch: agency_epoch,
      coarse_octets: coarse_octets,
      fine_octets: fine_octets,
      agency_reserved_bits: agency_reserved_bits,
      t_field_len: t_field_len
    }
  end

  defp decode_cuc_time({epoch, coarse_octets, fine_octets, coarse_seconds, fine_fraction}) do
    %CucTime{
      epoch: epoch,
      coarse_octets: coarse_octets,
      fine_octets: fine_octets,
      coarse_seconds: coarse_seconds,
      fine_fraction: fine_fraction
    }
  end

  defp validate_cds_epoch(:standard_1958), do: {:ok, :standard_1958}

  defp validate_cds_epoch({:agency, mjd}) do
    with {:ok, m} <- Numbers.integer(mjd, :i32, on_error: fn _ -> Error.invalid_format("epoch", "mjd must fit i32") end) do
      {:ok, {:agency, m}}
    end
  end

  defp validate_cds_epoch(_other),
    do: {:error, Error.invalid_format("epoch", "expected :standard_1958 or {:agency, mjd}")}

  defp validate_cds_submillis(:none), do: {:ok, :none}

  defp validate_cds_submillis({:microseconds, us}) do
    with {:ok, u} <-
           Numbers.integer(us, :u16,
             on_error: fn _ -> Error.invalid_format("sub_millis", "microseconds must fit u16") end
           ) do
      {:ok, {:microseconds, u}}
    end
  end

  defp validate_cds_submillis({:picoseconds, ps}) do
    with {:ok, p} <-
           Numbers.integer(ps, :u32,
             on_error: fn _ -> Error.invalid_format("sub_millis", "picoseconds must fit u32") end
           ) do
      {:ok, {:picoseconds, p}}
    end
  end

  defp validate_cds_submillis(_other),
    do: {:error, Error.invalid_format("sub_millis", "expected :none, {:microseconds, us}, or {:picoseconds, ps}")}

  defp validate_cds_struct(cds) do
    with {:ok, %CdsTime{epoch: ep, day_width: w, days: d, millis_of_day: ms, sub_millis: sub}} <-
           Terms.struct_of(cds, CdsTime, fn _ -> Error.invalid_format("cds", "expected Ccsds.CdsTime") end),
         {:ok, ep} <- validate_cds_epoch(ep),
         {:ok, w} <-
           Terms.member(w, [:bits_16, :bits_24], fn _ ->
             Error.invalid_format("day_width", "must be :bits_16 or :bits_24")
           end),
         {:ok, d} <- Numbers.integer(d, :u32, on_error: fn _ -> Error.invalid_format("days", "must fit u32") end),
         {:ok, ms} <-
           Numbers.integer(ms, :u32, on_error: fn _ -> Error.invalid_format("millis_of_day", "must fit u32") end),
         {:ok, sub} <- validate_cds_submillis(sub) do
      {:ok, {ep, w, d, ms, sub}}
    end
  end

  defp validate_cuc_epoch(:standard_1958_tai), do: {:ok, :standard_1958_tai}

  defp validate_cuc_epoch({:agency, scale, epoch_mjd}) do
    with {:ok, scale_str} <- Terms.scale_label(scale, fn _ -> Error.invalid_format("epoch", "unknown time scale") end),
         {:ok, m} <-
           Numbers.integer(epoch_mjd, :i32, on_error: fn _ -> Error.invalid_format("epoch", "mjd must fit i32") end) do
      {:ok, {:agency, scale_str, m}}
    end
  end

  defp validate_cuc_epoch(_other),
    do: {:error, Error.invalid_format("epoch", "expected :standard_1958_tai or {:agency, scale, mjd}")}

  defp validate_cuc_p_field_struct(p_field) do
    with {:ok, %CucPField{agency_epoch: a, coarse_octets: c, fine_octets: f, agency_reserved_bits: r}} <-
           Terms.struct_of(p_field, CucPField, fn _ -> Error.invalid_format("p_field", "expected Ccsds.CucPField") end),
         {:ok, a} <- Terms.boolean(a, fn _ -> Error.invalid_format("agency_epoch", "must be boolean") end),
         {:ok, c} <- Numbers.integer(c, :u8, on_error: fn _ -> Error.invalid_format("coarse_octets", "must fit u8") end),
         {:ok, f} <- Numbers.integer(f, :u8, on_error: fn _ -> Error.invalid_format("fine_octets", "must fit u8") end),
         {:ok, r} <-
           Numbers.integer(r, :u8, on_error: fn _ -> Error.invalid_format("agency_reserved_bits", "must fit u8") end) do
      {:ok, {a, c, f, r}}
    end
  end

  defp validate_cuc_struct(cuc) do
    with {:ok, %CucTime{epoch: ep, coarse_octets: c, fine_octets: f, coarse_seconds: cs, fine_fraction: ff}} <-
           Terms.struct_of(cuc, CucTime, fn _ -> Error.invalid_format("cuc", "expected Ccsds.CucTime") end),
         {:ok, ep} <- validate_cuc_epoch(ep),
         {:ok, c} <- Numbers.integer(c, :u8, on_error: fn _ -> Error.invalid_format("coarse_octets", "must fit u8") end),
         {:ok, f} <- Numbers.integer(f, :u8, on_error: fn _ -> Error.invalid_format("fine_octets", "must fit u8") end),
         {:ok, cs} <-
           Numbers.integer(cs, :u64, on_error: fn _ -> Error.invalid_format("coarse_seconds", "must fit u64") end),
         {:ok, ff} <-
           Numbers.integer(ff, :i128,
             min: 0,
             on_error: fn _ -> Error.invalid_format("fine_fraction", "must be a non-negative integer") end
           ) do
      {:ok, {ep, c, f, cs, ff}}
    end
  end

  defp validate_optional_cuc_p_field(nil), do: {:ok, nil}
  defp validate_optional_cuc_p_field(p_field), do: validate_cuc_p_field_struct(p_field)

  defp validate_optional_cuc_agency(nil), do: {:ok, nil}

  defp validate_optional_cuc_agency({scale, mjd}) do
    with {:ok, scale_str} <-
           Terms.scale_label(scale, fn _ -> Error.invalid_format("agency_epoch", "unknown time scale") end),
         {:ok, m} <-
           Numbers.integer(mjd, :i32, on_error: fn _ -> Error.invalid_format("agency_epoch", "mjd must fit i32") end) do
      {:ok, {scale_str, m}}
    end
  end

  defp validate_optional_cuc_agency(_other),
    do: {:error, Error.invalid_format("agency_epoch", "expected nil or {scale, mjd}")}

  defp format_opt_error(:not_keyword), do: Error.invalid_format("opts", "opts must be a keyword list")

  defp format_opt_error({:wrong_struct, mod}),
    do: Error.invalid_format("opts", "unexpected option struct #{inspect(mod)}")

  defp format_opt_error({:unsupported, key}), do: Error.invalid_format("opts", "unsupported option #{inspect(key)}")
  defp format_opt_error({:unknown, key}), do: Error.invalid_format("opts", "unknown option #{inspect(key)}")

  defp format_opt_error({:conflict, a, b}),
    do: Error.invalid_format("opts", "conflicting options #{inspect(a)} and #{inspect(b)}")

  defp format_opt_error({:contradicts_data, key, reason}),
    do: Error.invalid_format("opts", "option #{inspect(key)}: #{reason}")
end
