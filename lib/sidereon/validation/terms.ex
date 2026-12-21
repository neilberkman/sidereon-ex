defmodule Sidereon.Validation.Terms do
  @moduledoc false

  alias Sidereon.UtcDateTime
  alias Sidereon.Validation.Numbers

  @doc "Require `value` to be in `allowed`."
  @spec member(term(), [term()], (term() -> term())) :: {:ok, term()} | {:error, term()}
  def member(value, allowed, on_error) do
    if value in allowed do
      {:ok, value}
    else
      {:error, on_error.(value)}
    end
  end

  @doc "Require `value` to be a struct of `expected` (or one of a list of modules)."
  @spec struct_of(term(), module() | [module()], (term() -> term())) :: {:ok, struct()} | {:error, term()}
  def struct_of(value, expected, on_error) when is_atom(expected) do
    if is_struct(value, expected), do: {:ok, value}, else: {:error, on_error.(value)}
  end

  def struct_of(value, expected_list, on_error) when is_list(expected_list) do
    if Enum.any?(expected_list, &is_struct(value, &1)), do: {:ok, value}, else: {:error, on_error.(value)}
  end

  @doc "Require `value` to be a binary."
  @spec binary(term(), (term() -> term())) :: {:ok, binary()} | {:error, term()}
  def binary(value, _on_error) when is_binary(value), do: {:ok, value}
  def binary(value, on_error), do: {:error, on_error.(value)}

  @doc "Require `value` to be a valid UTF-8 binary string."
  @spec text(term(), (term() -> term())) :: {:ok, String.t()} | {:error, term()}
  def text(value, on_error) when is_binary(value) do
    if String.valid?(value), do: {:ok, value}, else: {:error, on_error.(value)}
  end

  def text(value, on_error), do: {:error, on_error.(value)}

  @doc "Require `value` to be a proper list."
  @spec list(term(), (term() -> term())) :: {:ok, list()} | {:error, term()}
  def list(value, on_error) when is_list(value) do
    if List.improper?(value), do: {:error, on_error.(value)}, else: {:ok, value}
  end

  def list(value, on_error), do: {:error, on_error.(value)}

  @doc "Require `value` to be a boolean."
  @spec boolean(term(), (term() -> term())) :: {:ok, boolean()} | {:error, term()}
  def boolean(value, _on_error) when is_boolean(value), do: {:ok, value}
  def boolean(value, on_error), do: {:error, on_error.(value)}

  @doc """
  Validate a time-scale or code label: accepts a non-nil, non-boolean atom
  (uppercased to string) or a binary string. Refuses integers, maps, booleans,
  and other terms with `on_error`.
  """
  @spec scale_label(term(), (term() -> term())) :: {:ok, String.t()} | {:error, term()}
  def scale_label(scale, _on_error) when is_atom(scale) and not is_nil(scale) and not is_boolean(scale) do
    {:ok, scale |> Atom.to_string() |> String.upcase()}
  end

  def scale_label(scale, on_error) when is_binary(scale) do
    if String.valid?(scale), do: {:ok, scale}, else: {:error, on_error.(scale)}
  end

  def scale_label(other, on_error), do: {:error, on_error.(other)}

  @doc """
  Validate a lowercase/string product or system code (atom or binary), refusing
  non-atom/non-binary terms (such as maps or tuples) instead of raising.
  """
  @spec code_label(term(), (term() -> term())) :: {:ok, String.t()} | {:error, term()}
  def code_label(code, _on_error) when is_atom(code) and not is_nil(code) and not is_boolean(code) do
    {:ok, code |> Atom.to_string() |> String.replace("-", "_")}
  end

  def code_label(code, on_error) when is_binary(code) do
    if String.valid?(code), do: {:ok, code}, else: {:error, on_error.(code)}
  end

  def code_label(other, on_error), do: {:error, on_error.(other)}

  @doc """
  Validate and convert a datetime (`DateTime`, `NaiveDateTime`, or 3-/4-element
  UTC civil tuple) into `{{y, m, d}, {h, min, s, us}}` with every integer field
  verified to fit Rust `i32`, `s in 0..60`, and `us in 0..999_999`.
  """
  @spec utc_datetime_nif_tuple(term(), (term() -> term())) ::
          {:ok, UtcDateTime.nif_tuple()} | {:error, term()}
  def utc_datetime_nif_tuple(%DateTime{} = dt, on_error) do
    dt
    |> UtcDateTime.to_nif_tuple()
    |> validate_nif_datetime_tuple(on_error)
  rescue
    _ -> {:error, on_error.(dt)}
  end

  def utc_datetime_nif_tuple(%NaiveDateTime{} = dt, on_error) do
    dt
    |> UtcDateTime.to_nif_tuple()
    |> validate_nif_datetime_tuple(on_error)
  rescue
    _ -> {:error, on_error.(dt)}
  end

  def utc_datetime_nif_tuple({{y, m, d}, {h, min, s}}, on_error) do
    validate_nif_datetime_tuple({{y, m, d}, {h, min, s, 0}}, on_error)
  end

  def utc_datetime_nif_tuple({{y, m, d}, {h, min, s, us}}, on_error) do
    validate_nif_datetime_tuple({{y, m, d}, {h, min, s, us}}, on_error)
  end

  def utc_datetime_nif_tuple(other, on_error), do: {:error, on_error.(other)}

  defp validate_nif_datetime_tuple({{y, m, d}, {h, min, s, us}} = tuple, on_error) do
    with {:ok, _} <- Numbers.integer(y, :i32),
         {:ok, _} <- Numbers.integer(m, :i32),
         {:ok, _} <- Numbers.integer(d, :i32),
         {:ok, _} <- Numbers.integer(h, :i32),
         {:ok, _} <- Numbers.integer(min, :i32),
         {:ok, _} <- Numbers.integer(s, :i32, min: 0, max: 60),
         {:ok, _} <- Numbers.integer(us, :i32, min: 0, max: 999_999) do
      {:ok, tuple}
    else
      _ -> {:error, on_error.(tuple)}
    end
  end

  @doc """
  Validate and encode a GNSS instant accepted by `Sidereon.GNSS.Almanac` and
  `Sidereon.GNSS.IgsErp`:
    * `{:julian_date, scale, jd_whole, fraction}`
    * `{:nanos, scale, nanos}`
    * `{:utc_civil, y, m, d, h, min, s}`
    * `%DateTime{}` / `%NaiveDateTime{}`
    * `{{y, m, d}, {h, min, s}}` / `{{y, m, d}, {h, min, s, us}}`
  """
  @spec gnss_instant(term(), (term() -> term())) :: {:ok, tuple()} | {:error, term()}
  def gnss_instant({:julian_date, scale, jd_whole, fraction} = input, on_error) do
    with {:ok, scale_str} <- scale_label(scale, fn _ -> on_error.(input) end),
         {:ok, w} <- Numbers.float_or_non_finite_atom(jd_whole, on_error: fn _ -> on_error.(input) end),
         {:ok, f} <- Numbers.float_or_non_finite_atom(fraction, on_error: fn _ -> on_error.(input) end) do
      {:ok, {:julian_date, scale_str, w, f}}
    end
  end

  def gnss_instant({:nanos, scale, nanos} = input, on_error) do
    with {:ok, scale_str} <- scale_label(scale, fn _ -> on_error.(input) end),
         {:ok, n} <- Numbers.integer(nanos, :i128, on_error: fn _ -> on_error.(input) end) do
      {:ok, {:nanos, scale_str, n}}
    end
  end

  def gnss_instant({:utc_civil, y, m, d, h, min, s} = input, on_error) do
    with {:ok, _} <- Numbers.integer(y, :i32, on_error: fn _ -> on_error.(input) end),
         {:ok, _} <- Numbers.integer(m, :i32, on_error: fn _ -> on_error.(input) end),
         {:ok, _} <- Numbers.integer(d, :i32, on_error: fn _ -> on_error.(input) end),
         {:ok, _} <- Numbers.integer(h, :i32, on_error: fn _ -> on_error.(input) end),
         {:ok, _} <- Numbers.integer(min, :i32, on_error: fn _ -> on_error.(input) end),
         {:ok, sec} <- Numbers.float_or_non_finite_atom(s, on_error: fn _ -> on_error.(input) end) do
      {:ok, {:utc_civil, y, m, d, h, min, sec}}
    end
  end

  def gnss_instant(%DateTime{} = dt, on_error) do
    with {:ok, {{y, m, d}, {h, min, s, us}}} <- utc_datetime_nif_tuple(dt, on_error) do
      {:ok, {:utc_civil, y, m, d, h, min, s + us / 1_000_000.0}}
    end
  end

  def gnss_instant(%NaiveDateTime{} = dt, on_error) do
    with {:ok, {{y, m, d}, {h, min, s, us}}} <- utc_datetime_nif_tuple(dt, on_error) do
      {:ok, {:utc_civil, y, m, d, h, min, s + us / 1_000_000.0}}
    end
  end

  def gnss_instant({{_y, _m, _d}, {_h, _min, _s, _us}} = input, on_error) do
    with {:ok, {{y, m, d}, {h, min, s, us}}} <- utc_datetime_nif_tuple(input, on_error) do
      {:ok, {:utc_civil, y, m, d, h, min, s + us / 1_000_000.0}}
    end
  end

  def gnss_instant({{y, m, d}, {h, min, s}} = input, on_error) do
    with {:ok, _} <- Numbers.integer(y, :i32, on_error: fn _ -> on_error.(input) end),
         {:ok, _} <- Numbers.integer(m, :i32, on_error: fn _ -> on_error.(input) end),
         {:ok, _} <- Numbers.integer(d, :i32, on_error: fn _ -> on_error.(input) end),
         {:ok, _} <- Numbers.integer(h, :i32, on_error: fn _ -> on_error.(input) end),
         {:ok, _} <- Numbers.integer(min, :i32, on_error: fn _ -> on_error.(input) end),
         {:ok, sec} <- Numbers.float_or_non_finite_atom(s, on_error: fn _ -> on_error.(input) end) do
      {:ok, {:utc_civil, y, m, d, h, min, sec}}
    end
  end

  def gnss_instant(other, on_error), do: {:error, on_error.(other)}
end
