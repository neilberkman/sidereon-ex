defmodule Sidereon.ExactPass do
  @moduledoc """
  A satellite pass over a ground station retaining full-precision event instants.

  Interior acquisition of signal (`aos`), culmination (`culmination`), and loss
  of signal (`los`) events are split-Julian-date instants in TT
  (`{:julian_date, "TT", jd_whole, fraction}`), preserving the refined event
  instants without projecting onto integer microseconds. Window-clipped edge
  events (when the satellite is already above the mask at window open or stays
  above at window close) are held as exact UTC instants matching the window
  boundary.

  Pass these instants directly to `Sidereon.Passes.look_angle_at_instant/4`,
  `Sidereon.Passes.look_angle_arc_at_instants/4`, or
  `Sidereon.Constellation.look_angle_arcs_at_instants/4`, convert them to a
  UTC `Sidereon.GNSS.Time.RtklibEpoch` with
  `Sidereon.Passes.pass_instant_to_utc_epoch/1` for troposphere and ionosphere
  delay evaluation, or project the pass onto microsecond UTC timestamps with
  `to_utc_pass/1`.
  """

  alias Sidereon.Pass

  @type instant ::
          {:julian_date, String.t(), float(), float()}
          | {:nanos, String.t(), integer()}

  @derive {Inspect, except: [:__utc_pass__]}
  @enforce_keys [:aos, :los, :culmination, :max_elevation_deg]
  defstruct [:aos, :los, :culmination, :max_elevation_deg, :__utc_pass__]

  @type t :: %__MODULE__{
          aos: instant(),
          los: instant(),
          culmination: instant(),
          max_elevation_deg: float(),
          __utc_pass__: term()
        }

  @doc false
  @spec from_nif_tuple({instant(), instant(), instant(), float(), {integer(), integer(), integer()} | nil}) :: t()
  def from_nif_tuple({aos, los, culmination, max_elevation_deg, utc_proj}) do
    %__MODULE__{
      aos: aos,
      los: los,
      culmination: culmination,
      max_elevation_deg: max_elevation_deg,
      __utc_pass__: {aos, los, culmination, max_elevation_deg, utc_proj}
    }
  end

  @doc """
  Project this full-precision pass onto microsecond UTC timestamps, returning
  `{:ok, %Sidereon.Pass{}}`.

  Returns `{:error, :unconvertible_pass_instant}` if any event instant cannot
  be represented as a UTC microsecond timestamp, or
  `{:error, {:invalid_field, :pass, value}}` if `pass` is not an unmodified
  `%Sidereon.ExactPass{}` produced by the pass finder.
  """
  @spec to_utc_pass(t()) ::
          {:ok, Pass.t()} | {:error, :unconvertible_pass_instant | {:invalid_field, :pass, term()}}
  def to_utc_pass(%__MODULE__{
        aos: aos,
        los: los,
        culmination: culmination,
        max_elevation_deg: max_elevation_deg,
        __utc_pass__: {aos, los, culmination, max_elevation_deg, {aos_us, los_us, culm_us}}
      }) do
    {:ok,
     %Pass{
       rise: DateTime.from_unix!(aos_us, :microsecond),
       set: DateTime.from_unix!(los_us, :microsecond),
       max_elevation: max_elevation_deg,
       max_elevation_time: DateTime.from_unix!(culm_us, :microsecond),
       duration_seconds: (los_us - aos_us) / 1_000_000
     }}
  end

  def to_utc_pass(%__MODULE__{
        aos: aos,
        los: los,
        culmination: culmination,
        max_elevation_deg: max_elevation_deg,
        __utc_pass__: {aos, los, culmination, max_elevation_deg, nil}
      }) do
    {:error, :unconvertible_pass_instant}
  end

  def to_utc_pass(other), do: {:error, {:invalid_field, :pass, other}}
end
