defmodule Sidereon.GNSS.IgsErp do
  @moduledoc """
  Sans-I/O IGS Earth Rotation Parameter (ERP, version 2) parsing, IERS
  Conventions (2010) Chapter 8 zonal-tide restoration, RTKLIB-compatible
  evaluation, and Earth-orientation provider conversion (`sidereon::igs_erp`).
  """

  alias Sidereon.CoreDefaults
  alias Sidereon.EOP.PolarMotionSample
  alias Sidereon.GNSS.Almanac
  alias Sidereon.GNSS.IgsErp
  alias Sidereon.Iers2010EarthOrientationProvider
  alias Sidereon.Iers2010EarthOrientationProvider.Iers2010EopSample
  alias Sidereon.NIF
  alias Sidereon.Validation.{Numbers, Options, Terms}

  @type maybe_non_finite :: number() | :infinity | :neg_infinity | :nan
  @type ut1_convention ::
          :ut1_minus_utc
          | :ut1_minus_tai
          | :ut1r_minus_utc
          | :ut1r_minus_tai
          | :ut1s_minus_utc
          | :ut1s_minus_tai
  @type lod_convention :: :lod | :lod_r | :lod_s
  @type zonal_tide_policy :: :refuse_regularized | :restore_iers2010
  @type out_of_range_policy :: :strict | :extrapolate_rtklib
  @type nutation_offset ::
          {:dpsi_deps,
           %{
             dpsi_rad: float(),
             deps_rad: float(),
             dpsi_sigma_rad: float() | nil,
             deps_sigma_rad: float() | nil
           }}
          | {:dx_dy,
             %{
               dx_rad: float(),
               dy_rad: float(),
               dx_sigma_rad: float() | nil,
               dy_sigma_rad: float() | nil
             }}

  defmodule ErpError do
    @moduledoc "Typed error returned by `Sidereon.GNSS.IgsErp` functions."

    defexception [:kind, :detail, :message]

    @type kind ::
            :empty_input
            | :invalid_utf8
            | :unsupported_version
            | :invalid_header
            | :mixed_conventions
            | :malformed_line
            | :malformed_field
            | :zonal_tides_removed
            | :out_of_coverage
            | :invalid_input
            | :provider_error
            | :other

    @type t :: %__MODULE__{kind: kind(), detail: map(), message: String.t()}
  end

  defmodule ErpCorrelations do
    @moduledoc "Optional ERP parameter correlation coefficients (`C-XY`, `C-XT`, `C-YT`)."

    @enforce_keys [:xy, :x_ut1]
    defstruct [:xy, :x_ut1, :y_ut1]

    @type t :: %__MODULE__{xy: float(), x_ut1: float(), y_ut1: float() | nil}
  end

  defmodule IgsErpHeader do
    @moduledoc "Parsed metadata from an IGS ERP version 2 header."

    @enforce_keys [:version, :ut1_convention, :lod_convention, :comments]
    defstruct [:version, :ut1_convention, :lod_convention, :comments]

    @type t :: %__MODULE__{
            version: non_neg_integer(),
            ut1_convention: IgsErp.ut1_convention(),
            lod_convention: IgsErp.lod_convention(),
            comments: [String.t()]
          }
  end

  defmodule IgsErpRecord do
    @moduledoc "One epoch record from an IGS ERP version 2 file."

    alias Sidereon.GNSS.IgsErp.ErpCorrelations

    @enforce_keys [:mjd_utc, :xp_rad, :yp_rad, :xp_arcsec, :yp_arcsec, :ut1_s, :lod_s_d, :tt_julian_centuries]
    defstruct [
      :mjd_utc,
      :xp_rad,
      :yp_rad,
      :xp_arcsec,
      :yp_arcsec,
      :ut1_s,
      :lod_s_d,
      :xp_sigma_rad,
      :yp_sigma_rad,
      :ut1_sigma_s,
      :lod_sigma_s_d,
      :nr,
      :nf,
      :nt,
      :xpr_rad_d,
      :ypr_rad_d,
      :xpr_arcsec_d,
      :ypr_arcsec_d,
      :xpr_sigma_rad_d,
      :ypr_sigma_rad_d,
      :correlations,
      :nutation,
      :tt_julian_centuries
    ]

    @type t :: %__MODULE__{
            mjd_utc: float(),
            xp_rad: float(),
            yp_rad: float(),
            xp_arcsec: float(),
            yp_arcsec: float(),
            ut1_s: float(),
            lod_s_d: float(),
            xp_sigma_rad: float() | nil,
            yp_sigma_rad: float() | nil,
            ut1_sigma_s: float() | nil,
            lod_sigma_s_d: float() | nil,
            nr: non_neg_integer() | nil,
            nf: non_neg_integer() | nil,
            nt: non_neg_integer() | nil,
            xpr_rad_d: float() | nil,
            ypr_rad_d: float() | nil,
            xpr_arcsec_d: float() | nil,
            ypr_arcsec_d: float() | nil,
            xpr_sigma_rad_d: float() | nil,
            ypr_sigma_rad_d: float() | nil,
            correlations: ErpCorrelations.t() | nil,
            nutation: IgsErp.nutation_offset() | nil,
            tt_julian_centuries: float()
          }
  end

  defmodule ErpEvalOptions do
    @moduledoc "Evaluation options for `Sidereon.GNSS.IgsErp`."

    defstruct zonal_tide_policy: :refuse_regularized,
              out_of_range_policy: :strict

    @type t :: %__MODULE__{
            zonal_tide_policy: IgsErp.zonal_tide_policy(),
            out_of_range_policy: IgsErp.out_of_range_policy()
          }

    @doc "Strict defaults (`:refuse_regularized`, `:strict`)."
    @spec new() :: t()
    def new, do: %__MODULE__{}

    @doc "RTKLIB `geterp` boundary extrapolation while still refusing regularized series."
    @spec rtklib_compatible() :: t()
    def rtklib_compatible,
      do: %__MODULE__{zonal_tide_policy: :refuse_regularized, out_of_range_policy: :extrapolate_rtklib}
  end

  defmodule ErpValue do
    @moduledoc "Evaluated full Earth rotation parameters at one epoch."

    @enforce_keys [
      :mjd_utc,
      :xp_rad,
      :yp_rad,
      :xp_arcsec,
      :yp_arcsec,
      :ut1_minus_utc_s,
      :ut1_minus_tai_s,
      :lod_s_d,
      :extrapolated,
      :zonal_tides_restored
    ]
    defstruct [
      :mjd_utc,
      :xp_rad,
      :yp_rad,
      :xp_arcsec,
      :yp_arcsec,
      :ut1_minus_utc_s,
      :ut1_minus_tai_s,
      :lod_s_d,
      :xpr_rad_d,
      :ypr_rad_d,
      :extrapolated,
      :zonal_tides_restored
    ]

    @type t :: %__MODULE__{
            mjd_utc: float(),
            xp_rad: float(),
            yp_rad: float(),
            xp_arcsec: float(),
            yp_arcsec: float(),
            ut1_minus_utc_s: float(),
            ut1_minus_tai_s: float(),
            lod_s_d: float(),
            xpr_rad_d: float() | nil,
            ypr_rad_d: float() | nil,
            extrapolated: boolean(),
            zonal_tides_restored: boolean()
          }
  end

  defmodule ZonalTideCorrection do
    @moduledoc "Effect of zonal Earth tides on UT1, LOD, and Earth rotation rate (IERS 2010 Table 8.1)."

    @enforce_keys [:dut1_s, :dlod_s_d, :domega_rad_s]
    defstruct [:dut1_s, :dlod_s_d, :domega_rad_s]

    @type t :: %__MODULE__{dut1_s: float(), dlod_s_d: float(), domega_rad_s: float()}
  end

  @derive {Inspect, except: [:handle]}
  @enforce_keys [:handle, :header, :records, :has_zonal_tides_removed]
  defstruct [:handle, :header, :records, :has_zonal_tides_removed]

  @type t :: %__MODULE__{
          handle: reference(),
          header: IgsErpHeader.t(),
          records: [IgsErpRecord.t()],
          has_zonal_tides_removed: boolean()
        }

  @allowed_eval_opt_keys [:zonal_tide_policy, :out_of_range_policy]
  @unsupported_eval_opt_keys [:prefer_bulletin_b, :use_pole_rates, :week_modulo_1024]

  @doc "Arcseconds to radians constant matching RTKLIB `AS2R`."
  @spec arcsec_to_rad() :: float()
  def arcsec_to_rad, do: elem(NIF.igs_erp_constants(), 0)

  @doc "Number of short-period zonal-tide terms (< 35 days) defining `UT1 - UT1R` (41)."
  @spec ut1r_term_count() :: pos_integer()
  def ut1r_term_count, do: elem(NIF.igs_erp_constants(), 1)

  @doc "Total number of IERS 2010 Table 8.1 zonal-tide terms defining `UT1 - UT1S` (62)."
  @spec ut1s_term_count() :: pos_integer()
  def ut1s_term_count, do: elem(NIF.igs_erp_constants(), 2)

  @doc "Compute Simon et al. (1994) lunisolar fundamental arguments `{l, lp, f, d, omega}` in radians at TT Julian centuries `t_jc`."
  @spec lunisolar_fundamental_arguments(maybe_non_finite()) ::
          {:ok, {float(), float(), float(), float(), float()}} | {:error, ErpError.t()}
  def lunisolar_fundamental_arguments(t_jc) do
    with {:ok, t} <-
           Numbers.float_or_non_finite_atom(t_jc,
             on_error: fn _ -> erp_invalid("t_jc", "must be a finite number") end
           ) do
      case NIF.igs_erp_lunisolar_fundamental_arguments(t) do
        {:ok, tuple} -> {:ok, tuple}
        {:error, details} -> {:error, struct!(ErpError, details)}
      end
    end
  end

  @doc "Evaluate the 41-term short-period zonal-tide correction (`UT1 - UT1R`, `LOD - LODR`, `Omega - OmegaR`)."
  @spec zonal_tide_ut1r_correction(maybe_non_finite()) ::
          {:ok, ZonalTideCorrection.t()} | {:error, ErpError.t()}
  def zonal_tide_ut1r_correction(t_jc) do
    with {:ok, t} <-
           Numbers.float_or_non_finite_atom(t_jc,
             on_error: fn _ -> erp_invalid("t_jc", "must be a finite number") end
           ) do
      case NIF.igs_erp_zonal_tide_ut1r_correction(t) do
        {:ok, raw} -> {:ok, struct!(ZonalTideCorrection, raw)}
        {:error, details} -> {:error, struct!(ErpError, details)}
      end
    end
  end

  @doc "Evaluate the 62-term full zonal-tide correction (`UT1 - UT1S`, `LOD - LODS`, `Omega - OmegaS`)."
  @spec zonal_tide_ut1s_correction(maybe_non_finite()) ::
          {:ok, ZonalTideCorrection.t()} | {:error, ErpError.t()}
  def zonal_tide_ut1s_correction(t_jc) do
    with {:ok, t} <-
           Numbers.float_or_non_finite_atom(t_jc,
             on_error: fn _ -> erp_invalid("t_jc", "must be a finite number") end
           ) do
      case NIF.igs_erp_zonal_tide_ut1s_correction(t) do
        {:ok, raw} -> {:ok, struct!(ZonalTideCorrection, raw)}
        {:error, details} -> {:error, struct!(ErpError, details)}
      end
    end
  end

  @doc "Parse an IGS ERP version 2 file from UTF-8 text or raw bytes."
  @spec parse(binary()) :: {:ok, t()} | {:error, ErpError.t()}
  def parse(bytes) do
    with {:ok, bin} <- Terms.binary(bytes, fn _ -> erp_invalid("bytes", "expected binary") end) do
      NIF.igs_erp_parse(bin) |> decode_erp_file()
    end
  end

  @doc "Alias for `parse/1` accepting raw bytes."
  @spec parse_bytes(binary()) :: {:ok, t()} | {:error, ErpError.t()}
  def parse_bytes(bytes), do: parse(bytes)

  @doc "Return whether the file's UT1 or LOD column has zonal Earth tides removed."
  @spec has_zonal_tides_removed?(t()) :: boolean()
  def has_zonal_tides_removed?(%__MODULE__{has_zonal_tides_removed: removed}), do: removed

  @doc "Return a copy of the ERP file with IERS 2010 Chapter 8 zonal tides restored onto any `UT1R`/`LODR` or `UT1S`/`LODS` columns."
  @spec restore_zonal_tides(t()) :: {:ok, t()} | {:error, ErpError.t()}
  def restore_zonal_tides(erp) do
    with {:ok, %__MODULE__{handle: handle}} <- require_erp(erp) do
      NIF.igs_erp_restore_zonal_tides(handle) |> decode_erp_file()
    end
  end

  @doc "Evaluate Earth rotation parameters at `epoch` under strict defaults."
  @spec evaluate(t(), Almanac.instant()) :: {:ok, ErpValue.t()} | {:error, ErpError.t()}
  def evaluate(erp, epoch), do: evaluate_with_options(erp, epoch, %ErpEvalOptions{})

  @doc "Evaluate Earth rotation parameters at `epoch` under explicit `ErpEvalOptions`."
  @spec evaluate_with_options(t(), Almanac.instant(), ErpEvalOptions.t() | keyword()) ::
          {:ok, ErpValue.t()} | {:error, ErpError.t()}
  def evaluate_with_options(erp, epoch, opts \\ %ErpEvalOptions{}) do
    with {:ok, %__MODULE__{handle: handle}} <- require_erp(erp),
         {:ok, epoch_term} <- encode_instant(epoch),
         {:ok, opts_term} <- encode_eval_options(opts) do
      case NIF.igs_erp_evaluate(handle, epoch_term, opts_term) do
        {:ok, raw} -> {:ok, struct!(ErpValue, raw)}
        {:error, details} -> {:error, struct!(ErpError, details)}
      end
    end
  end

  @doc "Evaluate Earth rotation parameters at a UTC Modified Julian Date under explicit `ErpEvalOptions`."
  @spec evaluate_at_utc_mjd(t(), maybe_non_finite(), ErpEvalOptions.t() | keyword()) ::
          {:ok, ErpValue.t()} | {:error, ErpError.t()}
  def evaluate_at_utc_mjd(erp, mjd_utc, opts \\ %ErpEvalOptions{}) do
    with {:ok, %__MODULE__{handle: handle}} <- require_erp(erp),
         {:ok, mjd} <-
           Numbers.float_or_non_finite_atom(mjd_utc,
             on_error: fn _ -> erp_invalid("mjd_utc", "must be a finite number") end
           ),
         {:ok, opts_term} <- encode_eval_options(opts) do
      case NIF.igs_erp_evaluate_at_utc_mjd(handle, mjd, opts_term) do
        {:ok, raw} -> {:ok, struct!(ErpValue, raw)}
        {:error, details} -> {:error, struct!(ErpError, details)}
      end
    end
  end

  @doc """
  Convert the ERP file into daily midnight-UTC `Iers2010EopSample` values.

  Consecutive records must not be more than 37 days apart. `missing_celestial_pole`
  is what a day without `dX`/`dY` gets, a
  `t:Sidereon.EOP.missing_field_policy/0`: `nil` offsets with `:keep`, the default,
  zeros with `:zero`, and no sample with `:skip_row`.
  """
  @spec to_iers2010_eop_samples(t(), zonal_tide_policy(), Sidereon.EOP.missing_field_policy()) ::
          {:ok, [Iers2010EopSample.t()]} | {:error, ErpError.t()}
  def to_iers2010_eop_samples(erp, tide_policy \\ :refuse_regularized, missing_celestial_pole \\ default_missing()) do
    with {:ok, %__MODULE__{handle: handle}} <- require_erp(erp),
         {:ok, policy} <- encode_zonal_tide_policy(tide_policy),
         {:ok, missing} <- encode_missing(missing_celestial_pole) do
      case NIF.igs_erp_to_iers2010_eop_samples(handle, policy, missing) do
        {:ok, samples} -> {:ok, Enum.map(samples, &struct!(Iers2010EopSample, &1))}
        {:error, details} -> {:error, struct!(ErpError, details)}
      end
    end
  end

  @doc """
  Convert the ERP file into a strict `Sidereon.Iers2010EarthOrientationProvider`.

  Consecutive records must not be more than 37 days apart. The provider refuses every
  epoch next to a day without `dX`/`dY`, and so all epochs of a file without these
  columns, as most IGS files are. With `:zero` as `missing_celestial_pole` it transforms
  with `dX = dY = 0`, which leaves out up to about 0.45 milliarcseconds: 14 mm on the
  ground and 60 mm at a GPS orbit.
  """
  @spec to_iers2010_provider(t(), zonal_tide_policy(), Sidereon.EOP.missing_field_policy()) ::
          {:ok, Iers2010EarthOrientationProvider.t()} | {:error, ErpError.t()}
  def to_iers2010_provider(erp, tide_policy \\ :refuse_regularized, missing_celestial_pole \\ default_missing()) do
    with {:ok, %__MODULE__{handle: handle}} <- require_erp(erp),
         {:ok, policy} <- encode_zonal_tide_policy(tide_policy),
         {:ok, missing} <- encode_missing(missing_celestial_pole) do
      case NIF.igs_erp_to_iers2010_provider(handle, policy, missing) do
        {:ok, provider_handle} -> {:ok, %Iers2010EarthOrientationProvider{handle: provider_handle}}
        {:error, details} -> {:error, struct!(ErpError, details)}
      end
    end
  end

  @doc "Convert every ERP record's terrestrial pole coordinates into `PolarMotionSample` values."
  @spec to_polar_motion_samples(t()) :: {:ok, [PolarMotionSample.t()]} | {:error, ErpError.t()}
  def to_polar_motion_samples(erp) do
    with {:ok, %__MODULE__{handle: handle}} <- require_erp(erp) do
      case NIF.igs_erp_to_polar_motion_samples(handle) do
        {:ok, samples} -> {:ok, Enum.map(samples, &struct!(PolarMotionSample, &1))}
        {:error, details} -> {:error, struct!(ErpError, details)}
      end
    end
  end

  # --- helpers -------------------------------------------------------------

  defp require_erp(erp) do
    Terms.struct_of(erp, __MODULE__, fn _ -> erp_invalid("erp", "expected Sidereon.GNSS.IgsErp") end)
  end

  defp erp_invalid(field, reason) do
    %ErpError{
      kind: :invalid_input,
      detail: %{field: field, reason: reason},
      message: "invalid ERP input #{field}: #{reason}"
    }
  end

  defp decode_erp_file({:ok, {handle, header, records, has_removed}}) do
    {:ok,
     %__MODULE__{
       handle: handle,
       header: struct!(IgsErpHeader, header),
       records: Enum.map(records, &decode_record/1),
       has_zonal_tides_removed: has_removed
     }}
  end

  defp decode_erp_file({:error, details}), do: {:error, struct!(ErpError, details)}

  defp decode_record(raw) do
    correlations =
      case raw.correlations do
        nil -> nil
        map -> struct!(ErpCorrelations, map)
      end

    struct!(IgsErpRecord, %{raw | correlations: correlations})
  end

  defp encode_instant(epoch) do
    Terms.gnss_instant(epoch, fn _ -> erp_invalid("epoch", "unsupported instant representation") end)
  end

  defp default_missing, do: CoreDefaults.get(:finals_conversion, :missing_celestial_pole)

  defp encode_missing(policy) do
    with {:ok, policy} <-
           Terms.member(policy, [:keep, :zero, :skip_row], fn _ ->
             erp_invalid("missing_celestial_pole", "must be :keep, :zero or :skip_row")
           end),
         do: {:ok, Atom.to_string(policy)}
  end

  defp encode_zonal_tide_policy(policy) do
    Terms.member(policy, [:refuse_regularized, :restore_iers2010], fn _ ->
      erp_invalid("zonal_tide_policy", "must be :refuse_regularized or :restore_iers2010")
    end)
  end

  defp encode_eval_options(opts) do
    with {:ok, validated} <-
           Options.validate(opts,
             struct: ErpEvalOptions,
             allowed: @allowed_eval_opt_keys,
             unsupported: @unsupported_eval_opt_keys,
             on_error: &eval_option_error/1
           ) do
      s =
        case validated do
          %ErpEvalOptions{} = struct_val -> struct_val
          kw -> struct(ErpEvalOptions, kw)
        end

      with {:ok, z} <- encode_zonal_tide_policy(s.zonal_tide_policy),
           {:ok, o} <-
             Terms.member(s.out_of_range_policy, [:strict, :extrapolate_rtklib], fn _ ->
               erp_invalid("out_of_range_policy", "must be :strict or :extrapolate_rtklib")
             end) do
        {:ok, %{zonal_tide_policy: z, out_of_range_policy: o}}
      end
    end
  end

  defp eval_option_error({:unsupported, key}),
    do: erp_invalid("options", "unsupported ErpEvalOptions option #{inspect(key)}")

  defp eval_option_error({:unknown, key}), do: erp_invalid("options", "unknown option #{inspect(key)}")

  defp eval_option_error({:wrong_struct, mod}),
    do: erp_invalid("options", "expected ErpEvalOptions or keyword list, got #{inspect(mod)}")

  defp eval_option_error(_other), do: erp_invalid("options", "expected ErpEvalOptions or keyword list")
end
