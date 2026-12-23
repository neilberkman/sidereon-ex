defmodule Sidereon.Validation.OptionKeys do
  @moduledoc false

  # Key check for functions that take options.
  #
  # `use Sidereon.Validation.OptionKeys` in a module, then state the keys a
  # function reads directly before its first `def`:
  #
  #     @option_keys [:opsmode, :parallel]
  #     def propagate_batch(tles, datetimes, opts \\ []) do
  #
  # The function then runs only if every key of its options is in the list. Any
  # other key gives `{:error, {:invalid_option, key}}`, and options that are not
  # a keyword list give `{:error, {:invalid_option, :opts}}`. The list also holds
  # the keys the function knows and refuses with a reason of its own.
  #
  # `@option_keys {keys, settings}` changes that:
  #
  #   * `at: index` - the zero-based position of the options, the last argument
  #     without it;
  #   * `other: true` - the function also takes something else there, such as an
  #     option struct or a plain map: a map without a struct is checked by its
  #     keys, and any other term is handed to the function as it is;
  #   * `other: :strings` - the same for a function that reads a map with the
  #     names as strings too;
  #   * `error: name` - the function of the module that turns `{:invalid_option, key}`
  #     into the reason the function reports;
  #   * `raise: true` - the function returns a bare value, so it raises
  #     `ArgumentError`;
  #   * `numbers: false` - the function reports an integer above the largest
  #     double itself. Without it such a value gives `{:invalid_option, key}` too.
  #
  # A function with options in more than one argument states a list of such pairs.
  #
  # An option that is `nil` is one the caller does not state. With
  # `use Sidereon.Validation.OptionKeys, nil: :unstated` the functions of the
  # module get their keyword list without such options.

  @largest_double 1.797_693_134_862_315_7e308 |> trunc()

  @doc false
  defmacro __using__(opts) do
    quote do
      @option_nil unquote(opts[nil])
      Module.register_attribute(__MODULE__, :option_keys, [])
      Module.register_attribute(__MODULE__, :checked_option_keys, accumulate: true)
      @on_definition Sidereon.Validation.OptionKeys
      @before_compile Sidereon.Validation.OptionKeys
    end
  end

  @doc false
  def __on_definition__(env, _kind, name, args, _guards, _body) do
    case Module.get_attribute(env.module, :option_keys) do
      nil ->
        :ok

      stated ->
        Module.delete_attribute(env.module, :option_keys)
        checks = for {keys, settings} <- checks(stated), do: {Enum.uniq(keys), settings}
        Module.put_attribute(env.module, :checked_option_keys, {name, Enum.map(args, &argument_name/1), checks})
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    entries = env.module |> Module.get_attribute(:checked_option_keys) |> Enum.reverse()
    drop_nil? = Module.get_attribute(env.module, :option_nil) == :unstated

    table =
      Map.new(entries, fn {name, args, checks} ->
        {{name, length(args)}, Enum.map(checks, fn {keys, settings} -> {position(args, settings), keys} end)}
      end)

    [
      quote do
        @doc false
        def __option_keys__, do: unquote(Macro.escape(table))
      end
      | Enum.map(entries, &checked(&1, drop_nil?))
    ]
  end

  defp checks([{keys, settings} | _] = checks) when is_list(keys) and is_list(settings), do: checks
  defp checks({keys, settings}), do: [{keys, settings}]
  defp checks(keys), do: [{keys, []}]

  defp checked({name, names, checks}, drop_nil?) do
    args =
      names |> Enum.with_index() |> Enum.map(fn {arg, index} -> Macro.var(arg || :"arg#{index + 1}", __MODULE__) end)

    call = quote do: super(unquote_splicing(args))
    body = checks |> Enum.reverse() |> Enum.reduce(call, &checked(&1, args, &2, drop_nil?))

    quote do
      defoverridable [{unquote(name), unquote(length(args))}]

      def unquote(name)(unquote_splicing(args)) do
        unquote(body)
      rescue
        error in FunctionClauseError ->
          {error, stacktrace} =
            Sidereon.Validation.OptionKeys.public_name(error, __STACKTRACE__, unquote(name))

          reraise error, stacktrace
      end
    end
  end

  defp checked({keys, settings}, args, body, drop_nil?) do
    opts = Enum.at(args, position(args, settings))
    other = Keyword.get(settings, :other, false)
    numbers = Keyword.get(settings, :numbers, true)
    reason = Macro.var(:reason, __MODULE__)

    refusal =
      cond do
        settings[:raise] ->
          quote do: raise(ArgumentError, Sidereon.Validation.OptionKeys.message(unquote(reason)))

        convert = settings[:error] ->
          quote do: {:error, unquote(convert)(unquote(reason))}

        true ->
          quote do: {:error, unquote(reason)}
      end

    body =
      if drop_nil? do
        quote do
          unquote(opts) = Sidereon.Validation.OptionKeys.stated(unquote(opts))
          unquote(body)
        end
      else
        body
      end

    quote do
      case Sidereon.Validation.OptionKeys.check(unquote(opts), unquote(keys), unquote(other), unquote(numbers)) do
        :ok -> unquote(body)
        {:error, unquote(reason)} -> unquote(refusal)
      end
    end
  end

  defp position(args, settings), do: Keyword.get(settings, :at, length(args) - 1)

  @doc false
  @spec check(term(), [atom()], boolean() | :strings, boolean()) :: :ok | {:error, {:invalid_option, term()}}
  def check(opts, keys, other, numbers \\ true)
  def check([], _keys, _other, _numbers), do: :ok

  def check(opts, keys, _other, numbers) when is_list(opts) do
    if Keyword.keyword?(opts), do: known(opts, keys, numbers), else: {:error, {:invalid_option, :opts}}
  end

  def check(opts, keys, :strings, numbers) when is_map(opts) and not is_struct(opts),
    do: known(opts, keys ++ Enum.map(keys, &Atom.to_string/1), numbers)

  def check(opts, keys, true, numbers) when is_map(opts) and not is_struct(opts), do: known(opts, keys, numbers)
  def check(_opts, _keys, other, _numbers) when other in [true, :strings], do: :ok
  def check(_opts, _keys, false, _numbers), do: {:error, {:invalid_option, :opts}}

  # Refuses the first of `keys` that `opts` state although the chosen mode does
  # not read it. `nil` states nothing. A key with a value, `{key, value}`, may be
  # stated with that value: its default, or what happens anyway.
  @doc false
  @spec idle(keyword() | map(), [atom() | {atom(), term()}], atom()) :: :ok | {:error, {atom(), atom()}}
  def idle(opts, keys, reason \\ :invalid_option) do
    Enum.find_value(keys, :ok, fn key ->
      {key, agreed} = if is_tuple(key), do: key, else: {key, nil}
      if not agrees?(opts[key], agreed), do: {:error, {reason, key}}
    end)
  end

  # Whether a stated value says the same as `agreed`. A number may be an integer
  # or a float, and a tuple of numbers a list.
  @doc false
  @spec agrees?(term(), term()) :: boolean()
  def agrees?(nil, _agreed), do: true
  def agrees?(value, agreed) when is_list(value) and is_tuple(agreed), do: List.to_tuple(value) == agreed
  def agrees?(value, agreed), do: value == agreed

  # The options that are stated. Anything but a keyword list is left as it is.
  @doc false
  @spec stated(term()) :: term()
  def stated(opts) when is_list(opts) do
    if Keyword.keyword?(opts), do: Enum.reject(opts, fn {_key, value} -> value == nil end), else: opts
  end

  def stated(opts), do: opts

  # The name of the public function in the error of a call that fits none of its
  # clauses, in place of the name the overridden definition has inside.
  @doc false
  @spec public_name(Exception.t(), Exception.stacktrace(), atom()) :: {Exception.t(), Exception.stacktrace()}
  def public_name(error, [{module, inner, arguments, location} | rest] = stacktrace, name) do
    if String.starts_with?(Atom.to_string(inner), "#{name} (overridable "),
      do: {%{error | function: name}, [{module, name, arguments, location} | rest]},
      else: {error, stacktrace}
  end

  def public_name(error, stacktrace, _name), do: {error, stacktrace}

  @doc false
  @spec message({:invalid_option, term()}) :: String.t()
  def message({:invalid_option, :opts}), do: "options must be a keyword list"

  def message({:invalid_option, key}),
    do: "option that is unknown, not in use here or outside the range of a float: #{inspect(key)}"

  defp known(stated, keys, numbers) do
    case Enum.find(stated, fn {key, value} -> key not in keys or (numbers and too_large?(value)) end) do
      nil -> :ok
      {key, _value} -> {:error, {:invalid_option, key}}
    end
  end

  # Integers have no limit here, and the core has no number above the largest double.
  defp too_large?(value) when is_integer(value), do: value > @largest_double or value < -@largest_double
  defp too_large?(value) when is_tuple(value), do: value |> Tuple.to_list() |> Enum.any?(&too_large?/1)
  defp too_large?(_value), do: false

  # The name an argument has in the documentation, or `nil` for a pattern without one.
  defp argument_name({:\\, _, [argument, _default]}), do: argument_name(argument)
  defp argument_name({:=, _, [left, right]}), do: argument_name(right) || argument_name(left)

  defp argument_name({name, _, context}) when is_atom(name) and is_atom(context) do
    name = name |> Atom.to_string() |> String.trim_leading("_")
    if name != "", do: String.to_atom(name)
  end

  defp argument_name(_pattern), do: nil
end
