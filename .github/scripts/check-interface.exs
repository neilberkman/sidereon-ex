# Compares interface/coverage.tsv with the features of the engine that the native
# Cargo.toml pins (or of the crate in SIDEREON_CORE_DIR) and with the public functions
# of this package:
#
#     MIX_ENV=test mix run --no-start .github/scripts/check-interface.exs
{problems, count} = Sidereon.Interface.Coverage.check()

Enum.each(problems, &IO.puts(:stderr, &1))
if problems != [], do: exit({:shutdown, 1})
IO.puts("interface/coverage.tsv covers the #{count} features of the engine")
