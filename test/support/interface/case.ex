defmodule Sidereon.Interface.Case do
  @moduledoc """
  Reading of the shared cases: inputs, options, times, results and refusals, in the
  forms that `cases/CALLS.md` of the engine describes.

  A call returns `{:ok, values}` or `{:error, kind, field, reason}`, with the names of
  that file.
  """

  alias Sidereon.Interface.Files
  alias Sidereon.Interface.Members

  @doc "Reads every case file, sorted by path."
  def read_all! do
    paths = Files.folder!() |> Path.join("cases/*/**/*.json") |> Path.wildcard() |> Enum.sort()
    if paths == [], do: raise("the engine has no cases")
    Enum.map(paths, &(&1 |> File.read!() |> Jason.decode!()))
  end

  @doc "A number of a case: a decimal, or a float given by its bits."
  def number("f64:" <> digits) when byte_size(digits) == 16 do
    # A NaN and the infinities are no numbers of Elixir, and stay binaries.
    case Base.decode16!(digits, case: :mixed) do
      <<value::float-64>> -> value
      bits -> bits
    end
  end

  def number(value) when is_number(value) or is_nil(value), do: value

  def numbers(values), do: Enum.map(values, &number/1)

  @doc "A 64-bit float as the cases write an expected one."
  def bits(nil), do: nil
  def bits(value) when is_float(value), do: "f64:" <> Base.encode16(<<value::float-64>>, case: :lower)
  def bits(values) when is_list(values), do: Enum.map(values, &bits/1)
  def bits(values) when is_tuple(values), do: values |> Tuple.to_list() |> bits()

  @doc "The bytes of a file input."
  def file(input) do
    if stated?(input, "text") do
      input["text"]
    else
      "files/" <> _ = name = input["file"]
      Files.folder!() |> Path.join(name) |> File.read!()
    end
  end

  @doc "Whether the case states the member."
  defdelegate stated?(members, name), to: Members

  @doc "The calendar fields of a time without a scale."
  def civil(time) do
    [year, month, day, hour, minute] = time["civil"]
    {whole, microsecond} = whole_and_microsecond(number(time["second"]))
    NaiveDateTime.new!(year, month, day, hour, minute, whole, {microsecond, 6})
  end

  @doc "The calendar fields of a time on one of `scales`, those that the called function takes it in."
  def civil(time, scales) do
    if time["scale"] not in List.wrap(scales), do: raise("the function takes no time in #{inspect(time["scale"])}")
    civil(time)
  end

  defp whole_and_microsecond(second) do
    whole = trunc(second)
    microsecond = round((second - whole) * 1_000_000)
    if whole + microsecond / 1_000_000 != second, do: raise("a time of #{second} s is not one of whole microseconds")
    {whole, microsecond}
  end

  @doc "A time in UTC given by its microseconds since 1970."
  def utc(time) do
    "UTC" = time["scale"]
    DateTime.from_unix!(time["unix_us"], :microsecond)
  end

  @doc "An object whose names the case chooses, such as satellites, with `convert` for its values."
  def members(stated, convert), do: Map.new(Members.names(stated), &{&1, convert.(stated[&1])})

  @doc """
  The stated members of an object as options of the package. `names` maps a member to
  the option, or to a function that gives the options for its value.
  """
  def options(stated, names) do
    Enum.flat_map(Members.names(stated), fn name ->
      case names do
        %{^name => option} when is_atom(option) -> [{option, plain(stated[name])}]
        %{^name => convert} -> convert.(stated[name])
        # The runner reports a member that no option takes.
        %{} -> []
      end
    end)
  end

  defp plain("f64:" <> _ = bits), do: number(bits)
  defp plain(value), do: value

  @doc """
  The refusal of a call. `fields` maps the names this package uses to those of the
  cases, `kinds` the reasons that are no refusal of an input.
  """
  def refusal(reason, fields \\ %{}, kinds \\ %{}) do
    tag = if is_tuple(reason), do: elem(reason, 0), else: reason

    case kinds do
      %{^tag => kind} -> {:error, kind, nil, reason}
      %{} -> {:error, "invalid_input", field(reason, fields), reason}
    end
  end

  defp field(reason, fields) do
    name =
      case reason do
        {tag, name} when tag in [:missing_field, :invalid_option, :invalid_merge_policy] ->
          name

        {tag, _satellite_or_value} when tag in [:missing_carrier, :invalid_carrier] ->
          :carrier_hz

        {:invalid_field, name, _value} ->
          name

        {:invalid_input, name, _text} ->
          name

        {:sp3_merge_tolerance, %{field: name}} ->
          name

        {:invalid_double, name, _value} ->
          name

        tag when is_atom(tag) ->
          tag

        tuple when is_tuple(tuple) ->
          elem(tuple, 0)

        _other ->
          nil
      end

    Map.get(fields, name) || if(is_atom(name) or is_binary(name), do: to_string(name))
  end

  @doc "What differs between the expectation of a case and the outcome of its call, as pairs of name and text."
  def differences(%{"error" => %{"kind" => kind} = expected}, outcome) do
    case outcome do
      {:error, ^kind, field, reason} ->
        if expected["field"] in [nil, field],
          do: [],
          else: [{"error.field", "expected the field #{expected["field"]}, got #{inspect(field)}: #{inspect(reason)}"}]

      {:error, other, _field, reason} ->
        [{"error", "expected #{kind}, got #{other}: #{inspect(reason)}"}]

      {:ok, _values} ->
        [{"error", "expected #{kind}, got results"}]
    end
  end

  def differences(%{"values" => _expected}, {:error, kind, field, reason}),
    do: [{"values", "refused with #{kind} #{field}: #{inspect(reason)}"}]

  def differences(%{"values" => expected}, {:ok, values}) do
    for {name, value} <- Enum.sort(expected), not (is_map_key(values, name) and values[name] === value) do
      {name, "expected #{inspect(value)}, got #{inspect(Map.get(values, name, :missing))}"}
    end
  end
end
