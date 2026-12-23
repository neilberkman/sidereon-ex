defmodule Sidereon.Validation.Options do
  @moduledoc false

  alias Sidereon.Validation.OptionKeys

  @type error_kind ::
          :not_keyword
          | {:wrong_struct, module()}
          | {:unsupported, term()}
          | {:unknown, term()}
          | {:conflict, term(), term()}
          | {:contradicts_data, term(), term()}

  @type config :: [
          allowed: [atom()],
          unsupported: [atom()],
          struct: module() | nil,
          allow_map: boolean(),
          conflicts: [{atom(), atom()}],
          check_data: (term() -> :ok | {:error, {term(), term()}}) | nil,
          on_error: (error_kind() -> term())
        ]

  @doc """
  Validate an options argument against the keys a call accepts.

  Checks:
    * accepts the configured option struct (when `:struct` is given) or refuses
      any other struct with `{:wrong_struct, module}`;
    * requires a keyword list (or plain map when `allow_map: true`), refusing
      maps and non-keyword terms with `:not_keyword`;
    * refuses any key in `:unsupported` with `{:unsupported, key}`;
    * refuses any key not in `:allowed` with `{:unknown, key}` (handling `nil`
      keys safely without conflating absence with `nil`);
    * refuses any colliding pair in `:conflicts` with `{:conflict, a, b}`;
    * runs optional `:check_data` to reject options contradicting the call data.

  Returns the options without those that are `nil`, which are not stated. Under a
  name that is not known they are refused all the same.
  """
  @spec validate(term(), config()) :: {:ok, term()} | {:error, term()}
  def validate(opts, config) do
    allowed = Keyword.fetch!(config, :allowed)
    unsupported = Keyword.get(config, :unsupported, [])
    expected_struct = Keyword.get(config, :struct)
    allow_map? = Keyword.get(config, :allow_map, false)
    conflicts = Keyword.get(config, :conflicts, [])
    check_data = Keyword.get(config, :check_data)
    on_error = Keyword.fetch!(config, :on_error)

    cond do
      is_struct(opts) ->
        if expected_struct != nil and opts.__struct__ == expected_struct do
          run_data_check(opts, check_data, on_error)
        else
          {:error, on_error.({:wrong_struct, opts.__struct__})}
        end

      is_list(opts) ->
        if Keyword.keyword?(opts) do
          validate_keys(Keyword.keys(opts), opts, allowed, unsupported, conflicts, check_data, on_error)
        else
          {:error, on_error.(:not_keyword)}
        end

      is_map(opts) and allow_map? ->
        validate_keys(Map.keys(opts), opts, allowed, unsupported, conflicts, check_data, on_error)

      true ->
        {:error, on_error.(:not_keyword)}
    end
  end

  defp validate_keys(keys, opts, allowed, unsupported, conflicts, check_data, on_error) do
    stated = OptionKeys.stated(opts)
    stated_keys = Enum.map(stated, &elem(&1, 0))

    case Enum.filter(stated_keys, &(&1 in unsupported)) do
      [key | _] ->
        {:error, on_error.({:unsupported, key})}

      [] ->
        case Enum.reject(keys, &(&1 in allowed or &1 in unsupported)) do
          [unknown | _] ->
            {:error, on_error.({:unknown, unknown})}

          [] ->
            case Enum.find(conflicts, fn {a, b} -> a in stated_keys and b in stated_keys end) do
              {a, b} ->
                {:error, on_error.({:conflict, a, b})}

              nil ->
                run_data_check(stated, check_data, on_error)
            end
        end
    end
  end

  defp run_data_check(opts, nil, _on_error), do: {:ok, opts}

  defp run_data_check(opts, check_data, on_error) when is_function(check_data, 1) do
    case check_data.(opts) do
      :ok -> {:ok, opts}
      {:error, {key, reason}} -> {:error, on_error.({:contradicts_data, key, reason})}
    end
  end
end
