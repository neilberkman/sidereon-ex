defmodule Sidereon.Interface.Files do
  @moduledoc """
  The shared interface files of `sidereon-core`: the features of the engine and the
  cases every package runs. They are read from the engine this package is built on.
  """

  @manifest Path.expand("../../../native/sidereon_nif/Cargo.toml", __DIR__)

  @doc """
  The folder `interface` of the engine: of the crate in `SIDEREON_CORE_DIR` when that
  is set, otherwise of the crate that the native `Cargo.toml` pins.
  """
  def folder! do
    folder = Path.join(core_dir!(System.get_env("SIDEREON_CORE_DIR")), "interface")
    File.dir?(folder) || raise "sidereon-core has no interface files: #{folder} is not a folder"
    folder
  end

  defp core_dir!(stated) when stated not in [nil, ""], do: stated

  defp core_dir!(_not_stated) do
    arguments = ~w(metadata --format-version 1 --locked --manifest-path) ++ [@manifest]

    {json, 0} = System.cmd("cargo", arguments)

    case for %{"name" => "sidereon-core"} = package <- Jason.decode!(json)["packages"], do: package["manifest_path"] do
      [manifest] -> Path.dirname(manifest)
      found -> raise "expected one crate sidereon-core, found #{length(found)}"
    end
  end

  @doc """
  The rows of a tab separated file as maps from the column names, without comments.
  The first line that is no comment has to be `header`.
  """
  def read_tsv!(path, header) do
    [first | lines] =
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.reject(&String.starts_with?(&1, "#"))

    if String.split(first, "\t") != header, do: raise("#{path}: the header is not #{Enum.join(header, ", ")}")

    for line <- lines do
      cells = String.split(line, "\t")
      if length(cells) != length(header), do: raise("#{path}: not #{length(header)} columns: #{line}")
      header |> Enum.zip(cells) |> Map.new()
    end
  end
end
