defmodule Sidereon.Interface.Coverage do
  @moduledoc """
  Compares `interface/coverage.tsv`, which states for each feature of the engine by which
  functions this package offers it, with the features of the engine and with the
  functions of the compiled modules.
  """

  alias Sidereon.Interface.Files

  @features ~w(feature digest title items)
  @coverage ~w(feature digest status names reason)
  @path Path.expand("../../../interface/coverage.tsv", __DIR__)

  @doc "Every difference as one line of text, with the number of features."
  def check do
    features = Files.read_tsv!(Path.join(Files.folder!(), "features.tsv"), @features)
    {problems(features, Files.read_tsv!(@path, @coverage), &public_function?/1), length(features)}
  end

  @doc false
  def problems(features, rows, public?) do
    digests = Map.new(features, &{&1["feature"], &1["digest"]})
    names = Enum.map(rows, & &1["feature"])

    none = if digests == %{}, do: ["the engine lists no features"], else: []
    order = if names == Enum.sort(names), do: [], else: ["the rows are not sorted by feature"]
    twice = for name <- Enum.uniq(names -- Enum.uniq(names)), do: "#{name}: more than one row"
    missing = for name <- Enum.sort(Map.keys(digests) -- names), do: "#{name}: no row"

    none ++ order ++ twice ++ missing ++ Enum.flat_map(rows, &row_problems(&1, digests, public?))
  end

  defp row_problems(%{"feature" => feature} = row, digests, public?) do
    names = String.split(row["names"], " ", trim: true)

    problems =
      case digests do
        %{^feature => digest} -> if digest == row["digest"], do: [], else: ["the feature has changed, digest #{digest}"]
        %{} -> ["the engine has no such feature"]
      end

    problems = problems ++ status_problems(row["status"], names, String.trim(row["reason"]))
    unknown = for name <- names, not public?.(name), do: "no public function #{name}"
    for problem <- problems ++ unknown, do: "#{feature}: #{problem}"
  end

  defp status_problems("full", names, reason),
    do: if(names == [], do: ["no names"], else: []) ++ if(reason == "", do: [], else: ["a reason beside full"])

  defp status_problems("partial", names, reason),
    do: if(names == [], do: ["no names"], else: []) ++ if(reason == "", do: ["no reason"], else: [])

  defp status_problems("absent", names, reason),
    do: if(names == [], do: [], else: ["names beside absent"]) ++ if(reason == "", do: ["no reason"], else: [])

  defp status_problems(status, _names, _reason), do: ["unknown status #{inspect(status)}"]

  @doc """
  Whether `name`, written as `Module.function/arity`, is a function that a documented
  module exports and does not hide.
  """
  def public_function?(name) do
    with [_, module, function, arity] <- Regex.run(~r/\A([A-Z][\w.]*)\.([a-z_]\w*[?!]?)\/(\d+)\z/, name),
         module = Module.concat([module]),
         arity = String.to_integer(arity),
         {:module, ^module} <- Code.ensure_loaded(module),
         true <- Enum.any?(module.module_info(:exports), fn {f, a} -> Atom.to_string(f) == function and a == arity end) do
      documented?(Code.fetch_docs(module), function, arity)
    else
      _ -> false
    end
  end

  # The entry of a function with default arguments has the largest arity.
  defp documented?({:docs_v1, _, _, _, module_doc, _, entries}, function, arity) when module_doc != :hidden do
    Enum.any?(entries, fn
      {{:function, name, most}, _, _, doc, meta} ->
        doc != :hidden and Atom.to_string(name) == function and arity in (most - Map.get(meta, :defaults, 0))..most//1

      _other ->
        false
    end)
  end

  defp documented?(_docs, _function, _arity), do: false
end
