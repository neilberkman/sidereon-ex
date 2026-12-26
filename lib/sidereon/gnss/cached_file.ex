defmodule Sidereon.GNSS.CachedFile do
  @moduledoc false
  # Reads files of the caches. A file that is there and cannot be read is a failure
  # of the cache. It says nothing about the product or its source.

  @type failure :: {:error, {:cache_read_failed, term()}}

  @doc """
  The bytes of a cache file, or `:absent` if there is none.
  """
  @spec read(String.t()) :: {:ok, binary()} | :absent | failure()
  def read(path) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, :enoent} -> :absent
      {:error, reason} -> {:error, {:cache_read_failed, {:read, path, reason}}}
    end
  end

  @doc """
  The bytes of a product that the exact cache returned, with their checksum.

  The entry was complete before, so a missing or changed file is a damaged entry.
  """
  @spec read_committed(String.t(), String.t()) :: {:ok, binary()} | failure()
  def read_committed(path, sha256) do
    with {:ok, bytes} <- File.read(path),
         true <- Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) == sha256 do
      {:ok, bytes}
    else
      _missing_or_changed -> {:error, {:cache_read_failed, Path.basename(path)}}
    end
  end
end
