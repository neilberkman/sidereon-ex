# Collision Probability

Sidereon provides tools for assessing the risk of close approaches (conjunctions) between space objects. It supports the CCSDS Conjunction Data Message (CDM) standard and implements analytical and numerical methods for computing the probability of collision (Pc).

## The Conjunction Data Message (CDM)

The CDM is a CCSDS standard for communicating conjunction risk. It contains the states, covariances, and metadata for two objects at the predicted Time of Closest Approach (TCA).

```elixir
{:ok, cdm} = Sidereon.CCSDS.CDM.parse(kvn_string)

cdm.tca                    # ~U[2026-04-10 12:34:56.789Z]
cdm.miss_distance_m        # 1250.0
cdm.collision_probability  # 1.23e-06
```

## Computing Pc

To compute Pc from a CDM, we first convert it to collision parameters. The hard-body
radius comes from the message or, if the message has none, from `:hard_body_radius_m`:

```elixir
{:ok, params} = Sidereon.CCSDS.CDM.to_collision_params(cdm, hard_body_radius_m: 20.0)

# Compute Pc using the default method, the one-dimensional integral of Alfano
{:ok, result} = Sidereon.Collision.probability(params)
result.pc  #=> 1.23e-06
```

### Methods

Sidereon supports multiple methods for Pc calculation:

1.  `:alfano_2005` (default): The probability over the hard-body circle as a one-dimensional integral (Alfano 2005).
2.  `:equal_area`: The 2D Foster method using an equal-area square approximation. It has the lowest cost.
3.  `:numerical`: Direct numerical integration of the 2D Gaussian over the hard-body radius circle. Use it when a direct integral over the circle is preferred.

```elixir
{:ok, result} = Sidereon.Collision.probability(params, method: :numerical)
```

## Catalog Screening

When managing a constellation, you need to screen thousands of pairs for potential risk. `Sidereon.Conjunction.screen_states/2` takes the state vectors of all objects at one epoch,
and `Sidereon.Conjunction.screen_tca_catalog_parallel/5` searches a time window with the
element sets.

```elixir
# objects is a list of maps with :position_km, :velocity_km_s, :covariance_km2 and
# :hard_body_radius_km
{:ok, pairs} = Sidereon.Conjunction.screen_states(objects, miss_threshold_km: 10.0)

# The pairs are sorted by decreasing Pc. A pair without a probability has the reason in
# :error.
for %{collision: %{pc: pc}} = pair <- pairs do
  IO.puts("Risk: #{pc} | Miss: #{pair.miss_km} km")
end
```

## Frames and Covariances

Sidereon handles the complex frame transforms required for collision analysis, including:
- **RTN (Radial, Transverse, Normal)** to **ECI (Earth-Centered Inertial)** covariance transforms.
- Construction of the **Encounter Frame** (centered at TCA, axes aligned with relative velocity and miss vector).
- Projection of the 3D covariance into the 2D **Encounter Plane**.

These primitives are available in `Sidereon.Covariance` and `Sidereon.Encounter`.
