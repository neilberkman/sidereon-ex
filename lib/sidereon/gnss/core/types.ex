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

  def parse_sat_id(<<letter::binary-size(1), rest::binary>>) do
    case Integer.parse(rest) do
      {prn, ""} when prn >= 0 and prn <= 255 -> {:ok, String.upcase(letter), prn}
      _ -> {:error, {:bad_sat_id, letter <> rest}}
    end
  end

  def parse_sat_id(other), do: {:error, {:bad_sat_id, other}}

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
