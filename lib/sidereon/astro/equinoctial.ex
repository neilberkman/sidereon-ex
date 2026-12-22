defmodule Sidereon.Astro.Equinoctial do
  @moduledoc """
  Equinoctial and modified equinoctial orbital element conversions.

  Every element, position and velocity component is the exact value of the
  conversion for the given inputs, rounded once to the nearest double, with both
  retrograde factors.

  Inputs outside the range that a function documents, and the inclination pole
  of the retrograde factor (`pi` for `:prograde`, `0` for `:retrograde`) within
  `1.0e-10` rad, are refused with an error.
  """

  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.OrbitalElements

  defmodule EquinoctialElements do
    @moduledoc """
    Equinoctial orbital elements.
    """
    @enforce_keys [:a, :h, :k, :p, :q, :lambda, :retrograde]
    defstruct [:a, :h, :k, :p, :q, :lambda, :retrograde]

    @type retrograde_factor :: :prograde | :retrograde
    @type t :: %__MODULE__{
            a: float(),
            h: float(),
            k: float(),
            p: float(),
            q: float(),
            lambda: float(),
            retrograde: retrograde_factor()
          }
  end

  defmodule ModifiedEquinoctialElements do
    @moduledoc """
    Modified equinoctial orbital elements.
    """
    @enforce_keys [:p, :f, :g, :h, :k, :l, :retrograde]
    defstruct [:p, :f, :g, :h, :k, :l, :retrograde]

    @type t :: %__MODULE__{
            p: float(),
            f: float(),
            g: float(),
            h: float(),
            k: float(),
            l: float(),
            retrograde: EquinoctialElements.retrograde_factor()
          }
  end

  @type vec3 :: {number(), number(), number()}
  @type retrograde_factor :: EquinoctialElements.retrograde_factor()
  @type error :: {:error, atom() | Sidereon.argument_error()}

  @doc """
  Classical elements to equinoctial elements.

  Input range: `p` in `[1.0e-9, 1.0e15]` km, semi-major axis of magnitude
  `[1.0e-21, 1.0e25]` km and of the sign that fits the eccentricity, eccentricity
  in `[0, 1.0e6]`, inclination in `[0, pi]`, angles up to `1.0e9` rad, and an
  open-orbit true anomaly as `Sidereon.Astro.Anomaly.true_to_eccentric/2`.
  Parabolic orbits are refused, and so are a circular orbit type with an
  eccentricity of `1.0e-10` or more and an inclination that does not fit the orbit
  type.
  """
  @spec coe2eq(OrbitalElements.t(), retrograde_factor()) ::
          {:ok, EquinoctialElements.t()} | error()
  def coe2eq(%OrbitalElements{} = coe, factor \\ :prograde),
    do: call_eq(:equinoctial_coe2eq, [classical_map(coe), factor_string(factor)])

  @doc """
  Equinoctial elements to classical elements.

  Input range: semi-major axis of magnitude `[1.0e-21, 1.0e25]` km, eccentricity
  up to `1.0e6` and not parabolic, and mean longitude up to `1.0e9` rad for an
  ellipse or `1.0e60` for a hyperbola.
  """
  @spec eq2coe(EquinoctialElements.t()) ::
          {:ok, OrbitalElements.t()} | error()
  def eq2coe(%EquinoctialElements{} = eq), do: call_classical(:equinoctial_eq2coe, [eq_map(eq)])

  @doc """
  Classical elements to modified equinoctial elements.

  Input range: `p` in `[1.0e-9, 1.0e15]` km, eccentricity in `[0, 1.0e6]`,
  inclination in `[0, pi]`, angles up to `1.0e9` rad, and for an eccentricity of
  one or more a true anomaly short of the asymptote. The semi-major axis is not
  read. A circular orbit type with an eccentricity of `1.0e-10` or more and an
  inclination that does not fit the orbit type are refused.
  """
  @spec coe2mee(OrbitalElements.t(), retrograde_factor()) ::
          {:ok, ModifiedEquinoctialElements.t()} | error()
  def coe2mee(%OrbitalElements{} = coe, factor \\ :prograde),
    do: call_mee(:equinoctial_coe2mee, [classical_map(coe), factor_string(factor)])

  @doc """
  Modified equinoctial elements to classical elements.

  Input range: `p` in `[1.0e-9, 1.0e15]` km, eccentricity up to `1.0e6`, true
  longitude up to `1.0e9` rad, short of the asymptote for an eccentricity of one or
  more. A parabolic orbit, whose semi-major axis is infinite, returns
  `{:error, {:invalid_argument, :equinoctial_mee2coe}}`.
  """
  @spec mee2coe(ModifiedEquinoctialElements.t()) ::
          {:ok, OrbitalElements.t()} | error()
  def mee2coe(%ModifiedEquinoctialElements{} = mee), do: call_classical(:equinoctial_mee2coe, [mee_map(mee)])

  @doc """
  Inertial Cartesian state to equinoctial elements.

  Input range: as `Sidereon.OrbitalElements.rv2coe/3`. Parabolic orbits
  are refused.
  """
  @spec rv2eq(vec3(), vec3(), number(), retrograde_factor()) ::
          {:ok, EquinoctialElements.t()} | error()
  def rv2eq(r, v, mu \\ OrbitalElements.mu_earth(), factor \\ :prograde) do
    call_eq(:equinoctial_rv2eq, [floats3(r), floats3(v), mu / 1.0, factor_string(factor)])
  end

  @doc """
  Equinoctial elements to an inertial Cartesian state.

  Input range: semi-major axis of magnitude `[1.0e-21, 1.0e25]` km, eccentricity
  up to `1.0e6` and not parabolic, and mean longitude up to `1.0e9` rad for an
  ellipse or `1.0e60` for a hyperbola, with `mu` in
  `[1.0e-9, 1.0e15]` km^3/s^2.
  """
  @spec eq2rv(EquinoctialElements.t(), number()) ::
          {:ok, %{position_km: vec3(), velocity_km_s: vec3()}} | error()
  def eq2rv(%EquinoctialElements{} = eq, mu \\ OrbitalElements.mu_earth()) do
    case NIF.equinoctial_eq2rv(eq_map(eq), mu / 1.0) do
      {:error, reason} -> {:error, reason}
      {r, v} -> {:ok, %{position_km: r, velocity_km_s: v}}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :equinoctial_eq2rv)
  end

  @doc """
  Inertial Cartesian state to modified equinoctial elements.

  Input range: as `Sidereon.OrbitalElements.rv2coe/3`.
  """
  @spec rv2mee(vec3(), vec3(), number(), retrograde_factor()) ::
          {:ok, ModifiedEquinoctialElements.t()} | error()
  def rv2mee(r, v, mu \\ OrbitalElements.mu_earth(), factor \\ :prograde) do
    call_mee(:equinoctial_rv2mee, [floats3(r), floats3(v), mu / 1.0, factor_string(factor)])
  end

  @doc """
  Modified equinoctial elements to an inertial Cartesian state.

  Input range: `p` in `[1.0e-9, 1.0e15]` km, eccentricity up to `1.0e6`, true
  longitude up to `1.0e9` rad, short of the asymptote for an eccentricity of one or
  more, with `mu` in `[1.0e-9, 1.0e15]` km^3/s^2. Parabolas within `1.0e-15` rad of
  the asymptote are refused too, where `1 + ecc * cos(nu)` is below `5.0e-31`.
  """
  @spec mee2rv(ModifiedEquinoctialElements.t(), number()) ::
          {:ok, %{position_km: vec3(), velocity_km_s: vec3()}} | error()
  def mee2rv(%ModifiedEquinoctialElements{} = mee, mu \\ OrbitalElements.mu_earth()) do
    case NIF.equinoctial_mee2rv(mee_map(mee), mu / 1.0) do
      {:error, reason} -> {:error, reason}
      {r, v} -> {:ok, %{position_km: r, velocity_km_s: v}}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :equinoctial_mee2rv)
  end

  @doc """
  Equinoctial elements to modified equinoctial elements.

  Input range: as `eq2coe/1`.
  """
  @spec eq2mee(EquinoctialElements.t()) ::
          {:ok, ModifiedEquinoctialElements.t()} | error()
  def eq2mee(%EquinoctialElements{} = eq), do: call_mee(:equinoctial_eq2mee, [eq_map(eq)])

  @doc """
  Modified equinoctial elements to equinoctial elements.

  Input range: as `mee2coe/1`. Parabolic orbits are refused.
  """
  @spec mee2eq(ModifiedEquinoctialElements.t()) ::
          {:ok, EquinoctialElements.t()} | error()
  def mee2eq(%ModifiedEquinoctialElements{} = mee), do: call_eq(:equinoctial_mee2eq, [mee_map(mee)])

  def coe2eq!(coe, factor \\ :prograde), do: bang(coe2eq(coe, factor))
  def eq2coe!(eq), do: bang(eq2coe(eq))
  def coe2mee!(coe, factor \\ :prograde), do: bang(coe2mee(coe, factor))
  def mee2coe!(mee), do: bang(mee2coe(mee))
  def rv2eq!(r, v, mu \\ OrbitalElements.mu_earth(), factor \\ :prograde), do: bang(rv2eq(r, v, mu, factor))
  def eq2rv!(eq, mu \\ OrbitalElements.mu_earth()), do: bang(eq2rv(eq, mu))
  def rv2mee!(r, v, mu \\ OrbitalElements.mu_earth(), factor \\ :prograde), do: bang(rv2mee(r, v, mu, factor))
  def mee2rv!(mee, mu \\ OrbitalElements.mu_earth()), do: bang(mee2rv(mee, mu))
  def eq2mee!(eq), do: bang(eq2mee(eq))
  def mee2eq!(mee), do: bang(mee2eq(mee))

  defp call_eq(fun, args), do: call(fun, args, &to_eq/1)
  defp call_mee(fun, args), do: call(fun, args, &to_mee/1)
  defp call_classical(fun, args), do: call(fun, args, &to_classical/1)

  # An element that is infinite or undefined has no BEAM float, and encoding it
  # fails the call.
  defp call(fun, args, mapper) do
    decode(apply(NIF, fun, args), mapper)
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, fun)
  end

  defp decode({:ok, fields}, mapper), do: {:ok, mapper.(fields)}
  defp decode({:error, reason}, _mapper), do: {:error, reason}

  defp to_eq(fields) do
    %EquinoctialElements{
      a: fields.a,
      h: fields.h,
      k: fields.k,
      p: fields.p,
      q: fields.q,
      lambda: fields.lambda,
      retrograde: retrograde_atom(fields.retrograde)
    }
  end

  defp to_mee(fields) do
    %ModifiedEquinoctialElements{
      p: fields.p,
      f: fields.f,
      g: fields.g,
      h: fields.h,
      k: fields.k,
      l: fields.l,
      retrograde: retrograde_atom(fields.retrograde)
    }
  end

  defp to_classical(fields) do
    %OrbitalElements{
      p: fields.p,
      a: fields.a,
      ecc: fields.ecc,
      incl: fields.incl,
      raan: fields.raan,
      argp: fields.argp,
      nu: fields.nu,
      arglat: fields.arglat,
      truelon: fields.truelon,
      lonper: fields.lonper,
      orbit_type: orbit_type_atom(fields.orbit_type)
    }
  end

  defp classical_map(%OrbitalElements{} = coe),
    do: coe |> Map.from_struct() |> Map.update!(:orbit_type, &Atom.to_string/1)

  defp eq_map(%EquinoctialElements{} = eq), do: eq |> Map.from_struct() |> Map.update!(:retrograde, &Atom.to_string/1)

  defp mee_map(%ModifiedEquinoctialElements{} = mee),
    do: mee |> Map.from_struct() |> Map.update!(:retrograde, &Atom.to_string/1)

  defp factor_string(factor) when factor in [:prograde, :retrograde], do: Atom.to_string(factor)
  defp floats3({x, y, z}), do: {x / 1.0, y / 1.0, z / 1.0}
  defp retrograde_atom("prograde"), do: :prograde
  defp retrograde_atom("retrograde"), do: :retrograde
  defp retrograde_atom(other), do: other
  defp orbit_type_atom("elliptic"), do: :elliptic
  defp orbit_type_atom("circular"), do: :circular
  defp orbit_type_atom("parabolic"), do: :parabolic
  defp orbit_type_atom("hyperbolic"), do: :hyperbolic
  defp orbit_type_atom("elliptical_inclined"), do: :elliptical_inclined
  defp orbit_type_atom("elliptical_equatorial"), do: :elliptical_equatorial
  defp orbit_type_atom("circular_inclined"), do: :circular_inclined
  defp orbit_type_atom("circular_equatorial"), do: :circular_equatorial
  defp orbit_type_atom(other), do: other
  defp bang({:ok, value}), do: value
  defp bang({:error, reason}), do: raise(ArgumentError, "equinoctial conversion failed: #{inspect(reason)}")
end
