# Writes a version 2 precise-interpolant store with sidereon 4.3.0 and records
# the G01 states that 4.3.0 reads back from it.
#
# Run from the root of a sidereon v4.3.0 source tree (its `sidereon-core` pin is
# `=4.3.0`), building the NIF from source:
#
#     SIDEREON_BUILD=1 MIX_ENV=test mix run <this file> \
#       <tree>/test/fixtures/sp3/store_v2/g01_quadratic_clock.sp3 <output dir>
#
# The product carries one 900 s G01 clock arc of eleven nodes with clocks of
# 123.456789 + 0.5 i^2 microseconds. Its intervals are equal, so a 4.4.0 reader
# keeps the stored cubic clock coefficients of this arc rather than refitting
# them. The output directory receives `g01_quadratic_clock_v2.store` and
# `g01_quadratic_clock_v2.json`. Floats in the JSON are IEEE 754 binary64 bit
# patterns in big-endian hexadecimal.

alias Sidereon.GNSS.PreciseEphemeris.Interpolant
alias Sidereon.GNSS.SP3

[sp3_path, out_dir] = System.argv()

sp3_text = File.read!(sp3_path)
{:ok, sp3} = SP3.parse(sp3_text)
{:ok, bytes} = Interpolant.artifact_bytes(sp3)
<<_::binary-size(8), store_version::little-16, _::binary>> = bytes
{:ok, store} = Interpolant.open(bytes)
[first | _] = SP3.epochs_j2000_seconds(sp3)

offsets_s = [-1.0, 0.0, 450.0, 4050.0, 8550.0]
epochs = Enum.map(offsets_s, &(first + &1))

{:ok, batch} =
  Interpolant.states_at_j2000_s(store, List.duplicate("G01", length(epochs)), epochs)

bits = fn
  value when is_float(value) -> Base.encode16(<<value::float-64>>, case: :lower)
  value -> value
end

queries =
  [offsets_s, epochs, batch.statuses, batch.clocks_s, batch.positions_ecef_m]
  |> Enum.zip()
  |> Enum.map(fn {offset, epoch, status, clock, {x, y, z}} ->
    %{
      offset_from_first_epoch_s: offset,
      epoch_j2000_s: bits.(epoch),
      status: status,
      clock_s: bits.(clock),
      position_ecef_m: Enum.map([x, y, z], bits)
    }
  end)

[_, core_version] = Regex.run(~r/name = "sidereon-core"\nversion = "([^"]+)"/, File.read!("Cargo.lock"))
sha256 = &Base.encode16(:crypto.hash(:sha256, &1), case: :lower)

fixture = %{
  writer: %{
    sidereon: to_string(Application.spec(:sidereon, :vsn)),
    sidereon_core: core_version,
    elixir: System.version(),
    otp: System.otp_release()
  },
  sp3: %{file: Path.basename(sp3_path), sha256: sha256.(sp3_text)},
  store: %{
    file: "g01_quadratic_clock_v2.store",
    version: store_version,
    sha256: sha256.(bytes),
    byte_len: byte_size(bytes)
  },
  satellite: "G01",
  queries: queries
}

# Sort object keys so the JSON does not depend on the runtime's map order.
sorted = fn
  sorted, map when is_map(map) ->
    map
    |> Enum.sort_by(fn {key, _} -> to_string(key) end)
    |> Enum.map(fn {key, value} -> {key, sorted.(sorted, value)} end)
    |> Jason.OrderedObject.new()

  sorted, list when is_list(list) ->
    Enum.map(list, &sorted.(sorted, &1))

  _sorted, value ->
    value
end

File.mkdir_p!(out_dir)
File.write!(Path.join(out_dir, fixture.store.file), bytes)

File.write!(
  Path.join(out_dir, "g01_quadratic_clock_v2.json"),
  Jason.encode!(sorted.(sorted, fixture), pretty: true) <> "\n"
)
