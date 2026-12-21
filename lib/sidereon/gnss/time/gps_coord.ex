defmodule Sidereon.GNSS.Time.GpsCoord do
  @moduledoc """
  Scale-dependent continuous GPS coordinate seconds (`GpsCoordSeconds`), GPS
  coordinate days (`GpsCoordDays`), and split Modified Julian Date
  (`ModifiedJulianDateSplit`) conversions.

  All coordinates are measured continuously in the instant's own time scale
  relative to `1980-01-06T00:00:00` (`JD 2444244.5`, `MJD 44244.0`) for GPS
  coordinates, or `1858-11-17T00:00:00` (`JD 2400000.5`) for MJD. Stored UTC or
  GLONASST `:60` leap-second labels have no unique continuous coordinate and
  return `{:error, %TimeModelError{}}`.
  """

  alias Sidereon.GNSS.Time.TimeModelError
  alias Sidereon.NIF
  alias Sidereon.Validation.{Numbers, Terms}

  defmodule Seconds do
    @moduledoc "Continuous seconds since `1980-01-06T00:00:00` in `:scale`, split into `whole_s` and `frac_s` in `[0, 1)`."
    @enforce_keys [:scale, :whole_s, :frac_s]
    defstruct [:scale, :whole_s, :frac_s]

    @type t :: %__MODULE__{
            scale: String.t(),
            whole_s: integer(),
            frac_s: float()
          }
  end

  defmodule Days do
    @moduledoc "Continuous days since `1980-01-06T00:00:00` in `:scale`, split into `days` and `fraction` in `[0, 1)`."
    @enforce_keys [:scale, :days, :fraction]
    defstruct [:scale, :days, :fraction]

    @type t :: %__MODULE__{
            scale: String.t(),
            days: integer(),
            fraction: float()
          }
  end

  defmodule ModifiedJulianDateSplit do
    @moduledoc "Scale-dependent two-part Modified Julian Date (`MJD = JD - 2400000.5`)."
    @enforce_keys [:scale, :mjd_whole, :fraction]
    defstruct [:scale, :mjd_whole, :fraction]

    @type t :: %__MODULE__{
            scale: String.t(),
            mjd_whole: float(),
            fraction: float()
          }
  end

  @doc "Julian Date of the GPS epoch (`2_444_244.5`)."
  @spec gps_epoch_jd() :: float()
  def gps_epoch_jd, do: elem(NIF.gps_coord_constants(), 0)

  @doc "Modified Julian Date of the GPS epoch (`44_244`)."
  @spec gps_epoch_mjd() :: integer()
  def gps_epoch_mjd, do: elem(NIF.gps_coord_constants(), 1)

  @doc "Integer Julian Day Number of the GPS epoch calendar day (`2_444_245`)."
  @spec gps_epoch_jdn() :: integer()
  def gps_epoch_jdn, do: elem(NIF.gps_coord_constants(), 2)

  @doc "Construct a split `GpsCoord.Seconds` value."
  @spec seconds_new(atom() | String.t(), integer(), number()) ::
          {:ok, Seconds.t()} | {:error, TimeModelError.t()}
  def seconds_new(scale, whole_s, frac_s) do
    with {:ok, scale_str} <- Terms.scale_label(scale, fn _ -> TimeModelError.invalid("scale", "unknown time scale") end),
         {:ok, w} <-
           Numbers.integer(whole_s, :i64, on_error: fn _ -> TimeModelError.invalid("whole_s", "must fit i64") end),
         {:ok, f} <-
           Numbers.float_or_non_finite_atom(frac_s,
             on_error: fn _ -> TimeModelError.invalid("frac_s", "must be a number") end
           ) do
      case NIF.gps_coord_seconds_new(scale_str, w, f) do
        {:ok, {s, whole, frac}} -> {:ok, %Seconds{scale: s, whole_s: whole, frac_s: frac}}
        {:error, err} -> {:error, TimeModelError.from_nif_map(err)}
      end
    end
  end

  @doc "Split a floating-point GPS coordinate seconds value into `GpsCoord.Seconds`."
  @spec seconds_from_float(atom() | String.t(), number()) ::
          {:ok, Seconds.t()} | {:error, TimeModelError.t()}
  def seconds_from_float(scale, seconds) do
    with {:ok, scale_str} <- Terms.scale_label(scale, fn _ -> TimeModelError.invalid("scale", "unknown time scale") end),
         {:ok, sec} <-
           Numbers.float_or_non_finite_atom(seconds,
             on_error: fn _ -> TimeModelError.invalid("seconds", "must be a number") end
           ) do
      case NIF.gps_coord_seconds_from_seconds(scale_str, sec) do
        {:ok, {s, whole, frac}} -> {:ok, %Seconds{scale: s, whole_s: whole, frac_s: frac}}
        {:error, err} -> {:error, TimeModelError.from_nif_map(err)}
      end
    end
  end

  @doc "Recombine a `GpsCoord.Seconds` into a single `float()` rounded once to nearest."
  @spec seconds_to_float(Seconds.t()) :: {:ok, float()} | {:error, TimeModelError.t()}
  def seconds_to_float(coord) do
    with {:ok, %Seconds{scale: scale, whole_s: whole_s, frac_s: frac_s}} <-
           Terms.struct_of(coord, Seconds, fn _ -> TimeModelError.invalid("coord", "expected GpsCoord.Seconds") end),
         {:ok, scale_str} <- Terms.scale_label(scale, fn _ -> TimeModelError.invalid("scale", "unknown time scale") end),
         {:ok, w} <-
           Numbers.integer(whole_s, :i64, on_error: fn _ -> TimeModelError.invalid("whole_s", "must fit i64") end),
         {:ok, f} <-
           Numbers.float_or_non_finite_atom(frac_s,
             on_error: fn _ -> TimeModelError.invalid("frac_s", "must be a number") end
           ) do
      case NIF.gps_coord_seconds_to_seconds(scale_str, w, f) do
        {:ok, val} -> {:ok, val}
        {:error, err} -> {:error, TimeModelError.from_nif_map(err)}
      end
    end
  end

  @doc "Convert a `GpsCoord.Seconds` into a scale-tagged split-JD instant."
  @spec seconds_to_instant(Seconds.t()) :: {:ok, tuple()} | {:error, TimeModelError.t()}
  def seconds_to_instant(coord) do
    with {:ok, %Seconds{scale: scale, whole_s: whole_s, frac_s: frac_s}} <-
           Terms.struct_of(coord, Seconds, fn _ -> TimeModelError.invalid("coord", "expected GpsCoord.Seconds") end),
         {:ok, scale_str} <- Terms.scale_label(scale, fn _ -> TimeModelError.invalid("scale", "unknown time scale") end),
         {:ok, w} <-
           Numbers.integer(whole_s, :i64, on_error: fn _ -> TimeModelError.invalid("whole_s", "must fit i64") end),
         {:ok, f} <-
           Numbers.float_or_non_finite_atom(frac_s,
             on_error: fn _ -> TimeModelError.invalid("frac_s", "must be a number") end
           ) do
      case NIF.gps_coord_seconds_to_instant(scale_str, w, f) do
        {:ok, instant} -> {:ok, instant}
        {:error, err} -> {:error, TimeModelError.from_nif_map(err)}
      end
    end
  end

  @doc "Extract split `GpsCoord.Seconds` from an instant."
  @spec seconds_from_instant(Sidereon.Passes.instant_input()) ::
          {:ok, Seconds.t()} | {:error, TimeModelError.t()}
  def seconds_from_instant(instant) do
    with {:ok, instant_term} <-
           Terms.gnss_instant(instant, fn _ -> TimeModelError.invalid("instant", "invalid instant") end) do
      case NIF.gps_coord_seconds_from_instant(instant_term) do
        {:ok, {s, whole, frac}} -> {:ok, %Seconds{scale: s, whole_s: whole, frac_s: frac}}
        {:error, err} -> {:error, TimeModelError.from_nif_map(err)}
      end
    end
  end

  @doc "Construct an instant in `scale` from floating-point GPS coordinate seconds."
  @spec instant_from_gps_coord_seconds(atom() | String.t(), number()) ::
          {:ok, tuple()} | {:error, TimeModelError.t()}
  def instant_from_gps_coord_seconds(scale, seconds) do
    with {:ok, scale_str} <- Terms.scale_label(scale, fn _ -> TimeModelError.invalid("scale", "unknown time scale") end),
         {:ok, sec} <-
           Numbers.float_or_non_finite_atom(seconds,
             on_error: fn _ -> TimeModelError.invalid("seconds", "must be a number") end
           ) do
      case NIF.instant_from_gps_coord_seconds(scale_str, sec) do
        {:ok, instant} -> {:ok, instant}
        {:error, err} -> {:error, TimeModelError.from_nif_map(err)}
      end
    end
  end

  @doc "Return an instant's continuous GPS coordinate seconds as a single `float()`."
  @spec instant_to_gps_coord_seconds(Sidereon.Passes.instant_input()) ::
          {:ok, float()} | {:error, TimeModelError.t()}
  def instant_to_gps_coord_seconds(instant) do
    with {:ok, instant_term} <-
           Terms.gnss_instant(instant, fn _ -> TimeModelError.invalid("instant", "invalid instant") end) do
      case NIF.instant_to_gps_coord_seconds(instant_term) do
        {:ok, val} -> {:ok, val}
        {:error, err} -> {:error, TimeModelError.from_nif_map(err)}
      end
    end
  end

  @doc "Construct a split `GpsCoord.Days` value."
  @spec days_new(atom() | String.t(), integer(), number()) ::
          {:ok, Days.t()} | {:error, TimeModelError.t()}
  def days_new(scale, days, fraction) do
    with {:ok, scale_str} <- Terms.scale_label(scale, fn _ -> TimeModelError.invalid("scale", "unknown time scale") end),
         {:ok, d} <- Numbers.integer(days, :i64, on_error: fn _ -> TimeModelError.invalid("days", "must fit i64") end),
         {:ok, f} <-
           Numbers.float_or_non_finite_atom(fraction,
             on_error: fn _ -> TimeModelError.invalid("fraction", "must be a number") end
           ) do
      case NIF.gps_coord_days_new(scale_str, d, f) do
        {:ok, {s, whole_days, frac}} -> {:ok, %Days{scale: s, days: whole_days, fraction: frac}}
        {:error, err} -> {:error, TimeModelError.from_nif_map(err)}
      end
    end
  end

  @doc "Recombine a `GpsCoord.Days` into a single `float()` day count."
  @spec days_to_float(Days.t()) :: {:ok, float()} | {:error, TimeModelError.t()}
  def days_to_float(gps_days) do
    with {:ok, %Days{scale: scale, days: days, fraction: fraction}} <-
           Terms.struct_of(gps_days, Days, fn _ -> TimeModelError.invalid("gps_days", "expected GpsCoord.Days") end),
         {:ok, scale_str} <- Terms.scale_label(scale, fn _ -> TimeModelError.invalid("scale", "unknown time scale") end),
         {:ok, d} <- Numbers.integer(days, :i64, on_error: fn _ -> TimeModelError.invalid("days", "must fit i64") end),
         {:ok, f} <-
           Numbers.float_or_non_finite_atom(fraction,
             on_error: fn _ -> TimeModelError.invalid("fraction", "must be a number") end
           ) do
      case NIF.gps_coord_days_to_days(scale_str, d, f) do
        {:ok, val} -> {:ok, val}
        {:error, err} -> {:error, TimeModelError.from_nif_map(err)}
      end
    end
  end

  @doc "Convert a `GpsCoord.Days` into a scale-tagged split-JD instant."
  @spec days_to_instant(Days.t()) :: {:ok, tuple()} | {:error, TimeModelError.t()}
  def days_to_instant(gps_days) do
    with {:ok, %Days{scale: scale, days: days, fraction: fraction}} <-
           Terms.struct_of(gps_days, Days, fn _ -> TimeModelError.invalid("gps_days", "expected GpsCoord.Days") end),
         {:ok, scale_str} <- Terms.scale_label(scale, fn _ -> TimeModelError.invalid("scale", "unknown time scale") end),
         {:ok, d} <- Numbers.integer(days, :i64, on_error: fn _ -> TimeModelError.invalid("days", "must fit i64") end),
         {:ok, f} <-
           Numbers.float_or_non_finite_atom(fraction,
             on_error: fn _ -> TimeModelError.invalid("fraction", "must be a number") end
           ) do
      case NIF.gps_coord_days_to_instant(scale_str, d, f) do
        {:ok, instant} -> {:ok, instant}
        {:error, err} -> {:error, TimeModelError.from_nif_map(err)}
      end
    end
  end

  @doc "Extract split `GpsCoord.Days` from an instant."
  @spec days_from_instant(Sidereon.Passes.instant_input()) ::
          {:ok, Days.t()} | {:error, TimeModelError.t()}
  def days_from_instant(instant) do
    with {:ok, instant_term} <-
           Terms.gnss_instant(instant, fn _ -> TimeModelError.invalid("instant", "invalid instant") end) do
      case NIF.gps_coord_days_from_instant(instant_term) do
        {:ok, {s, whole_days, frac}} -> {:ok, %Days{scale: s, days: whole_days, fraction: frac}}
        {:error, err} -> {:error, TimeModelError.from_nif_map(err)}
      end
    end
  end

  @doc "Construct a split `ModifiedJulianDateSplit`."
  @spec mjd_split_new(atom() | String.t(), number(), number()) ::
          {:ok, ModifiedJulianDateSplit.t()} | {:error, TimeModelError.t()}
  def mjd_split_new(scale, mjd_whole, fraction) do
    with {:ok, scale_str} <- Terms.scale_label(scale, fn _ -> TimeModelError.invalid("scale", "unknown time scale") end),
         {:ok, w} <-
           Numbers.float_or_non_finite_atom(mjd_whole,
             on_error: fn _ -> TimeModelError.invalid("mjd_whole", "must be a number") end
           ),
         {:ok, f} <-
           Numbers.float_or_non_finite_atom(fraction,
             on_error: fn _ -> TimeModelError.invalid("fraction", "must be a number") end
           ) do
      case NIF.mjd_split_new(scale_str, w, f) do
        {:ok, {s, whole, frac}} -> {:ok, %ModifiedJulianDateSplit{scale: s, mjd_whole: whole, fraction: frac}}
        {:error, err} -> {:error, TimeModelError.from_nif_map(err)}
      end
    end
  end

  @doc "Recombine a `ModifiedJulianDateSplit` into a single `float()` MJD."
  @spec mjd_split_to_mjd(ModifiedJulianDateSplit.t()) :: {:ok, float()} | {:error, TimeModelError.t()}
  def mjd_split_to_mjd(mjd) do
    with {:ok, %ModifiedJulianDateSplit{scale: scale, mjd_whole: mjd_whole, fraction: fraction}} <-
           Terms.struct_of(mjd, ModifiedJulianDateSplit, fn _ ->
             TimeModelError.invalid("mjd", "expected GpsCoord.ModifiedJulianDateSplit")
           end),
         {:ok, scale_str} <- Terms.scale_label(scale, fn _ -> TimeModelError.invalid("scale", "unknown time scale") end),
         {:ok, w} <-
           Numbers.float_or_non_finite_atom(mjd_whole,
             on_error: fn _ -> TimeModelError.invalid("mjd_whole", "must be a number") end
           ),
         {:ok, f} <-
           Numbers.float_or_non_finite_atom(fraction,
             on_error: fn _ -> TimeModelError.invalid("fraction", "must be a number") end
           ) do
      case NIF.mjd_split_to_mjd(scale_str, w, f) do
        {:ok, val} -> {:ok, val}
        {:error, err} -> {:error, TimeModelError.from_nif_map(err)}
      end
    end
  end

  @doc "Convert a `ModifiedJulianDateSplit` into a scale-tagged split-JD instant."
  @spec mjd_split_to_instant(ModifiedJulianDateSplit.t()) ::
          {:ok, tuple()} | {:error, TimeModelError.t()}
  def mjd_split_to_instant(mjd) do
    with {:ok, %ModifiedJulianDateSplit{scale: scale, mjd_whole: mjd_whole, fraction: fraction}} <-
           Terms.struct_of(mjd, ModifiedJulianDateSplit, fn _ ->
             TimeModelError.invalid("mjd", "expected GpsCoord.ModifiedJulianDateSplit")
           end),
         {:ok, scale_str} <- Terms.scale_label(scale, fn _ -> TimeModelError.invalid("scale", "unknown time scale") end),
         {:ok, w} <-
           Numbers.float_or_non_finite_atom(mjd_whole,
             on_error: fn _ -> TimeModelError.invalid("mjd_whole", "must be a number") end
           ),
         {:ok, f} <-
           Numbers.float_or_non_finite_atom(fraction,
             on_error: fn _ -> TimeModelError.invalid("fraction", "must be a number") end
           ) do
      case NIF.mjd_split_to_instant(scale_str, w, f) do
        {:ok, instant} -> {:ok, instant}
        {:error, err} -> {:error, TimeModelError.from_nif_map(err)}
      end
    end
  end

  @doc "Extract a `ModifiedJulianDateSplit` from an instant."
  @spec mjd_split_from_instant(Sidereon.Passes.instant_input()) ::
          {:ok, ModifiedJulianDateSplit.t()} | {:error, TimeModelError.t()}
  def mjd_split_from_instant(instant) do
    with {:ok, instant_term} <-
           Terms.gnss_instant(instant, fn _ -> TimeModelError.invalid("instant", "invalid instant") end) do
      case NIF.mjd_split_from_instant(instant_term) do
        {:ok, {s, whole, frac}} -> {:ok, %ModifiedJulianDateSplit{scale: s, mjd_whole: whole, fraction: frac}}
        {:error, err} -> {:error, TimeModelError.from_nif_map(err)}
      end
    end
  end
end
