defmodule Sidereon.Validation.Numbers do
  @moduledoc false

  @float_max_integer trunc(1.797_693_134_862_315_7e308)

  @ranges %{
    u8: {0, 255},
    u16: {0, 65_535},
    u32: {0, 4_294_967_295},
    u64: {0, 18_446_744_073_709_551_615},
    usize: {0, 18_446_744_073_709_551_615},
    i8: {-128, 127},
    i16: {-32_768, 32_767},
    i32: {-2_147_483_648, 2_147_483_647},
    i64: {-9_223_372_036_854_775_808, 9_223_372_036_854_775_807},
    i128: {-170_141_183_460_469_231_731_687_303_715_884_105_728, 170_141_183_460_469_231_731_687_303_715_884_105_727}
  }

  @non_finite_atoms [:nan, :infinity, :neg_infinity]

  @type int_type :: :u8 | :u16 | :u32 | :u64 | :usize | :i8 | :i16 | :i32 | :i64 | :i128
  @type reason :: :non_finite | :out_of_range | :not_an_integer | :not_a_number | :overflow

  @doc """
  Check that `value` is an integer fitting the native Rust type `type` (and
  optional `:min`/`:max` overrides).

  Returns `{:ok, value}` or `{:error, reason}` (or `{:error, on_error.(reason)}`
  when `on_error` is provided).
  """
  @spec integer(term(), int_type(), keyword()) :: {:ok, integer()} | {:error, term()}
  def integer(value, type, opts \\ []) do
    {type_min, type_max} = Map.fetch!(@ranges, type)
    min_val = Keyword.get(opts, :min, type_min)
    max_val = Keyword.get(opts, :max, type_max)
    on_error = Keyword.get(opts, :on_error)

    result =
      cond do
        value in @non_finite_atoms ->
          {:error, :non_finite}

        is_integer(value) and value >= min_val and value <= max_val ->
          {:ok, value}

        is_integer(value) ->
          {:error, :out_of_range}

        true ->
          {:error, :not_an_integer}
      end

    format_error(result, on_error)
  end

  @doc "As `integer/3`, allowing `nil`."
  @spec optional_integer(term(), int_type(), keyword()) :: {:ok, integer() | nil} | {:error, term()}
  def optional_integer(nil, _type, _opts), do: {:ok, nil}
  def optional_integer(value, type, opts), do: integer(value, type, opts)

  @doc "Boolean range check for non-negative integers fitting Rust `usize`."
  @spec fits_usize?(term()) :: boolean()
  def fits_usize?(value) when is_integer(value), do: value >= 0 and value <= 18_446_744_073_709_551_615
  def fits_usize?(_), do: false

  @doc """
  Convert `value` to a finite `float()`. Refuses `:nan`, `:infinity`,
  `:neg_infinity`, integers outside IEEE-754 double range, and non-numbers.
  """
  @spec finite_float(term(), keyword()) :: {:ok, float()} | {:error, term()}
  def finite_float(value, opts \\ []) do
    on_error = Keyword.get(opts, :on_error)

    result =
      cond do
        value in @non_finite_atoms ->
          {:error, :non_finite}

        is_float(value) ->
          {:ok, value}

        is_integer(value) and value >= -@float_max_integer and value <= @float_max_integer ->
          {:ok, value / 1.0}

        is_integer(value) ->
          {:error, :overflow}

        true ->
          {:error, :not_a_number}
      end

    format_error(result, on_error)
  end

  @doc "As `finite_float/2`, allowing `nil`."
  @spec optional_finite_float(term(), keyword()) :: {:ok, float() | nil} | {:error, term()}
  def optional_finite_float(nil, _opts), do: {:ok, nil}
  def optional_finite_float(value, opts), do: finite_float(value, opts)

  @doc """
  Normalize a number for NIFs that decode non-finite atoms (`:nan`, `:infinity`,
  `:neg_infinity`) themselves so the core reports its own domain error.
  Integers within IEEE-754 double range (including `1 <<< 100`) are converted
  to `float()` so Rust `i64` decoders never reject valid large integers;
  integers exceeding double range fail with `:overflow`.
  """
  @spec float_or_non_finite_atom(term(), keyword()) ::
          {:ok, float() | :nan | :infinity | :neg_infinity} | {:error, term()}
  def float_or_non_finite_atom(value, opts \\ []) do
    on_error = Keyword.get(opts, :on_error)

    result =
      cond do
        value in @non_finite_atoms ->
          {:ok, value}

        is_float(value) ->
          {:ok, value}

        is_integer(value) and value >= -@float_max_integer and value <= @float_max_integer ->
          {:ok, value / 1.0}

        is_integer(value) ->
          {:error, :overflow}

        true ->
          {:error, :not_a_number}
      end

    format_error(result, on_error)
  end

  @doc "Convert a proper list of values into finite floats."
  @spec finite_float_list(term(), keyword()) :: {:ok, [float()]} | {:error, term()}
  def finite_float_list(values, opts \\ []) do
    on_error = Keyword.get(opts, :on_error)

    if is_list(values) and not List.improper?(values) do
      values
      |> Enum.reduce_while({:ok, []}, fn v, {:ok, acc} ->
        case finite_float(v, opts) do
          {:ok, f} -> {:cont, {:ok, [f | acc]}}
          {:error, _} = err -> {:halt, err}
        end
      end)
      |> case do
        {:ok, rev} -> {:ok, Enum.reverse(rev)}
        {:error, _} = err -> err
      end
    else
      format_error({:error, :not_a_number}, on_error)
    end
  end

  @doc "Convert a 3-tuple of values into a 3-tuple of finite floats."
  @spec finite_vec3(term(), keyword()) :: {:ok, {float(), float(), float()}} | {:error, term()}
  def finite_vec3(value, opts \\ [])

  def finite_vec3({x, y, z}, opts) do
    with {:ok, xf} <- finite_float(x, opts),
         {:ok, yf} <- finite_float(y, opts),
         {:ok, zf} <- finite_float(z, opts) do
      {:ok, {xf, yf, zf}}
    end
  end

  def finite_vec3(_other, opts) do
    format_error({:error, :not_a_number}, Keyword.get(opts, :on_error))
  end

  @doc "Convert a 2-tuple of values into a 2-tuple of finite floats."
  @spec finite_pair(term(), keyword()) :: {:ok, {float(), float()}} | {:error, term()}
  def finite_pair(value, opts \\ [])

  def finite_pair({a, b}, opts) do
    with {:ok, af} <- finite_float(a, opts),
         {:ok, bf} <- finite_float(b, opts) do
      {:ok, {af, bf}}
    end
  end

  def finite_pair(_other, opts) do
    format_error({:error, :not_a_number}, Keyword.get(opts, :on_error))
  end

  @doc "Convert a 4-tuple or 4-element list into a 4-tuple of finite floats."
  @spec finite_tuple4(term(), keyword()) :: {:ok, {float(), float(), float(), float()}} | {:error, term()}
  def finite_tuple4(value, opts \\ [])

  def finite_tuple4({a, b, c, d}, opts), do: finite_tuple4([a, b, c, d], opts)

  def finite_tuple4([a, b, c, d], opts) do
    with {:ok, af} <- finite_float(a, opts),
         {:ok, bf} <- finite_float(b, opts),
         {:ok, cf} <- finite_float(c, opts),
         {:ok, df} <- finite_float(d, opts) do
      {:ok, {af, bf, cf, df}}
    end
  end

  def finite_tuple4(_other, opts) do
    format_error({:error, :not_a_number}, Keyword.get(opts, :on_error))
  end

  defp format_error({:ok, _} = ok, _on_error), do: ok
  defp format_error({:error, reason}, nil), do: {:error, reason}
  defp format_error({:error, reason}, on_error) when is_function(on_error, 1), do: {:error, on_error.(reason)}
end
