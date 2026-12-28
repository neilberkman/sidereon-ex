defmodule Sidereon.FrameCatalog do
  @moduledoc """
  Epoch-aware terrestrial reference-frame transforms and published tectonic
  plate motion models (`ITRF2014-PMM` and `ITRF2020-PMM`).

  The built-in catalog contains published 14-parameter Helmert transforms for
  ITRF and ETRF realizations together with Altamimi et al. (2017) `ITRF2014-PMM`
  and Altamimi et al. (2023) `ITRF2020-PMM` rigid-plate rotation models.
  Positions are geocentric Cartesian metres, velocities are metres per year,
  and epochs are decimal years.
  """

  alias Sidereon.NIF
  alias Sidereon.Validation.{Numbers, Terms}

  @type maybe_non_finite :: number() | :infinity | :neg_infinity | :nan
  @type maybe_vec3 :: {maybe_non_finite(), maybe_non_finite(), maybe_non_finite()}

  defmodule TerrestrialFrame do
    @moduledoc """
    Supported terrestrial frame labels.
    """

    @typedoc "A terrestrial frame accepted by the catalog functions."
    @type t :: :itrf2020 | :itrf2014 | :itrf2008 | :etrf2020 | String.t()
  end

  defmodule HelmertParameters do
    @moduledoc """
    Helmert parameters in the published table units.
    """

    @enforce_keys [:translation_mm, :scale_ppb, :rotation_mas]
    defstruct [:translation_mm, :scale_ppb, :rotation_mas]

    @type t :: %__MODULE__{
            translation_mm: Sidereon.vec3(),
            scale_ppb: float(),
            rotation_mas: Sidereon.vec3()
          }
  end

  defmodule HelmertRates do
    @moduledoc """
    Helmert parameter rates in the published table units.
    """

    @enforce_keys [:translation_mm_per_year, :scale_ppb_per_year, :rotation_mas_per_year]
    defstruct [:translation_mm_per_year, :scale_ppb_per_year, :rotation_mas_per_year]

    @type t :: %__MODULE__{
            translation_mm_per_year: Sidereon.vec3(),
            scale_ppb_per_year: float(),
            rotation_mas_per_year: Sidereon.vec3()
          }
  end

  defmodule HelmertTransform do
    @moduledoc """
    One published Helmert transform catalog entry.
    """

    @enforce_keys [:from, :to, :reference_epoch_year, :parameters, :rates, :provenance]
    defstruct [:from, :to, :reference_epoch_year, :parameters, :rates, :provenance]

    @type t :: %__MODULE__{
            from: atom(),
            to: atom(),
            reference_epoch_year: float(),
            parameters: HelmertParameters.t(),
            rates: HelmertRates.t(),
            provenance: String.t()
          }
  end

  defmodule TerrestrialState do
    @moduledoc """
    Transformed terrestrial position and optional station velocity.
    """

    @enforce_keys [:position_m]
    defstruct [:position_m, :velocity_m_per_year]

    @type t :: %__MODULE__{
            position_m: Sidereon.vec3(),
            velocity_m_per_year: Sidereon.vec3() | nil
          }
  end

  defmodule TectonicPlate do
    @moduledoc """
    Named tectonic plates covered by the published ITRF plate motion models.
    """

    alias Sidereon.NIF

    @plates [
      :amuria,
      :antarctica,
      :arabia,
      :australia,
      :caribbean,
      :eurasia,
      :india,
      :nazca,
      :north_america,
      :nubia,
      :pacific,
      :south_america,
      :somalia
    ]

    @type t ::
            :amuria
            | :antarctica
            | :arabia
            | :australia
            | :caribbean
            | :eurasia
            | :india
            | :nazca
            | :north_america
            | :nubia
            | :pacific
            | :south_america
            | :somalia

    @doc "Return all 13 tectonic plate atoms."
    @spec all() :: [t()]
    def all, do: @plates

    @doc ~s{Four-letter ITRF / PROJ plate code (for example `"EURA"` or `"NOAM"`).}
    @spec code(t() | String.t()) :: String.t()
    def code(plate) do
      case NIF.frame_catalog_plate_code(plate) do
        {:ok, code} -> code
        {:error, reason} -> raise ArgumentError, inspect(reason)
      end
    end

    @doc "English name of the tectonic plate."
    @spec name(t() | String.t()) :: String.t()
    def name(plate) do
      case NIF.frame_catalog_plate_name(plate) do
        {:ok, name} -> name
        {:error, reason} -> raise ArgumentError, inspect(reason)
      end
    end

    @doc "Look up a tectonic plate by its four-letter ITRF code or English name, or `nil`."
    @spec from_name(String.t()) :: t() | nil
    def from_name(name) when is_binary(name), do: NIF.frame_catalog_plate_from_name(name)
    def from_name(_other), do: nil
  end

  defmodule OriginRateBias do
    @moduledoc """
    Published 3D origin-rate bias (translation rate) accompanying a plate
    motion model.
    """

    @enforce_keys [
      :translation_mm_per_year,
      :translation_sigma_mm_per_year,
      :translation_m_per_year,
      :provenance
    ]
    defstruct [
      :translation_mm_per_year,
      :translation_sigma_mm_per_year,
      :translation_m_per_year,
      :provenance
    ]

    @type t :: %__MODULE__{
            translation_mm_per_year: Sidereon.vec3(),
            translation_sigma_mm_per_year: Sidereon.vec3(),
            translation_m_per_year: Sidereon.vec3(),
            provenance: String.t()
          }
  end

  defmodule PlateRotationPole do
    @moduledoc """
    Published Euler rotation pole for one tectonic plate.
    """

    alias Sidereon.FrameCatalog.{HelmertRates, PlateMotionModel, TectonicPlate}

    @enforce_keys [
      :plate,
      :model,
      :site_count,
      :omega_mas_per_year,
      :omega_sigma_mas_per_year,
      :omega_rad_per_year,
      :angular_rate_deg_per_myr,
      :angular_rate_sigma_deg_per_myr,
      :residual_wrms_en_mm_per_year,
      :helmert_rates,
      :provenance
    ]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            plate: TectonicPlate.t(),
            model: PlateMotionModel.t(),
            site_count: non_neg_integer(),
            omega_mas_per_year: Sidereon.vec3(),
            omega_sigma_mas_per_year: Sidereon.vec3(),
            omega_rad_per_year: Sidereon.vec3(),
            angular_rate_deg_per_myr: float(),
            angular_rate_sigma_deg_per_myr: float(),
            residual_wrms_en_mm_per_year: {float(), float()},
            helmert_rates: HelmertRates.t(),
            provenance: String.t()
          }
  end

  defmodule PlateMotionModel do
    @moduledoc """
    Published tectonic plate motion models (`:itrf2014_pmm`, `:itrf2020_pmm`,
    `:itrf2020_pmm_rotation_only`).
    """

    alias Sidereon.FrameCatalog
    alias Sidereon.FrameCatalog.{OriginRateBias, PlateRotationPole, TectonicPlate}
    alias Sidereon.NIF

    @type t :: :itrf2014_pmm | :itrf2020_pmm | :itrf2020_pmm_rotation_only

    @doc "Terrestrial reference frame realization in which this plate model is defined."
    @spec reference_frame(t()) :: :itrf2014 | :itrf2020
    def reference_frame(model) do
      case NIF.frame_catalog_plate_model_reference_frame(model) do
        {:ok, "ITRF2014"} -> :itrf2014
        {:ok, "ITRF2020"} -> :itrf2020
        {:error, reason} -> raise ArgumentError, inspect(reason)
      end
    end

    @doc "Return all published plate rotation poles belonging to this model."
    @spec poles(t()) :: [PlateRotationPole.t()]
    def poles(model), do: FrameCatalog.plate_motion_poles(model)

    @doc "Look up the published rotation pole for `plate` in this model."
    @spec pole(t(), TectonicPlate.t() | String.t()) :: PlateRotationPole.t() | nil
    def pole(model, plate), do: FrameCatalog.plate_rotation_pole(plate, model)

    @doc "Return the published origin-rate bias accompanying this model, or `nil`."
    @spec origin_rate_bias(t()) :: OriginRateBias.t() | nil
    def origin_rate_bias(model), do: FrameCatalog.plate_motion_origin_rate_bias(model)

    @doc "Published paper citation and table number(s) for this model."
    @spec provenance(t()) :: String.t()
    def provenance(model) do
      case NIF.frame_catalog_plate_model_provenance(model) do
        {:ok, text} -> text
        {:error, reason} -> raise ArgumentError, inspect(reason)
      end
    end
  end

  defmodule TerrestrialDisplacementM do
    @moduledoc """
    Cartesian displacement between two epochs in a terrestrial frame, in metres.
    """

    @enforce_keys [:dx_m, :dy_m, :dz_m]
    defstruct [:dx_m, :dy_m, :dz_m]

    @type t :: %__MODULE__{dx_m: float(), dy_m: float(), dz_m: float()}

    @doc "Return `{dx_m, dy_m, dz_m}`."
    @spec as_tuple(t()) :: Sidereon.vec3()
    def as_tuple(%__MODULE__{dx_m: dx, dy_m: dy, dz_m: dz}), do: {dx, dy, dz}
  end

  defmodule PlateVelocityEnu do
    @moduledoc """
    Local WGS84 geodetic East-North-Up velocity predicted by a plate motion
    model, in metres per year.
    """

    @enforce_keys [:east_m_per_year, :north_m_per_year, :up_m_per_year]
    defstruct [:east_m_per_year, :north_m_per_year, :up_m_per_year]

    @type t :: %__MODULE__{
            east_m_per_year: float(),
            north_m_per_year: float(),
            up_m_per_year: float()
          }

    @doc "Return `{east_m_per_year, north_m_per_year, up_m_per_year}`."
    @spec as_tuple(t()) :: Sidereon.vec3()
    def as_tuple(%__MODULE__{east_m_per_year: e, north_m_per_year: n, up_m_per_year: u}), do: {e, n, u}
  end

  @typedoc "Frame catalog error detail."
  @type error_reason :: :invalid_frame | map()

  # --- Existing Helmert catalog API ----------------------------------------

  @doc "Return all built-in Helmert catalog entries."
  @spec catalog() :: [HelmertTransform.t()]
  def catalog do
    NIF.frame_catalog()
    |> Enum.map(&transform_from_fields/1)
  end

  @doc "Return the direct published catalog entry for `from` to `to`."
  @spec catalog_entry(TerrestrialFrame.t(), TerrestrialFrame.t()) ::
          {:ok, HelmertTransform.t()} | {:error, error_reason()}
  def catalog_entry(from, to) do
    case NIF.frame_catalog_entry(frame(from), frame(to)) do
      {:ok, transform} -> {:ok, transform_from_fields(transform)}
      {:error, reason} -> {:error, error(reason)}
    end
  end

  @doc "The Helmert parameters from `from` to `to` at a decimal year, with their rates applied."
  @spec parameters_at(TerrestrialFrame.t(), TerrestrialFrame.t(), number()) ::
          {:ok, HelmertParameters.t()} | {:error, error_reason()}
  def parameters_at(from, to, epoch_year) do
    with {:ok, from} <- validate_frame_label(from),
         {:ok, to} <- validate_frame_label(to),
         {:ok, epoch_year} <- Numbers.finite_float(epoch_year, on_error: fn _ -> {:invalid_input, :epoch_year} end) do
      case NIF.frame_catalog_parameters_at(from, to, epoch_year) do
        {:ok, parameters} -> {:ok, struct!(HelmertParameters, parameters)}
        {:error, reason} -> {:error, error(reason)}
      end
    end
  end

  @doc "Propagate a station position from one decimal-year epoch to another."
  @spec propagate_position(Sidereon.vec3(), Sidereon.vec3(), number(), number()) ::
          {:ok, Sidereon.vec3()} | {:error, error_reason()}
  def propagate_position(position_m, velocity_m_per_year, from_epoch_year, to_epoch_year) do
    case NIF.frame_catalog_propagate_position(
           vec3(position_m),
           vec3(velocity_m_per_year),
           from_epoch_year / 1.0,
           to_epoch_year / 1.0
         ) do
      {:ok, position} -> {:ok, position}
      {:error, reason} -> {:error, error(reason)}
    end
  end

  @doc "Transform a Cartesian station position and optional velocity between frames."
  @spec transform(Sidereon.vec3(), Sidereon.vec3() | nil, TerrestrialFrame.t(), TerrestrialFrame.t(), number()) ::
          {:ok, TerrestrialState.t()} | {:error, error_reason()}
  def transform(position_m, velocity_m_per_year, from, to, epoch_year) do
    case NIF.frame_catalog_transform(
           vec3(position_m),
           optional_vec3(velocity_m_per_year),
           frame(from),
           frame(to),
           epoch_year / 1.0
         ) do
      {:ok, state} -> {:ok, state_from_fields(state)}
      {:error, reason} -> {:error, error(reason)}
    end
  end

  @doc "Propagate a station to `transform_epoch_year`, then transform it between frames."
  @spec transform_from_epoch(
          Sidereon.vec3(),
          Sidereon.vec3(),
          number(),
          TerrestrialFrame.t(),
          TerrestrialFrame.t(),
          number()
        ) :: {:ok, TerrestrialState.t()} | {:error, error_reason()}
  def transform_from_epoch(position_m, velocity_m_per_year, position_epoch_year, from, to, transform_epoch_year) do
    case NIF.frame_catalog_transform_from_epoch(
           vec3(position_m),
           vec3(velocity_m_per_year),
           position_epoch_year / 1.0,
           frame(from),
           frame(to),
           transform_epoch_year / 1.0
         ) do
      {:ok, state} -> {:ok, state_from_fields(state)}
      {:error, reason} -> {:error, error(reason)}
    end
  end

  # --- New 4.7 Plate Motion API --------------------------------------------

  @doc "Return all 11 published `ITRF2014-PMM` plate rotation poles."
  @spec itrf2014_pmm_poles() :: [PlateRotationPole.t()]
  def itrf2014_pmm_poles, do: plate_motion_poles(:itrf2014_pmm)

  @doc "Return all 13 published `ITRF2020-PMM` plate rotation poles."
  @spec itrf2020_pmm_poles() :: [PlateRotationPole.t()]
  def itrf2020_pmm_poles, do: plate_motion_poles(:itrf2020_pmm)

  @doc "Return the published `ITRF2020-PMM` origin-rate bias (Altamimi et al. 2023, Table 2)."
  @spec itrf2020_pmm_origin_rate_bias() :: OriginRateBias.t()
  def itrf2020_pmm_origin_rate_bias, do: plate_motion_origin_rate_bias(:itrf2020_pmm)

  @doc "Return all published plate rotation poles belonging to `model`."
  @spec plate_motion_poles(PlateMotionModel.t()) :: [PlateRotationPole.t()]
  def plate_motion_poles(model) do
    case NIF.frame_catalog_plate_motion_poles(model) do
      {:ok, poles} -> Enum.map(poles, &pole_from_fields/1)
      {:error, reason} -> raise ArgumentError, inspect(error(reason))
    end
  end

  @doc "Look up the published rotation pole for `plate` in `model`, or `nil` if absent."
  @spec plate_rotation_pole(TectonicPlate.t() | String.t(), PlateMotionModel.t()) :: PlateRotationPole.t() | nil
  def plate_rotation_pole(plate, model) do
    case NIF.frame_catalog_plate_rotation_pole(plate, model) do
      {:ok, nil} -> nil
      {:ok, pole} -> pole_from_fields(pole)
      {:error, reason} -> raise ArgumentError, inspect(error(reason))
    end
  end

  @doc "Return the published origin-rate bias accompanying `model`, or `nil`."
  @spec plate_motion_origin_rate_bias(PlateMotionModel.t()) :: OriginRateBias.t() | nil
  def plate_motion_origin_rate_bias(model) do
    case NIF.frame_catalog_plate_motion_origin_rate_bias(model) do
      {:ok, nil} -> nil
      {:ok, orb} -> struct!(OriginRateBias, orb)
      {:error, reason} -> raise ArgumentError, inspect(error(reason))
    end
  end

  @doc "Compute the 3D Cartesian plate velocity `v = omega x r + T_dot` in metres per year."
  @spec plate_velocity(maybe_vec3(), TectonicPlate.t() | String.t(), PlateMotionModel.t()) ::
          {:ok, Sidereon.vec3()} | {:error, error_reason()}
  def plate_velocity(position_m, plate, model) do
    with {:ok, pos} <- encode_maybe_vec3(position_m) do
      case NIF.frame_catalog_plate_velocity(pos, plate, model) do
        {:ok, velocity} -> {:ok, velocity}
        {:error, reason} -> {:error, error(reason)}
      end
    end
  end

  @doc "Compute the local WGS84 geodetic East-North-Up velocity predicted by `model`, in metres per year."
  @spec plate_velocity_enu(maybe_vec3(), TectonicPlate.t() | String.t(), PlateMotionModel.t()) ::
          {:ok, PlateVelocityEnu.t()} | {:error, error_reason()}
  def plate_velocity_enu(position_m, plate, model) do
    with {:ok, pos} <- encode_maybe_vec3(position_m) do
      case NIF.frame_catalog_plate_velocity_enu(pos, plate, model) do
        {:ok, enu} -> {:ok, struct!(PlateVelocityEnu, enu)}
        {:error, reason} -> {:error, error(reason)}
      end
    end
  end

  @doc "Compute the 3D Cartesian tectonic displacement from `from_epoch_year` to `to_epoch_year`, in metres."
  @spec plate_displacement(
          maybe_vec3(),
          TectonicPlate.t() | String.t(),
          PlateMotionModel.t(),
          maybe_non_finite(),
          maybe_non_finite()
        ) :: {:ok, TerrestrialDisplacementM.t()} | {:error, error_reason()}
  def plate_displacement(position_m, plate, model, from_epoch_year, to_epoch_year) do
    with {:ok, pos} <- encode_maybe_vec3(position_m),
         {:ok, from_ep} <- encode_maybe_num(from_epoch_year, "epoch_year"),
         {:ok, to_ep} <- encode_maybe_num(to_epoch_year, "epoch_year") do
      case NIF.frame_catalog_plate_displacement(pos, plate, model, from_ep, to_ep) do
        {:ok, disp} -> {:ok, struct!(TerrestrialDisplacementM, disp)}
        {:error, reason} -> {:error, error(reason)}
      end
    end
  end

  @doc "Move Earth-fixed Cartesian coordinates between epochs within `model`'s reference frame."
  @spec propagate_position_on_plate(
          maybe_vec3(),
          TectonicPlate.t() | String.t(),
          PlateMotionModel.t(),
          maybe_non_finite(),
          maybe_non_finite()
        ) :: {:ok, Sidereon.vec3()} | {:error, error_reason()}
  def propagate_position_on_plate(position_m, plate, model, from_epoch_year, to_epoch_year) do
    with {:ok, pos} <- encode_maybe_vec3(position_m),
         {:ok, from_ep} <- encode_maybe_num(from_epoch_year, "epoch_year"),
         {:ok, to_ep} <- encode_maybe_num(to_epoch_year, "epoch_year") do
      case NIF.frame_catalog_propagate_position_on_plate(pos, plate, model, from_ep, to_ep) do
        {:ok, out_pos} -> {:ok, out_pos}
        {:error, reason} -> {:error, error(reason)}
      end
    end
  end

  @doc """
  Transform a Cartesian coordinate from `(from, source_epoch_year)` to
  `(to, target_epoch_year)` using a named tectonic plate and plate motion model,
  composing with the published 14-parameter Helmert transforms.
  """
  @spec transform_between_epochs(
          maybe_vec3(),
          TerrestrialFrame.t(),
          maybe_non_finite(),
          TerrestrialFrame.t(),
          maybe_non_finite(),
          TectonicPlate.t() | String.t(),
          PlateMotionModel.t()
        ) :: {:ok, TerrestrialState.t()} | {:error, error_reason()}
  def transform_between_epochs(position_m, from, source_epoch_year, to, target_epoch_year, plate, model) do
    with {:ok, from_label} <- validate_frame_label(from),
         {:ok, to_label} <- validate_frame_label(to),
         {:ok, pos} <- encode_maybe_vec3(position_m),
         {:ok, src_ep} <- encode_maybe_num(source_epoch_year, "epoch_year"),
         {:ok, dst_ep} <- encode_maybe_num(target_epoch_year, "epoch_year") do
      case NIF.frame_catalog_transform_between_epochs(
             pos,
             from_label,
             src_ep,
             to_label,
             dst_ep,
             plate,
             model
           ) do
        {:ok, state} -> {:ok, state_from_fields(state)}
        {:error, reason} -> {:error, error(reason)}
      end
    end
  end

  defp transform_from_fields(value) do
    %HelmertTransform{
      from: frame_atom(value.from_frame),
      to: frame_atom(value.to_frame),
      reference_epoch_year: value.reference_epoch_year,
      parameters: parameters_from_fields(value.parameters),
      rates: rates_from_fields(value.rates),
      provenance: value.provenance
    }
  end

  defp parameters_from_fields(value) do
    %HelmertParameters{
      translation_mm: value.translation_mm,
      scale_ppb: value.scale_ppb,
      rotation_mas: value.rotation_mas
    }
  end

  defp rates_from_fields(value) do
    %HelmertRates{
      translation_mm_per_year: value.translation_mm_per_year,
      scale_ppb_per_year: value.scale_ppb_per_year,
      rotation_mas_per_year: value.rotation_mas_per_year
    }
  end

  defp pole_from_fields(value) do
    struct!(PlateRotationPole, %{value | helmert_rates: rates_from_fields(value.helmert_rates)})
  end

  defp state_from_fields(value) do
    %TerrestrialState{
      position_m: value.position_m,
      velocity_m_per_year: value.velocity_m_per_year
    }
  end

  defp frame(:itrf2020), do: "ITRF2020"
  defp frame(:itrf2014), do: "ITRF2014"
  defp frame(:itrf2008), do: "ITRF2008"
  defp frame(:etrf2020), do: "ETRF2020"
  defp frame(value) when is_binary(value), do: value
  defp frame(other), do: inspect(other)

  defp frame_atom("ITRF2020"), do: :itrf2020
  defp frame_atom("ITRF2014"), do: :itrf2014
  defp frame_atom("ITRF2008"), do: :itrf2008
  defp frame_atom("ETRF2020"), do: :etrf2020

  defp error(reason) when is_atom(reason), do: reason

  defp error(%{} = reason) do
    Map.update!(reason, :kind, &String.to_atom/1)
  end

  defp vec3({x, y, z}), do: {x / 1.0, y / 1.0, z / 1.0}
  defp optional_vec3(nil), do: nil
  defp optional_vec3(value), do: vec3(value)

  defp encode_maybe_vec3({x, y, z}) do
    with {:ok, xf} <- encode_maybe_num(x, "x_m"),
         {:ok, yf} <- encode_maybe_num(y, "y_m"),
         {:ok, zf} <- encode_maybe_num(z, "z_m") do
      {:ok, {xf, yf, zf}}
    end
  end

  defp encode_maybe_vec3(_other), do: {:error, invalid_input_error("position", "expected 3-tuple of numbers")}

  defp encode_maybe_num(value, field) do
    Numbers.float_or_non_finite_atom(value,
      on_error: fn _ -> invalid_input_error(field, "must be a finite number") end
    )
  end

  defp validate_frame_label(value) do
    Terms.code_label(value, fn _ -> :invalid_frame end)
  end

  defp invalid_input_error(field, reason) do
    %{
      kind: :invalid_input,
      field: field,
      reason: reason,
      from_frame: nil,
      to_frame: nil,
      epoch_year: nil
    }
  end
end
