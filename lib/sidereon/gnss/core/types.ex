defmodule Sidereon.GNSS.Core.Types do
  @moduledoc false

  @type ecef :: {float(), float(), float()}
  @type ecef_input ::
          {number(), number(), number()} | %{x_m: number(), y_m: number(), z_m: number()}

  def normalize_ecef(value, error_tag \\ :invalid_receiver)

  def normalize_ecef({x, y, z}, _error_tag) when is_number(x) and is_number(y) and is_number(z),
    do: {:ok, {x * 1.0, y * 1.0, z * 1.0}}

  def normalize_ecef(%{x_m: x, y_m: y, z_m: z}, _error_tag) when is_number(x) and is_number(y) and is_number(z),
    do: {:ok, {x * 1.0, y * 1.0, z * 1.0}}

  def normalize_ecef(_value, error_tag), do: {:error, error_tag}

  def parse_sat_id(<<c, rest::binary>> = sat_id) when c < 128 do
    case Integer.parse(rest) do
      {prn, ""} when prn >= 0 and prn <= 255 -> {:ok, String.upcase(<<c>>), prn}
      _ -> {:error, {:bad_sat_id, sat_id}}
    end
  end

  def parse_sat_id(other), do: {:error, {:bad_sat_id, other}}

  @doc """
  The system letter and the PRN of a satellite, stated as an id such as `"G01"` or as
  `{system, prn}`. A system without a letter goes on as it was stated.
  """
  def satellite_terms(<<letter::binary-size(1), _rest::binary>> = id) do
    with {:ok, _letter, prn} <- parse_sat_id(id), do: {:ok, {letter, prn}}
  end

  def satellite_terms({system, prn} = id) do
    if is_integer(prn) and prn in 0..255 and (is_binary(system) or (is_atom(system) and system != nil)),
      do: {:ok, {system_letter(system), prn}},
      else: {:error, {:bad_sat_id, id}}
  end

  def satellite_terms(other), do: {:error, {:bad_sat_id, other}}

  @doc "As `satellite_terms/1`, for each satellite of a list."
  def satellites_terms([]), do: {:ok, []}

  def satellites_terms([id | rest]) do
    with {:ok, terms} <- satellite_terms(id), {:ok, others} <- satellites_terms(rest), do: {:ok, [terms | others]}
  end

  def satellites_terms(other), do: {:error, {:bad_sat_id, other}}

  @doc "The letter of a system, or the name of one that has none."
  def system_letter(:bds), do: system_letter(:beidou)

  def system_letter(system) when is_atom(system) do
    case Sidereon.GNSS.System.letter(system) do
      {:ok, letter} -> letter
      _ -> Atom.to_string(system)
    end
  end

  def system_letter(system) when is_binary(system), do: system

  @core_systems ~w(G R E C J I S)

  # Match `sidereon_core::GnssSatelliteId::from_str`: trimmed outer whitespace,
  # uppercase GNSS system letter, trimmed 1-2 ASCII digit PRN in 1..99 (e.g.
  # "G01", "G1", "G 1").
  def parse_core_sat_id(token) when is_binary(token) do
    trimmed = String.trim(token)

    case trimmed do
      <<letter::binary-size(1), rest::binary>> when letter in @core_systems ->
        prn_str = String.trim(rest)

        if byte_size(prn_str) in 1..2 and ascii_digits?(prn_str) do
          prn = String.to_integer(prn_str)
          if prn in 1..99, do: {:ok, letter, prn}, else: :error
        else
          :error
        end

      _ ->
        :error
    end
  end

  def parse_core_sat_id(_token), do: :error

  defp ascii_digits?(<<c, rest::binary>>) when c in ?0..?9, do: ascii_digits?(rest)
  defp ascii_digits?(<<>>), do: true
  defp ascii_digits?(_), do: false

  def system_allowed?(_sat_id, nil), do: true
  def system_allowed?(<<letter::binary-size(1), _rest::binary>>, systems), do: letter in systems
  def system_allowed?(_sat_id, _systems), do: false
end
