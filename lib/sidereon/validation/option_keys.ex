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
  # An option that is `nil` is one the caller does not state. The function gets its
  # options without it, so no code behind the check sees one. An unknown name is
  # refused with `nil` too. Two settings belong to this:
  #
  #   * `epochs: index` - the list at that position holds the epochs of the solve,
  #     whose own options are cleared of `nil` as well: `{observations, epoch, options}`
  #     or a map with `:opts`;
  #   * `keep_nil: keys` - the options for which `nil` is a documented value with a
  #     meaning of its own.
  #
  # An empty list of GLONASS channels, which are data, is not stated either. An empty
  # list of satellites, systems or codes that selects stays, for the function to refuse:
  # it must not turn into all of them.
  #
  # The options nested in an option go through `nested/4`, which does the same.

  @largest_double 1.797_693_134_862_315_7e308 |> trunc()

  @doc false
  defmacro __using__(_opts) do
    quote do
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

    table =
      Map.new(entries, fn {name, args, checks} ->
        {{name, length(args)}, Enum.map(checks, fn {keys, settings} -> {position(args, settings), keys} end)}
      end)

    [
      quote do
        @doc false
        def __option_keys__, do: unquote(Macro.escape(table))
      end
      | Enum.map(entries, &checked/1)
    ]
  end

  defp checks([{keys, settings} | _] = checks) when is_list(keys) and is_list(settings), do: checks
  defp checks({keys, settings}), do: [{keys, settings}]
  defp checks(keys), do: [{keys, []}]

  defp checked({name, names, checks}) do
    args =
      names |> Enum.with_index() |> Enum.map(fn {arg, index} -> Macro.var(arg || :"arg#{index + 1}", __MODULE__) end)

    call = quote do: super(unquote_splicing(args))
    body = checks |> Enum.reverse() |> Enum.reduce(call, &checked(&1, args, &2))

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

  defp checked({keys, settings}, args, body) do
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

    epochs =
      if index = settings[:epochs] do
        requests = Enum.at(args, index)
        [quote(do: unquote(requests) = Sidereon.Validation.OptionKeys.stated_epochs(unquote(requests), unquote(keys)))]
      else
        []
      end

    body =
      quote do
        unquote(opts) = Sidereon.Validation.OptionKeys.stated(unquote(opts), unquote(settings[:keep_nil] || []))
        unquote_splicing(epochs)
        unquote(body)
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

  # The same for the data and the model of a correction that is off. One who states
  # that with `switch: false` may leave them in place. Without the switch the
  # caller expects them to be used, so the refusal names it.
  @doc false
  @spec needs(keyword() | map(), [atom() | {atom(), term()}], atom()) ::
          :ok | {:error, {:option_requires, atom(), atom()}}
  def needs(opts, keys, switch) do
    with {:error, {_reason, key}} <- if(opts[switch] == false, do: :ok, else: idle(opts, keys)),
         do: {:error, {:option_requires, key, switch}}
  end

  # Whether a stated value says the same as `agreed`. A number may be an integer
  # or a float, and a tuple of numbers a list.
  @doc false
  @spec agrees?(term(), term()) :: boolean()
  def agrees?(nil, _agreed), do: true
  def agrees?(value, agreed) when is_list(value) and is_tuple(agreed), do: List.to_tuple(value) == agreed
  def agrees?(value, agreed), do: value == agreed

  # The options that are stated: `opts` without those that are `nil`, except `keep`.
  # Anything but a keyword list or a plain map is left as it is.
  @doc false
  @spec stated(term(), [atom()]) :: term()
  def stated(opts, keep \\ [])

  def stated([_ | _] = opts, keep) do
    if Keyword.keyword?(opts), do: Enum.reject(opts, &unstated?(&1, keep)), else: opts
  end

  def stated(opts, keep) when is_map(opts) and not is_struct(opts), do: Map.reject(opts, &unstated?(&1, keep))
  def stated(opts, _keep), do: opts

  defp unstated?({:glonass_channels, []}, _keep), do: true
  defp unstated?({key, value}, keep), do: value == nil and key not in keep

  # The options that are stated, or the first name that is not in `keys`, for a
  # module with reasons of its own.
  @doc false
  @spec only(keyword() | map(), [term()], [atom()]) :: {:ok, keyword() | map()} | {:unknown, term()}
  def only(opts, keys, keep \\ []) do
    case Enum.find(opts, fn {key, _value} -> key not in keys end) do
      nil -> {:ok, stated(opts, keep)}
      {key, _value} -> {:unknown, key}
    end
  end

  # A setting without a default. The error of a missing one is a term, so a function
  # that turns the errors of its native call into a result returns it as
  # `{:error, {:missing_field, key}}`.
  @doc false
  @spec required!(map(), atom()) :: term()
  def required!(config, key) do
    case Map.get(config, key) do
      nil -> :erlang.error({:missing_field, key})
      value -> value
    end
  end

  # The check of the options nested in an option, and those of them that are stated.
  @doc false
  @spec nested(term(), [atom()], boolean() | :strings, [atom()]) :: {:ok, term()} | {:error, {:invalid_option, term()}}
  def nested(opts, keys, other \\ true, keep \\ []) do
    with :ok <- check(opts, keys, other), do: {:ok, stated(opts, keep)}
  end

  # The epochs of a solve with the options that each states. A name that is not in
  # `keys` stays, for the solve to refuse.
  @doc false
  @spec stated_epochs(term(), [atom()]) :: term()
  def stated_epochs([_ | _] = requests, keys) do
    if List.improper?(requests), do: requests, else: Enum.map(requests, &stated_epoch(&1, keys))
  end

  def stated_epochs(requests, _keys), do: requests

  defp stated_epoch({observations, epoch, opts}, keys), do: {observations, epoch, stated_known(opts, keys)}

  defp stated_epoch(request, keys) when is_map(request) and not is_struct(request) do
    request = stated(request)
    if is_map_key(request, :opts), do: %{request | opts: stated_known(request.opts, keys)}, else: request
  end

  defp stated_epoch(request, _keys), do: request

  defp stated_known(opts, keys) do
    if is_list(opts) and Keyword.keyword?(opts),
      do: Enum.reject(opts, fn {key, _value} = option -> key in keys and unstated?(option, []) end),
      else: opts
  end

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
  @spec message({:invalid_option, term()} | {:option_requires, atom(), atom()}) :: String.t()
  def message({:invalid_option, :opts}), do: "options must be a keyword list"

  def message({:option_requires, key, switch}), do: "option #{inspect(key)} needs #{inspect(switch)}"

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
