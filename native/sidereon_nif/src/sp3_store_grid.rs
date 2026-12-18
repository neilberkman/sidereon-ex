use sidereon_core::astro::time::j2000_seconds_from_split;
use sidereon_core::astro::time::model::{Instant, InstantRepr, TimeScale};
use sidereon_core::ephemeris::{MmapPreciseEphemerisInterpolant, Sp3};

use crate::sp3::{
    civil_node_seconds, grid_tick_j2000_seconds, instant_split, scalar_coverage,
    stored_civil_epoch, uses_civil_grid,
};

#[derive(Clone, Default)]
pub(crate) struct ScalarGrid {
    pub(crate) civil_epochs: Vec<Instant>,
    scalar_bounds: Option<(f64, f64)>,
}

impl ScalarGrid {
    pub(crate) fn from_sp3(sp3: &Sp3) -> Self {
        Self {
            civil_epochs: if uses_civil_grid(sp3.header.time_scale) {
                sp3.epochs.clone()
            } else {
                Vec::new()
            },
            scalar_bounds: scalar_coverage(sp3, false),
        }
    }

    pub(crate) fn from_samples(mut epochs: Vec<Instant>) -> Self {
        let Some(first) = epochs.first() else {
            return Self::default();
        };
        if uses_civil_grid(first.scale) {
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
            Self::from_civil_epochs(epochs)
        } else {
            let seconds = epochs.iter().map(source_seconds);
            Self {
                civil_epochs: Vec::new(),
                scalar_bounds: seconds.fold(None, |bounds, seconds| {
                    Some(
                        bounds.map_or((seconds, seconds), |(first, last): (f64, f64)| {
                            (first.min(seconds), last.max(seconds))
                        }),
                    )
                }),
            }
        }
    }

    fn from_civil_epochs(civil_epochs: Vec<Instant>) -> Self {
        let scalar_bounds = endpoints(&civil_epochs, source_seconds);
        Self {
            civil_epochs,
            scalar_bounds,
        }
    }

    pub(crate) fn coverage(&self, civil_grid: bool) -> Option<(f64, f64)> {
        if civil_grid && !self.civil_epochs.is_empty() {
            endpoints(&self.civil_epochs, civil_node_seconds)
        } else {
            self.scalar_bounds
        }
    }

    pub(crate) fn from_store(store: &MmapPreciseEphemerisInterpolant<'_>) -> Self {
        read_store_grid(store.as_bytes(), store.time_scale()).unwrap_or_default()
    }
}

fn endpoints<T>(nodes: &[T], seconds: impl Fn(&T) -> f64) -> Option<(f64, f64)> {
    Some((seconds(nodes.first()?), seconds(nodes.last()?)))
}

fn source_seconds(epoch: &Instant) -> f64 {
    match epoch.repr {
        InstantRepr::Nanos(ns) => {
            const NANOS_PER_SECOND: i128 = 1_000_000_000;
            let whole = ns.div_euclid(NANOS_PER_SECOND) as f64;
            let fraction = ns.rem_euclid(NANOS_PER_SECOND) as f64 / 1.0e9;
            whole + fraction
        }
        InstantRepr::JulianDate(split) => {
            if uses_civil_grid(epoch.scale) && split.fraction < 0.0 {
                j2000_seconds_from_split(split.jd_whole, 0.0)
            } else if let Some(seconds) = grid_tick_j2000_seconds(split) {
                seconds
            } else {
                j2000_seconds_from_split(split.jd_whole, split.fraction)
            }
        }
    }
}

// The core reader validates the store before this reads the shared product
// epoch table. Versions 5 and 6 use the continuous UTC/GLO axis. Versions 1
// and 2 contain only per-satellite arcs.
fn read_store_grid(bytes: &[u8], scale: TimeScale) -> Option<ScalarGrid> {
    let version = u16::from_le_bytes(read(bytes, 8)?);
    let civil = uses_civil_grid(scale);
    if !(3..=6).contains(&version) || (civil && version < 5) {
        return None;
    }

    const SATELLITE_INDEX_ENTRY_BYTES: usize = 96;
    let satellites = u32::from_le_bytes(read(bytes, 12)?) as usize;
    let index_offset = read_offset(bytes, 16)?;
    let header = index_offset + satellites * SATELLITE_INDEX_ENTRY_BYTES;
    let count = u32::from_le_bytes(read(bytes, header)?) as usize;
    let whole_offset = read_offset(bytes, header + 8)?;
    let fraction_offset = read_offset(bytes, header + 16)?;
    let epoch = |index: usize| {
        let whole = i64::from_le_bytes(read(bytes, whole_offset + 8 * index)?);
        let fraction = f64::from_le_bytes(read(bytes, fraction_offset + 8 * index)?);
        Some((whole, fraction))
    };

    if civil {
        let mut civil_epochs = Vec::with_capacity(count);
        let mut first = None;
        let mut last = None;
        for index in 0..count {
            let (whole, fraction) = epoch(index)?;
            let (civil_epoch, seconds) = stored_civil_epoch(scale, whole, fraction)?;
            first.get_or_insert(seconds);
            last = Some(seconds);
            civil_epochs.push(civil_epoch);
        }
        Some(ScalarGrid {
            civil_epochs,
            scalar_bounds: first.zip(last),
        })
    } else {
        let seconds = |index| epoch(index).map(|(whole, fraction)| whole as f64 + fraction);
        Some(ScalarGrid {
            civil_epochs: Vec::new(),
            scalar_bounds: Some((seconds(0)?, seconds(count.checked_sub(1)?)?)),
        })
    }
}

fn read_offset(bytes: &[u8], offset: usize) -> Option<usize> {
    usize::try_from(u64::from_le_bytes(read(bytes, offset)?)).ok()
}

fn read<const N: usize>(bytes: &[u8], offset: usize) -> Option<[u8; N]> {
    bytes.get(offset..offset.checked_add(N)?)?.try_into().ok()
}
