use sidereon_core::astro::time::model::Instant;
use sidereon_core::ephemeris::MmapPreciseEphemerisInterpolant;

use crate::sp3::{civil_node_seconds, instant_split, uses_civil_grid};

/// The epochs of a sample series on the civil UTC or GLO grid, ascending. Empty in the
/// other time scales, whose epochs have no label of their own.
pub(crate) fn sample_epochs(mut epochs: Vec<Instant>) -> Vec<Instant> {
    if !epochs
        .first()
        .is_some_and(|first| uses_civil_grid(first.scale))
    {
        return Vec::new();
    }
    epochs.sort_unstable_by(|a, b| {
        civil_node_seconds(a)
            .total_cmp(&civil_node_seconds(b))
            .then_with(|| {
                let (a_day, a_fraction) = instant_split(a);
                let (b_day, b_fraction) = instant_split(b);
                a_day
                    .total_cmp(&b_day)
                    .then(a_fraction.total_cmp(&b_fraction))
            })
    });
    epochs.dedup_by(|a, b| a == b);
    epochs
}

/// The same of a store. Older versions hold no epoch list of the product.
pub(crate) fn store_epochs(store: &MmapPreciseEphemerisInterpolant<'_>) -> Vec<Instant> {
    if uses_civil_grid(store.time_scale()) {
        store.product_epochs().unwrap_or_default()
    } else {
        Vec::new()
    }
}
