defmodule Sidereon.Iau2006Rotation do
  @moduledoc """
  IAU 2006 Earth orientation with separate celestial (GCRS to CIRS) and
  terrestrial (CIRS to ITRS) rotations.
  """

  alias Sidereon.EOP
  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError
  alias Sidereon.Iers2010EarthOrientationProvider.Iers2010EopSample
  alias Sidereon.NIF
  alias Sidereon.Validation.Numbers

  @derive {Inspect, except: [:handle]}
  @enforce_keys [:handle]
  defstruct [:handle]

  @opaque t :: %__MODULE__{handle: reference()}
  @type split_jd :: {number(), number()}
  @type polar_motion_rad :: {number(), number()}
  @type vector :: {number(), number(), number()}

  @doc """
  Evaluate IAU 2006 orientation from two-part TT and UT1 Julian dates and polar
  motion `{xp_rad, yp_rad}` in radians.
  """
  @spec new(split_jd(), split_jd(), polar_motion_rad()) :: {:ok, t()} | {:error, FrameTransformError.t()}
  def new({tt1, tt2}, {ut1_1, ut1_2}, {xp_rad, yp_rad}) do
    case NIF.iau2006_rotation_new({tt1 / 1.0, tt2 / 1.0}, {ut1_1 / 1.0, ut1_2 / 1.0}, {xp_rad / 1.0, yp_rad / 1.0}) do
      {:ok, handle} -> {:ok, %__MODULE__{handle: handle}}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  @doc """
  Evaluate IAU 2006 orientation from a two-part UTC Julian date on or after
  1960-01-01 and bracketing daily IERS samples.
  """
  @spec from_utc(split_jd(), Iers2010EopSample.t(), Iers2010EopSample.t()) ::
          {:ok, t()} | {:error, FrameTransformError.t()}
  def from_utc({utc1, utc2}, %Iers2010EopSample{} = before, %Iers2010EopSample{} = after_sample) do
    case NIF.iau2006_rotation_from_utc({utc1 / 1.0, utc2 / 1.0}, before, after_sample) do
      {:ok, handle} -> {:ok, %__MODULE__{handle: handle}}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  @doc """
  Evaluate `from_utc/3` using a caller-supplied post-1972 leap-second table
  (`[Sidereon.EOP.LeapSecondEntry.t()]` or `Sidereon.EOP.LeapSecondFile.t()`).
  """
  @spec from_utc_with_leap_seconds(
          split_jd(),
          Iers2010EopSample.t(),
          Iers2010EopSample.t(),
          [EOP.LeapSecondEntry.t()] | EOP.LeapSecondFile.t()
        ) :: {:ok, t()} | {:error, FrameTransformError.t() | EOP.EopFileError.t()}
  def from_utc_with_leap_seconds(utc_jd, before, after_sample, leap_seconds) do
    with {:ok, utc_pair} <- validate_split_jd(utc_jd),
         {:ok, before} <- EOP.validate_iers2010_sample(before),
         {:ok, after_sample} <- EOP.validate_iers2010_sample(after_sample),
         {:ok, leap_terms} <- EOP.encode_leap_entries(leap_seconds) do
      case NIF.iau2006_rotation_from_utc_with_leap_seconds(utc_pair, before, after_sample, leap_terms) do
        {:ok, handle} -> {:ok, %__MODULE__{handle: handle}}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @doc """
  Interpolate `{ut1_minus_utc_s, {xp_rad, yp_rad}}` between two daily EOP rows
  at a two-part UTC quasi-Julian date.
  """
  @spec interpolate_eop_utc(split_jd(), Iers2010EopSample.t(), Iers2010EopSample.t()) ::
          {:ok, {float(), {float(), float()}}} | {:error, FrameTransformError.t()}
  def interpolate_eop_utc(utc_jd, before, after_sample) do
    with {:ok, utc_pair} <- validate_split_jd(utc_jd),
         {:ok, before} <- EOP.validate_iers2010_sample(before),
         {:ok, after_sample} <- EOP.validate_iers2010_sample(after_sample) do
      case NIF.iau2006_rotation_interpolate_eop_utc(utc_pair, before, after_sample) do
        {:ok, result} -> {:ok, result}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @doc """
  Interpolate `{ut1_minus_utc_s, {xp_rad, yp_rad}}` between two daily EOP rows
  using a caller-supplied post-1972 leap-second table.
  """
  @spec interpolate_eop_utc_with_leap_seconds(
          split_jd(),
          Iers2010EopSample.t(),
          Iers2010EopSample.t(),
          [EOP.LeapSecondEntry.t()] | EOP.LeapSecondFile.t()
        ) :: {:ok, {float(), {float(), float()}}} | {:error, FrameTransformError.t() | EOP.EopFileError.t()}
  def interpolate_eop_utc_with_leap_seconds(utc_jd, before, after_sample, leap_seconds) do
    with {:ok, utc_pair} <- validate_split_jd(utc_jd),
         {:ok, before} <- EOP.validate_iers2010_sample(before),
         {:ok, after_sample} <- EOP.validate_iers2010_sample(after_sample),
         {:ok, leap_terms} <- EOP.encode_leap_entries(leap_seconds) do
      case NIF.iau2006_rotation_interpolate_eop_utc_with_leap_seconds(utc_pair, before, after_sample, leap_terms) do
        {:ok, result} -> {:ok, result}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  defp validate_split_jd(pair) do
    Numbers.finite_pair(pair,
      on_error: fn _ ->
        %FrameTransformError{
          kind: :invalid_input,
          detail: %{field: "utc_jd", reason: "must be a finite split Julian date tuple"},
          message: "invalid frame transform input utc_jd: must be a finite split Julian date tuple"
        }
      end
    )
  end

  @doc """
  Return the row-major 3x3 GCRS-to-CIRS rotation matrix.
  """
  @spec gcrs_to_cirs_matrix(t()) :: [{float(), float(), float()}]
  def gcrs_to_cirs_matrix(%__MODULE__{handle: handle}), do: NIF.iau2006_rotation_gcrs_to_cirs_matrix(handle)

  @doc """
  Return the row-major 3x3 CIRS-to-ITRS rotation matrix.
  """
  @spec cirs_to_itrs_matrix(t()) :: [{float(), float(), float()}]
  def cirs_to_itrs_matrix(%__MODULE__{handle: handle}), do: NIF.iau2006_rotation_cirs_to_itrs_matrix(handle)

  @doc """
  Rotate a geocentric vector from GCRS to ITRS, preserving its units.

  Raises `ArgumentError` when a component of the result is outside the range of a
  double.
  """
  @spec to_itrs(t(), vector()) :: {float(), float(), float()}
  def to_itrs(%__MODULE__{handle: handle}, {x, y, z}),
    do: NIF.iau2006_rotation_to_itrs(handle, {x / 1.0, y / 1.0, z / 1.0})

  @doc """
  Rotate a geocentric vector from ITRS to GCRS, preserving its units.

  Raises `ArgumentError` when a component of the result is outside the range of a
  double.
  """
  @spec to_gcrs(t(), vector()) :: {float(), float(), float()}
  def to_gcrs(%__MODULE__{handle: handle}, {x, y, z}),
    do: NIF.iau2006_rotation_to_gcrs(handle, {x / 1.0, y / 1.0, z / 1.0})
end
