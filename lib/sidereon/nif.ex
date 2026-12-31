checksum_file = Path.expand("../../checksum-Elixir.Sidereon.NIF.exs", __DIR__)
version = Mix.Project.config()[:version]
source_checkout? = File.exists?(Path.expand("../../.git", __DIR__))

checksum_current? =
  File.exists?(checksum_file) and
    checksum_file |> File.read!() |> String.contains?("-v#{version}-")

# Consumers (no .git, checksum matching this version) download the precompiled
# NIF; a source checkout, a stale/missing checksum, or SIDEREON_BUILD forces a
# local build from source (requires a Rust toolchain).
force_build =
  System.get_env("SIDEREON_BUILD") in ["1", "true"] or source_checkout? or not checksum_current?

force_build_all =
  Application.compile_env(
    :rustler_precompiled,
    :force_build_all,
    System.get_env("RUSTLER_PRECOMPILED_FORCE_BUILD_ALL") in ["1", "true"]
  )

rustler_compile_config = Application.compile_env(:sidereon, Sidereon.NIF, [])
rustler_crate = Keyword.get(rustler_compile_config, :crate) || "sidereon_nif"

rustler_crate_path =
  Keyword.get(rustler_compile_config, :path, "native/#{rustler_crate}")
  |> Path.expand()

# RustlerPrecompiled applies force_build_all before selecting its source-build
# branch, and its config also forces `dev` prereleases. Mirror those exact
# selection inputs so every real Rust compilation is guarded before Rustler's
# unguarded metadata call.
source_build? = force_build || force_build_all || "dev" in Version.parse!(version).pre

rustler_features =
  if Mix.env() == :test, do: ["exact-cache-test-failpoints"], else: []

artifact_triple =
  :erlang.system_info(:system_architecture)
  |> to_string()
  |> case do
    arch -> arch
  end

# The :portable variant of the glibc Linux targets is zig-linked against a
# glibc 2.17 floor, so the artifact is self-contained on old-glibc hosts and
# in zig-based packaging pipelines (e.g. Burrito). Opt in at compile time
# with SIDEREON_PORTABLE_NIF=1 or `config :sidereon, portable_nif: true`.
# The musl targets are already self-contained and have no variant.
portable? = fn _config ->
  System.get_env("SIDEREON_PORTABLE_NIF") in ["1", "true"] or
    Application.get_env(:sidereon, :portable_nif, false) == true
end

linux_gnu_variants = [portable: portable?]

defmodule Sidereon.NIF do
  @moduledoc false

  use Sidereon.NIF.SourceLock, crate_path: rustler_crate_path, enabled: source_build?

  use RustlerPrecompiled,
    otp_app: :sidereon,
    crate: "sidereon_nif",
    features: rustler_features,
    base_url: "https://github.com/neilberkman/sidereon-ex/releases/download/v#{version}",
    force_build: force_build,
    nif_versions: ["2.15"],
    targets: [
      "aarch64-apple-darwin",
      "aarch64-unknown-linux-gnu",
      "aarch64-unknown-linux-musl",
      "x86_64-apple-darwin",
      "x86_64-pc-windows-msvc",
      "x86_64-unknown-linux-gnu",
      "x86_64-unknown-linux-musl"
    ],
    variants: %{
      "x86_64-unknown-linux-gnu" => linux_gnu_variants,
      "aarch64-unknown-linux-gnu" => linux_gnu_variants
    },
    version: version

  @sidereon_artifact_triple artifact_triple

  # RustlerPrecompiled selects its artifact from the *build host's* target
  # triple, not from the artifact the user is ultimately producing. A glibc
  # build host that packages a musl output - an Alpine image, a self-extracting
  # release, Nerves firmware - resolves to the gnu triple, downloads that .so,
  # and packages it. Nothing fails during the build. It fails later, on the
  # target machine, as an opaque `load_nif` error that reads like "this library
  # is broken" rather than "my build host had the wrong libc".
  #
  # Override the generated on_load so that failure names its own cause and the
  # fix. This cannot prevent the mismatch - by the time the module loads, the
  # wrong artifact is already packaged - but it converts an unexplained crash
  # into a one-line remedy.
  @doc false
  def __sidereon_load_diagnosis__(reason \\ :nif_not_loaded) do
    artifact_libc = if String.contains?(@sidereon_artifact_triple, "musl"), do: :musl, else: :gnu
    system_libc = __sidereon_system_libc__()

    if system_libc != :unknown and system_libc != artifact_libc do
      Enum.join(
        [
          "sidereon's precompiled NIF does not match this system's C library.",
          "The artifact packaged for this build targets #{artifact_libc} " <>
            "(#{@sidereon_artifact_triple}), but this machine runs #{system_libc}.",
          "This normally means the machine that COMPILED the project used a " <>
            "different C library than the machine RUNNING it - for example a " <>
            "Debian/Ubuntu build host producing an Alpine image, a " <>
            "self-extracting release, or Nerves firmware. RustlerPrecompiled " <>
            "selects its artifact from the build host, so the mismatch produces " <>
            "no error at build time.",
          "Fix: build the NIF from source on a host matching the target by " <>
            "setting SIDEREON_BUILD=1 and adding " <>
            "{:rustler, \">= 0.0.0\", optional: true} to your deps. See the " <>
            "\"musl and cross-libc packaging\" section of the README.",
          "Underlying load error: #{inspect(reason)}"
        ],
        "\n\n"
      )
    else
      reason
    end
  end

  @doc false
  def __sidereon_system_libc__ do
    cond do
      Path.wildcard("/lib/ld-musl-*.so.1") != [] -> :musl
      Path.wildcard("/lib*/libc.so.6") != [] -> :gnu
      Path.wildcard("/lib/*-linux-gnu/libc.so.6") != [] -> :gnu
      true -> :unknown
    end
  end

  def propagate_relative(_initial, _dt_seconds, _options), do: :erlang.nif_error(:nif_not_loaded)

  def predict_passes(
        _tle_map,
        _station_latitude_deg,
        _station_longitude_deg,
        _station_altitude_m,
        _start_datetime,
        _end_datetime,
        _min_elevation_deg,
        _step_seconds,
        _opsmode
      ), do: :erlang.nif_error(:nif_not_loaded)

  def predict_passes_with_options(
        _tle_map,
        _station_latitude_deg,
        _station_longitude_deg,
        _station_altitude_m,
        _start_datetime,
        _end_datetime,
        _min_elevation_deg,
        _elevation_mask_deg,
        _step_seconds,
        _time_tolerance_seconds,
        _opsmode
      ), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_visible(
        _tle_maps,
        _station_latitude_deg,
        _station_longitude_deg,
        _station_altitude_m,
        _datetime_tuple,
        _min_elevation_deg,
        _opsmode,
        _validity
      ), do: :erlang.nif_error(:nif_not_loaded)

  def ground_track(_tle_map, _datetimes, _opsmode, _validity), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_look_angle_arcs_detailed(
        _tle_maps,
        _station_latitude_deg,
        _station_longitude_deg,
        _station_altitude_m,
        _datetimes,
        _opsmode,
        _validity
      ), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_ground_tracks_detailed(_tle_maps, _datetimes, _opsmode, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def constellation_passes_detailed(
        _tle_maps,
        _station_latitude_deg,
        _station_longitude_deg,
        _station_altitude_m,
        _start_datetime,
        _end_datetime,
        _min_elevation_deg,
        _step_seconds,
        _opsmode
      ), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_passes_detailed_with_options(
        _tle_maps,
        _station_latitude_deg,
        _station_longitude_deg,
        _station_altitude_m,
        _start_datetime,
        _end_datetime,
        _min_elevation_deg,
        _elevation_mask_deg,
        _step_seconds,
        _time_tolerance_seconds,
        _opsmode
      ), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_passes(
        _tle_maps,
        _station_latitude_deg,
        _station_longitude_deg,
        _station_altitude_m,
        _start_datetime,
        _end_datetime,
        _min_elevation_deg,
        _step_seconds,
        _opsmode
      ), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_passes_with_options(
        _tle_maps,
        _station_latitude_deg,
        _station_longitude_deg,
        _station_altitude_m,
        _start_datetime,
        _end_datetime,
        _min_elevation_deg,
        _elevation_mask_deg,
        _step_seconds,
        _time_tolerance_seconds,
        _opsmode
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tle_look_angle(
        _tle_map,
        _station_latitude_deg,
        _station_longitude_deg,
        _station_altitude_m,
        _datetime_tuple,
        _opsmode
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tle_parse(_line1, _line2, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def tle_to_element_set(_fields), do: :erlang.nif_error(:nif_not_loaded)

  def tle_encode(_fields), do: :erlang.nif_error(:nif_not_loaded)

  def parse_tle_file(_text, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def cdm_parse_kvn(_text), do: :erlang.nif_error(:nif_not_loaded)

  def cdm_encode_kvn(_fields), do: :erlang.nif_error(:nif_not_loaded)

  def cdm_parse_xml(_text), do: :erlang.nif_error(:nif_not_loaded)

  def cdm_encode_xml(_fields), do: :erlang.nif_error(:nif_not_loaded)

  def omm_to_element_set(_fields), do: :erlang.nif_error(:nif_not_loaded)
  def omm_parse_kvn(_text), do: :erlang.nif_error(:nif_not_loaded)

  def omm_parse_xml(_text), do: :erlang.nif_error(:nif_not_loaded)

  def omm_parse_xml_all(_text), do: :erlang.nif_error(:nif_not_loaded)

  def omm_parse_json(_text), do: :erlang.nif_error(:nif_not_loaded)

  def omm_parse_json_array(_text), do: :erlang.nif_error(:nif_not_loaded)

  def omm_parse_xml_all_with_spans(_text), do: :erlang.nif_error(:nif_not_loaded)

  def omm_parse_json_array_with_spans(_text), do: :erlang.nif_error(:nif_not_loaded)

  def omm_parse_csv_array_with_spans(_text), do: :erlang.nif_error(:nif_not_loaded)

  def omm_encode_kvn(_fields), do: :erlang.nif_error(:nif_not_loaded)

  def omm_encode_xml(_fields), do: :erlang.nif_error(:nif_not_loaded)

  def omm_encode_kvn_lenient(_fields), do: :erlang.nif_error(:nif_not_loaded)

  def omm_encode_xml_lenient(_fields), do: :erlang.nif_error(:nif_not_loaded)

  def omm_from_tle(_fields, _object_name), do: :erlang.nif_error(:nif_not_loaded)

  def omm_with_ccsds_header(_fields, _version, _creation_date, _originator), do: :erlang.nif_error(:nif_not_loaded)

  def omm_encode_json(_fields), do: :erlang.nif_error(:nif_not_loaded)

  def omm_encode_json_discarding_comments(_fields), do: :erlang.nif_error(:nif_not_loaded)

  def omm_encode_array(_records, _format, _discard_comments), do: :erlang.nif_error(:nif_not_loaded)

  def oem_parse_kvn(_text), do: :erlang.nif_error(:nif_not_loaded)

  def oem_parse_xml(_text), do: :erlang.nif_error(:nif_not_loaded)

  def oem_encode_kvn(_fields), do: :erlang.nif_error(:nif_not_loaded)

  def oem_encode_xml(_fields), do: :erlang.nif_error(:nif_not_loaded)

  def opm_parse_kvn(_text), do: :erlang.nif_error(:nif_not_loaded)

  def opm_parse_xml(_text), do: :erlang.nif_error(:nif_not_loaded)

  def opm_encode_kvn(_fields), do: :erlang.nif_error(:nif_not_loaded)

  def opm_encode_xml(_fields), do: :erlang.nif_error(:nif_not_loaded)

  def tdm_parse_kvn(_text), do: :erlang.nif_error(:nif_not_loaded)

  def tdm_encode_kvn(_fields), do: :erlang.nif_error(:nif_not_loaded)

  def tdm_parse_kvn_with_policy(_text, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def tdm_encode_kvn_with_policy(_fields, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def tdm_metadata_from_raw(_fields, _comments), do: :erlang.nif_error(:nif_not_loaded)

  def tdm_metadata_from_raw_with_policy(_fields, _comments, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def tdm_metadata_replace_raw(_current, _fields, _comments), do: :erlang.nif_error(:nif_not_loaded)

  def tdm_metadata_replace_raw_with_policy(_current, _fields, _comments, _policy),
    do: :erlang.nif_error(:nif_not_loaded)

  def tdm_metadata_get_last(_metadata, _key), do: :erlang.nif_error(:nif_not_loaded)

  def tdm_write_policy_as_read(_policy), do: :erlang.nif_error(:nif_not_loaded)

  def tdm_input_error_kind_display(_kind), do: :erlang.nif_error(:nif_not_loaded)

  def geodesic_inverse(_lat1_deg, _lon1_deg, _lat2_deg, _lon2_deg), do: :erlang.nif_error(:nif_not_loaded)

  def geodesic_direct(_lat1_deg, _lon1_deg, _azi1_deg, _s12_m), do: :erlang.nif_error(:nif_not_loaded)

  def geodesic_inverse_detailed(_lat1_deg, _lon1_deg, _lat2_deg, _lon2_deg), do: :erlang.nif_error(:nif_not_loaded)

  def geodesic_direct_detailed(_lat1_deg, _lon1_deg, _azi1_deg, _s12_m), do: :erlang.nif_error(:nif_not_loaded)

  def try_find_leap_seconds(_jd), do: :erlang.nif_error(:nif_not_loaded)

  def utc_to_tai_jd(_utc), do: :erlang.nif_error(:nif_not_loaded)

  def tai_to_utc_jd(_tai), do: :erlang.nif_error(:nif_not_loaded)

  def ocean_tide_loading_arg2(_station, _date, _fhr, _amplitudes, _phases), do: :erlang.nif_error(:nif_not_loaded)

  def geometry_try_dop_rtklib(_pairs, _mask), do: :erlang.nif_error(:nif_not_loaded)

  def ppp_filter_update(_state, _covariance, _design, _innovation, _noise), do: :erlang.nif_error(:nif_not_loaded)

  def rtklib_maxsat, do: :erlang.nif_error(:nif_not_loaded)

  def rtklib_satellite_number(_system, _prn), do: :erlang.nif_error(:nif_not_loaded)

  def rtklib_satellite_system(_sat), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_status_code(_status), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_status_from_code(_code), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_defaults, do: :erlang.nif_error(:nif_not_loaded)

  def relpos_new(_options), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_update(_filter, _observations, _rover_fix), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_valid_satellite(_filter, _satellite, _frequency), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_state(_filter), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_covariance(_filter), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_fixed_state(_filter), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_fixed_covariance(_filter), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_position_ecef_m(_filter), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_base_ecef_m(_filter), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_status(_filter), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_satellites(_filter), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_ratio(_filter), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_fix_count(_filter), do: :erlang.nif_error(:nif_not_loaded)

  def relpos_relative_epochs(_filter), do: :erlang.nif_error(:nif_not_loaded)

  def geofence_new(_vertices), do: :erlang.nif_error(:nif_not_loaded)

  def geofence_contains(_handle, _position), do: :erlang.nif_error(:nif_not_loaded)

  def geofence_distance_to_boundary(_handle, _position), do: :erlang.nif_error(:nif_not_loaded)

  def geofence_containment_probability(_handle, _position, _uncertainty, _method),
    do: :erlang.nif_error(:nif_not_loaded)

  def geofence_crossing(_handle, _positions), do: :erlang.nif_error(:nif_not_loaded)

  def geofence_crossing_probability(_handle, _samples, _enter_confidence, _leave_confidence, _method),
    do: :erlang.nif_error(:nif_not_loaded)

  def frame_catalog, do: :erlang.nif_error(:nif_not_loaded)

  def frame_catalog_entry(_from_frame, _to_frame), do: :erlang.nif_error(:nif_not_loaded)

  def frame_catalog_propagate_position(_position_m, _velocity_m_per_year, _from_epoch_year, _to_epoch_year),
    do: :erlang.nif_error(:nif_not_loaded)

  def frame_catalog_transform(_position_m, _velocity_m_per_year, _from_frame, _to_frame, _epoch_year),
    do: :erlang.nif_error(:nif_not_loaded)

  def frame_catalog_transform_from_epoch(
        _position_m,
        _velocity_m_per_year,
        _position_epoch_year,
        _from_frame,
        _to_frame,
        _transform_epoch_year
      ), do: :erlang.nif_error(:nif_not_loaded)

  def force_twobody_acceleration(_position, _velocity), do: :erlang.nif_error(:nif_not_loaded)

  def force_j2_acceleration(_position, _velocity), do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_shadow_fraction(_sat_pos, _sun_pos), do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_status(_sat_pos, _sun_pos), do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_shadow_fraction_with_model(_sat_pos, _sun_pos, _model), do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_status_with_model(_sat_pos, _sun_pos, _model), do: :erlang.nif_error(:nif_not_loaded)

  def angles_sun_angle(_sat_pos, _sun_pos), do: :erlang.nif_error(:nif_not_loaded)

  def angles_moon_angle(_sat_pos, _moon_pos), do: :erlang.nif_error(:nif_not_loaded)

  def angles_sun_elevation(_sat_pos, _sun_pos), do: :erlang.nif_error(:nif_not_loaded)

  def angles_phase_angle(_sat_pos, _sun_pos, _observer_pos), do: :erlang.nif_error(:nif_not_loaded)

  def angles_earth_angular_radius(_sat_pos), do: :erlang.nif_error(:nif_not_loaded)

  def angles_angular_separation(_a, _b), do: :erlang.nif_error(:nif_not_loaded)

  def angles_angular_separation_coords(_lon_lat_a_deg, _lon_lat_b_deg), do: :erlang.nif_error(:nif_not_loaded)

  def angles_position_angle(_lon_lat_a_deg, _lon_lat_b_deg), do: :erlang.nif_error(:nif_not_loaded)

  def angles_beta_angle(_orbit_normal, _sun), do: :erlang.nif_error(:nif_not_loaded)

  def angles_beta_angle_from_state(_r, _v, _sun), do: :erlang.nif_error(:nif_not_loaded)

  def clock_allan_estimator(_estimator, _series_kind, _samples, _tau0_s, _averaging_factors),
    do: :erlang.nif_error(:nif_not_loaded)

  def clock_compute_allan_deviations(
        _series_kind,
        _samples,
        _tau0_s,
        _estimators,
        _tau_grid_kind,
        _tau_grid_factors,
        _gap_policy_kind
      ), do: :erlang.nif_error(:nif_not_loaded)

  def clock_receiver_phase_deviations(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def clock_power_law_slope(_noise_type, _estimator), do: :erlang.nif_error(:nif_not_loaded)

  def clock_fit_power_law_noise(_adev, _mdev, _options), do: :erlang.nif_error(:nif_not_loaded)

  def sidereal_repeat_period(_system_letter), do: :erlang.nif_error(:nif_not_loaded)

  def sidereal_orbit_repeat_lag(_handle, _system_letter, _prn, _near_epoch_j2000_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def sidereal_filter_series(_series, _period_s, _options), do: :erlang.nif_error(:nif_not_loaded)

  def sidereal_periodicity_strength(_series, _candidate_periods_s, _sample_interval_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def geodetic_velocity_midas(_frame, _samples, _options), do: :erlang.nif_error(:nif_not_loaded)

  def geodetic_fit_trajectory(_frame, _samples, _model, _options), do: :erlang.nif_error(:nif_not_loaded)

  def geodetic_detect_steps(_frame, _samples, _options), do: :erlang.nif_error(:nif_not_loaded)

  def geodetic_network_field(_stations, _frame), do: :erlang.nif_error(:nif_not_loaded)

  def position_error_metrics_from_enu_covariance(_covariance), do: :erlang.nif_error(:nif_not_loaded)

  def position_error_metrics_from_ecef_covariance(_covariance, _receiver), do: :erlang.nif_error(:nif_not_loaded)

  def position_error_metrics_from_position_covariance(_covariance_ecef_m2, _covariance_enu_m2),
    do: :erlang.nif_error(:nif_not_loaded)

  def position_error_metrics_error_ellipse_from_enu_covariance(_covariance), do: :erlang.nif_error(:nif_not_loaded)

  def position_error_metrics_horizontal_radius_at(_covariance, _probability), do: :erlang.nif_error(:nif_not_loaded)

  def position_error_metrics_spherical_radius_at(_covariance, _probability), do: :erlang.nif_error(:nif_not_loaded)

  def position_error_metrics_vertical_radius_at(_sigma_u_m2, _probability), do: :erlang.nif_error(:nif_not_loaded)

  def position_error_metrics_from_kinematic_solution(_position_m, _position_covariance_m2),
    do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_tdb_orientation_handle(_tdb_seconds, _mode), do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_sp3_precise_orbit_with_validity(_handle, _system_letter, _prn, _options, _mode),
    do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_sp3_precise_orbit_with_initial_state_with_validity(
        _handle,
        _system_letter,
        _prn,
        _initial_state,
        _options,
        _mode
      ), do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_sp3_precise_orbits_with_validity(_handle, _satellites, _options, _mode),
    do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_all_sp3_precise_orbits_with_validity(_handle, _options, _mode), do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_sp3_ecef_precise_orbit_with_validity(
        _handle,
        _system_letter,
        _prn,
        _options,
        _mode,
        _orientation_provider
      ), do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_sp3_ecef_precise_orbits_with_validity(_handle, _satellites, _options, _mode, _orientation_provider),
    do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_all_sp3_ecef_precise_orbits_with_validity(_handle, _options, _mode, _orientation_provider),
    do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_precise_ephemeris_sample_orbit_with_validity(_samples, _system_letter, _prn, _options, _mode),
    do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_precise_ephemeris_sample_orbit_with_initial_state_with_validity(
        _samples,
        _system_letter,
        _prn,
        _initial_state,
        _options,
        _mode
      ), do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_precise_ephemeris_sample_orbits_with_validity(_samples, _satellites, _options, _mode),
    do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_precise_ephemeris_state_sample_orbit_with_validity(_samples, _system_letter, _prn, _options, _mode),
    do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_precise_ephemeris_state_sample_orbits_with_validity(_samples, _satellites, _options, _mode),
    do: :erlang.nif_error(:nif_not_loaded)

  def araim_add_v3_0(_system, _elevation, _ura, _ure, _bias, _p_sat), do: :erlang.nif_error(:nif_not_loaded)

  def araim_lpv_200_allocation, do: :erlang.nif_error(:nif_not_loaded)

  def araim_line_of_sight_from_az_el_deg(_azimuth_deg, _elevation_deg, _receiver),
    do: :erlang.nif_error(:nif_not_loaded)

  def araim_solve(_rows, _receiver, _clock_systems, _constellations, _satellites, _allocation),
    do: :erlang.nif_error(:nif_not_loaded)

  def reliability_default_options, do: :erlang.nif_error(:nif_not_loaded)

  def reliability_wtest_noncentrality(_alpha, _power), do: :erlang.nif_error(:nif_not_loaded)

  def reliability_design(_rows, _options), do: :erlang.nif_error(:nif_not_loaded)

  def reliability_araim(_rows, _receiver, _clock_systems, _constellations, _satellites, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def rf_fspl(_distance_km, _frequency_mhz), do: :erlang.nif_error(:nif_not_loaded)

  def rf_fspl_batch(_distances_km, _frequency_mhz), do: :erlang.nif_error(:nif_not_loaded)

  def rf_eirp(_tx_power_dbm, _tx_antenna_gain_dbi), do: :erlang.nif_error(:nif_not_loaded)

  def rf_cn0(_eirp_dbw, _fspl_db, _receiver_gt_dbk, _other_losses_db), do: :erlang.nif_error(:nif_not_loaded)

  def rf_link_margin(_eirp_dbw, _fspl_db, _receiver_gt_dbk, _other_losses_db, _required_cn0_dbhz),
    do: :erlang.nif_error(:nif_not_loaded)

  def rf_link_margin_batch(_budgets), do: :erlang.nif_error(:nif_not_loaded)

  def rf_wavelength(_frequency_hz), do: :erlang.nif_error(:nif_not_loaded)

  def rf_dish_gain(_diameter_m, _frequency_hz, _efficiency), do: :erlang.nif_error(:nif_not_loaded)

  def covariance_rtn_to_eci(_cov_rtn, _r, _v), do: :erlang.nif_error(:nif_not_loaded)

  def covariance_positive_semidefinite(_m), do: :erlang.nif_error(:nif_not_loaded)

  def covariance_symmetric(_m), do: :erlang.nif_error(:nif_not_loaded)

  def covariance6_from_diagonal(_diagonal), do: :erlang.nif_error(:nif_not_loaded)

  def covariance6_validate(_matrix), do: :erlang.nif_error(:nif_not_loaded)

  def covariance6_rtn_to_eci(_matrix, _state), do: :erlang.nif_error(:nif_not_loaded)

  def covariance6_eci_to_rtn(_matrix, _state), do: :erlang.nif_error(:nif_not_loaded)

  def covariance6_km_to_m(_matrix), do: :erlang.nif_error(:nif_not_loaded)

  def covariance6_m_to_km(_matrix), do: :erlang.nif_error(:nif_not_loaded)

  def covariance6_interpolate_psd(_a, _b, _u), do: :erlang.nif_error(:nif_not_loaded)

  def covariance6_transport_segments(_matrix, _segments, _options), do: :erlang.nif_error(:nif_not_loaded)

  def propagate_covariance(_initial_state, _covariance, _epochs, _options), do: :erlang.nif_error(:nif_not_loaded)

  def encounter_frame(_r1, _v1, _r2, _v2), do: :erlang.nif_error(:nif_not_loaded)

  def encounter_plane_covariance(_x_hat, _z_hat, _cov), do: :erlang.nif_error(:nif_not_loaded)

  def collision_probability(_r1, _v1, _cov1, _r2, _v2, _cov2, _hbr, _method), do: :erlang.nif_error(:nif_not_loaded)

  def coverage_try_visible_mask(_grid, _threshold), do: :erlang.nif_error(:nif_not_loaded)
  def coverage_try_access_counts(_grid, _threshold), do: :erlang.nif_error(:nif_not_loaded)
  def coverage_station_coverage(_grid, _threshold), do: :erlang.nif_error(:nif_not_loaded)

  def coverage_look_angles(_tle_maps, _stations, _datetime_tuple), do: :erlang.nif_error(:nif_not_loaded)

  def coverage_look_angles_detailed(_tle_maps, _stations, _datetime_tuple, _opsmode, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def teme_to_gcrs(_x, _y, _z, _vx, _vy, _vz, _datetime, _skyfield_compat), do: :erlang.nif_error(:nif_not_loaded)

  def gcrs_to_itrs(_x, _y, _z, _datetime, _skyfield_compat), do: :erlang.nif_error(:nif_not_loaded)

  def itrs_to_gcrs(_x, _y, _z, _datetime), do: :erlang.nif_error(:nif_not_loaded)

  def itrs_to_geodetic(_x, _y, _z), do: :erlang.nif_error(:nif_not_loaded)

  def geodetic_to_itrs(_latitude_deg, _longitude_deg, _altitude_km), do: :erlang.nif_error(:nif_not_loaded)

  def gcrs_to_topocentric(_sat_x, _sat_y, _sat_z, _lat, _lon, _alt, _datetime, _skyfield_compat),
    do: :erlang.nif_error(:nif_not_loaded)

  def atmosphere_density(_lat, _lon, _alt, _year, _doy, _sec, _f107, _f107a, _ap),
    do: :erlang.nif_error(:nif_not_loaded)

  def atmosphere_density_with_ap_array(_lat, _lon, _alt, _year, _doy, _sec, _f107, _f107a, _ap, _ap_array),
    do: :erlang.nif_error(:nif_not_loaded)

  def drag_space_weather_default, do: :erlang.nif_error(:nif_not_loaded)

  def drag_parameters_from_area_mass(_cd, _area_m2, _mass_kg, _space_weather, _cutoff_altitude_km),
    do: :erlang.nif_error(:nif_not_loaded)

  def drag_parameters_from_bc_factor(_bc_factor_m2_kg, _space_weather, _cutoff_altitude_km),
    do: :erlang.nif_error(:nif_not_loaded)

  def drag_parameters_from_ballistic_coefficient(_bc_kg_m2, _space_weather, _cutoff_altitude_km),
    do: :erlang.nif_error(:nif_not_loaded)

  def drag_force_acceleration(_params, _state), do: :erlang.nif_error(:nif_not_loaded)

  def drag_estimate_decay(_state, _params, _options), do: :erlang.nif_error(:nif_not_loaded)

  def drag_estimate_decay_with_space_weather_table(_state, _params, _options, _table, _policy),
    do: :erlang.nif_error(:nif_not_loaded)

  def spk_load(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def spk_internal_name(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def spk_segments(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def spk_state(_handle, _target, _center, _et), do: :erlang.nif_error(:nif_not_loaded)

  def j2000_seconds_from_split(_jd_whole, _jd_fraction), do: :erlang.nif_error(:nif_not_loaded)

  def utc_to_tdb_jd(_year, _month, _day, _hour, _minute, _second), do: :erlang.nif_error(:nif_not_loaded)

  def utc_to_tdb_jd_split(_year, _month, _day, _hour, _minute, _second), do: :erlang.nif_error(:nif_not_loaded)

  def doppler_shift(
        _sat_x,
        _sat_y,
        _sat_z,
        _sat_vx,
        _sat_vy,
        _sat_vz,
        _station_lat_deg,
        _station_lon_deg,
        _station_alt_km,
        _datetime_tuple,
        _frequency_hz
      ), do: :erlang.nif_error(:nif_not_loaded)

  def sun_moon_ecef(_datetime_tuple), do: :erlang.nif_error(:nif_not_loaded)

  def sun_moon_eci_batch(_epochs_unix_us), do: :erlang.nif_error(:nif_not_loaded)

  def solid_earth_tide(_sta_x, _sta_y, _sta_z, _year, _month, _day, _fhr, _sun, _moon, _constants),
    do: :erlang.nif_error(:nif_not_loaded)

  def station_displacement(_request), do: :erlang.nif_error(:nif_not_loaded)

  def station_displacement_batch(_requests), do: :erlang.nif_error(:nif_not_loaded)

  def inertial_normal_gravity_mps2(_lat_rad, _height_m), do: :erlang.nif_error(:nif_not_loaded)

  def inertial_gravity_ecef_mps2(_position_ecef_m), do: :erlang.nif_error(:nif_not_loaded)

  def inertial_quaternion_from_dcm(_rows), do: :erlang.nif_error(:nif_not_loaded)

  def inertial_dcm_from_quaternion(_quaternion), do: :erlang.nif_error(:nif_not_loaded)

  def inertial_yaw_pitch_roll_rad(_rows), do: :erlang.nif_error(:nif_not_loaded)
  def inertial_reorthonormalize_dcm(_rows), do: :erlang.nif_error(:nif_not_loaded)
  def inertial_rodrigues_delta_dcm(_delta_theta_rad), do: :erlang.nif_error(:nif_not_loaded)

  def inertial_gauss_markov_bias_decay(_dt_s, _tau_s), do: :erlang.nif_error(:nif_not_loaded)

  def inertial_gauss_markov_bias_variance_increment(_instability, _dt_s, _tau_s), do: :erlang.nif_error(:nif_not_loaded)

  def solid_earth_pole_tide(_sta_x, _sta_y, _sta_z, _year, _month, _day, _fhr, _xp_arcsec, _yp_arcsec),
    do: :erlang.nif_error(:nif_not_loaded)

  def ocean_tide_loading(_sta_x, _sta_y, _sta_z, _year, _month, _day, _fhr, _amplitude_m, _phase_deg),
    do: :erlang.nif_error(:nif_not_loaded)

  def antex_parse(_text), do: :erlang.nif_error(:nif_not_loaded)

  def antex_encode(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def antex_satellite_antenna(_handle, _prn, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def antex_antenna_at(_handle, _id, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def antex_frequency(_antenna, _frequency), do: :erlang.nif_error(:nif_not_loaded)

  def antex_pco(_antenna, _frequency), do: :erlang.nif_error(:nif_not_loaded)

  def antex_pcv(_antenna, _frequency, _zenith_deg, _azimuth_deg), do: :erlang.nif_error(:nif_not_loaded)

  def ppp_corrections_build(
        _handle,
        _epochs,
        _receiver_ecef_m,
        _solid_earth_tide,
        _phase_windup,
        _satellite_antenna,
        _pole_tide,
        _ocean_loading,
        _code_bias,
        _validity,
        _tide_constants
      ), do: :erlang.nif_error(:nif_not_loaded)

  def estimation_strategy_describe(_technique, _strategy), do: :erlang.nif_error(:nif_not_loaded)

  def estimation_ambiguity_policy(_solve, _ratio_threshold, _partial_min_ambiguities),
    do: :erlang.nif_error(:nif_not_loaded)

  def precise_positioning_solve_float(_source, _epoch, _initial_state, _settings),
    do: :erlang.nif_error(:nif_not_loaded)

  def precise_positioning_solve_float_epoch_with_raim(_source, _epoch, _initial_state, _settings, _raim, _exclude),
    do: :erlang.nif_error(:nif_not_loaded)

  def precise_positioning_correct_kinematic_state(
        _source,
        _correction_epochs,
        _epoch_index,
        _state,
        _covariance,
        _config,
        _tropo,
        _corrections
      ), do: :erlang.nif_error(:nif_not_loaded)

  def precise_positioning_solve_kinematic_ppp(_source, _epochs, _config, _tropo, _corrections),
    do: :erlang.nif_error(:nif_not_loaded)

  def precise_positioning_solve_velocity_least_squares(_observations, _receiver_position_m, _config),
    do: :erlang.nif_error(:nif_not_loaded)

  def pp_tec_constants, do: :erlang.nif_error(:nif_not_loaded)
  def pp_tec_config_default, do: :erlang.nif_error(:nif_not_loaded)
  def pp_tec_code_geometry_free(_observation), do: :erlang.nif_error(:nif_not_loaded)
  def pp_tec_phase_geometry_free(_observation), do: :erlang.nif_error(:nif_not_loaded)
  def pp_tec_slant_from_code(_value, _f1_hz, _f2_hz), do: :erlang.nif_error(:nif_not_loaded)
  def pp_tec_slant_from_phase(_value, _f1_hz, _f2_hz), do: :erlang.nif_error(:nif_not_loaded)
  def pp_tec_estimate_code(_observation), do: :erlang.nif_error(:nif_not_loaded)
  def pp_tec_estimate_phase(_observation), do: :erlang.nif_error(:nif_not_loaded)
  def pp_tec_mapping(_elevation_rad, _config), do: :erlang.nif_error(:nif_not_loaded)
  def pp_tec_vertical(_slant_tec_tecu, _elevation_rad, _config), do: :erlang.nif_error(:nif_not_loaded)
  def pp_tec_level(_samples, _config), do: :erlang.nif_error(:nif_not_loaded)

  def pp_tec_pierce_point(_latitude_rad, _longitude_rad, _elevation_rad, _azimuth_rad, _config),
    do: :erlang.nif_error(:nif_not_loaded)

  def pp_tec_estimate(_epochs, _config), do: :erlang.nif_error(:nif_not_loaded)

  def pp_cycle_config_default, do: :erlang.nif_error(:nif_not_loaded)
  def pp_cycle_state_default, do: :erlang.nif_error(:nif_not_loaded)
  def pp_cycle_mw(_observation), do: :erlang.nif_error(:nif_not_loaded)
  def pp_cycle_gf(_observation), do: :erlang.nif_error(:nif_not_loaded)
  def pp_cycle_update_mw(_state, _observation, _config), do: :erlang.nif_error(:nif_not_loaded)
  def pp_cycle_update_gf(_state, _observation, _time_s, _epoch, _config), do: :erlang.nif_error(:nif_not_loaded)
  def pp_cycle_detect(_epochs, _config), do: :erlang.nif_error(:nif_not_loaded)
  def pp_prep_cycle_slip_options_default, do: :erlang.nif_error(:nif_not_loaded)
  def pp_prepare_widelane(_epochs, _wide_lane, _policy, _cycle_slip), do: :erlang.nif_error(:nif_not_loaded)
  def pp_split_float_slips(_epochs, _cycle_slip), do: :erlang.nif_error(:nif_not_loaded)
  def pp_try_split_float_slips(_epochs, _cycle_slip), do: :erlang.nif_error(:nif_not_loaded)
  def pp_raim_config_default, do: :erlang.nif_error(:nif_not_loaded)
  def pp_raim_global(_residuals, _n_states, _config), do: :erlang.nif_error(:nif_not_loaded)
  def pp_raim_global_geometry(_residuals, _geometry, _config), do: :erlang.nif_error(:nif_not_loaded)
  def pp_raim_statistics(_residuals, _geometry, _config), do: :erlang.nif_error(:nif_not_loaded)
  def pp_raim_protection_weighted(_geometry, _weights, _receiver, _config), do: :erlang.nif_error(:nif_not_loaded)
  def pp_raim_fault_free_accuracy(_geometry, _weights, _receiver, _config), do: :erlang.nif_error(:nif_not_loaded)
  def pp_raim_protection(_geometry, _receiver, _config), do: :erlang.nif_error(:nif_not_loaded)
  def pp_kinematic_config_default, do: :erlang.nif_error(:nif_not_loaded)
  def pp_kinematic_predict(_state, _covariance, _dt_s, _ambiguity_ids, _config), do: :erlang.nif_error(:nif_not_loaded)

  def precise_positioning_weights_from_sigmas(_code_sigma_m, _phase_sigma_m), do: :erlang.nif_error(:nif_not_loaded)

  def precise_positioning_vmf_site_max_samples, do: :erlang.nif_error(:nif_not_loaded)
  def precise_positioning_vmf_site_single_sample_clamp_days, do: :erlang.nif_error(:nif_not_loaded)
  def precise_positioning_ppp_auto_init_strategy_default, do: :erlang.nif_error(:nif_not_loaded)
  def precise_positioning_velocity_config_default, do: :erlang.nif_error(:nif_not_loaded)
  def precise_positioning_velocity_robust_config_default, do: :erlang.nif_error(:nif_not_loaded)
  def precise_positioning_stationary_velocity_state(_position_m), do: :erlang.nif_error(:nif_not_loaded)
  def precise_positioning_predict_range_rate_m_s(_observation, _receiver), do: :erlang.nif_error(:nif_not_loaded)

  def precise_positioning_solve_ppp_float(
        _source,
        _epochs,
        _initial_state,
        _settings,
        _residual_screen,
        _strategy,
        _detailed
      ), do: :erlang.nif_error(:nif_not_loaded)

  def precise_positioning_extrapolated_sats(_source, _epochs), do: :erlang.nif_error(:nif_not_loaded)

  def precise_positioning_float_solution_round_trip(_float_solution), do: :erlang.nif_error(:nif_not_loaded)

  def precise_positioning_solve_ppp_fixed(
        _source,
        _epochs,
        _float_solution,
        _settings,
        _ambiguity,
        _strategy,
        _detailed
      ), do: :erlang.nif_error(:nif_not_loaded)

  def precise_positioning_solve_ppp_auto_init_float(
        _source,
        _epochs,
        _auto_init,
        _settings,
        _residual_screen,
        _strategy
      ), do: :erlang.nif_error(:nif_not_loaded)

  def precise_positioning_solve_ppp_auto_init_fixed(
        _source,
        _epochs,
        _auto_init,
        _settings,
        _residual_screen,
        _ambiguity,
        _strategy
      ), do: :erlang.nif_error(:nif_not_loaded)

  def iod_gibbs(_r1, _r2, _r3), do: :erlang.nif_error(:nif_not_loaded)
  def iod_hgibbs(_r1, _r2, _r3, _jd1, _jd2, _jd3), do: :erlang.nif_error(:nif_not_loaded)

  def lambert_battin(_r1, _r2, _v1, _dm, _de, _nrev, _dtsec), do: :erlang.nif_error(:nif_not_loaded)

  def tca_find_candidates(
        _primary_line1,
        _primary_line2,
        _secondary_line1,
        _secondary_line2,
        _start_whole,
        _start_fraction,
        _end_whole,
        _end_fraction,
        _coarse_step_seconds,
        _time_tolerance_seconds
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tca_find_conjunctions(
        _primary_line1,
        _primary_line2,
        _secondary_line1,
        _secondary_line2,
        _start_whole,
        _start_fraction,
        _end_whole,
        _end_fraction,
        _hard_body_radius_km,
        _method,
        _primary_covariance_km2,
        _secondary_covariance_km2,
        _coarse_step_seconds,
        _time_tolerance_seconds
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tca_collision_probability(
        _candidate,
        _hard_body_radius_km,
        _method,
        _primary_covariance_km2,
        _secondary_covariance_km2
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tca_collision_probability_propagated(_candidate, _primary, _secondary, _hard_body_radius_km, _method, _transport),
    do: :erlang.nif_error(:nif_not_loaded)

  def tca_find_conjunctions_propagated(
        _primary,
        _secondary,
        _window,
        _finder,
        _hard_body_radius_km,
        _method,
        _transport
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tca_screen_conjunctions_propagated(
        _primary,
        _secondaries,
        _window,
        _miss_distance_threshold_km,
        _finder,
        _hard_body_radius_km,
        _method,
        _transport,
        _parallel
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tca_screen_positions(_positions_km, _miss_threshold_km), do: :erlang.nif_error(:nif_not_loaded)

  def tca_screen_states(_objects, _miss_threshold_km, _pc_threshold, _method), do: :erlang.nif_error(:nif_not_loaded)

  def tca_screen_candidates(
        _primary_line1,
        _primary_line2,
        _secondaries,
        _start_whole,
        _start_fraction,
        _end_whole,
        _end_fraction,
        _miss_distance_threshold_km,
        _coarse_step_seconds,
        _time_tolerance_seconds
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tca_screen_conjunctions(
        _primary_line1,
        _primary_line2,
        _secondaries,
        _start_whole,
        _start_fraction,
        _end_whole,
        _end_fraction,
        _miss_distance_threshold_km,
        _hard_body_radius_km,
        _method,
        _primary_covariance_km2,
        _secondary_covariance_km2,
        _coarse_step_seconds,
        _time_tolerance_seconds
      ), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_parse(_bytes, _gap_threshold_factor \\ nil), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_gap_threshold_factor(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_time_scale(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def exact_epoch_from_civil(_year, _month, _day, _hour, _minute, _second), do: :erlang.nif_error(:nif_not_loaded)

  def exact_epoch_from_j2000_seconds(_seconds), do: :erlang.nif_error(:nif_not_loaded)
  def exact_epoch_fields(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def exact_epoch_seconds_since(_later, _earlier), do: :erlang.nif_error(:nif_not_loaded)
  def exact_epoch_query(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def exact_epoch_query_from_binary_j2000_seconds(_seconds), do: :erlang.nif_error(:nif_not_loaded)

  def exact_epoch_query_epoch(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def exact_epoch_query_add_binary_seconds(_handle, _seconds), do: :erlang.nif_error(:nif_not_loaded)

  def exact_epoch_query_sub_binary_seconds(_handle, _seconds), do: :erlang.nif_error(:nif_not_loaded)

  def exact_epoch_query_seconds_since(_query, _earlier), do: :erlang.nif_error(:nif_not_loaded)

  def exact_epoch_query_seconds_since_query(_query, _earlier), do: :erlang.nif_error(:nif_not_loaded)

  def exact_epoch_query_j2000_seconds(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_satellite_ids(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_epoch_count(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_declared_epoch_count(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_declared_start_j2000_seconds(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_epochs_j2000_seconds(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def sp3_civil_epochs_j2000_seconds(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_covers_epoch(_handle, _civil), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_stencil_extent(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_orbit_class_speed_bound_m_s(_orbit_class), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_check_continuity(_handle, _orbit_class, _max_speed_m_s, _residual_tolerance_m, _gap_threshold_factor \\ nil),
    do: :erlang.nif_error(:nif_not_loaded)

  def sp3_check_sample_continuity(_samples, _orbit_class, _max_speed_m_s, _residual_tolerance, _gap_threshold_factor),
    do: :erlang.nif_error(:nif_not_loaded)

  def sp3_header(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_comments(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_skipped_records(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_clock_record(_handle, _system_letter, _prn, _epoch_index), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_clock_records_at(_handle, _epoch_index), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_satellite_coverage(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_state_sample_to_inertial(_sample, _orientation), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_merge_splices_influencing(_report, _from_j2000_s, _through_j2000_s), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_continuity_verdict(
        _handle,
        _from_j2000_s,
        _through_j2000_s,
        _orbit_class,
        _max_speed_m_s,
        _residual_tolerance_m,
        _gap_threshold_factor \\ nil
      ), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_merge_continuity_verdict(_report, _from_j2000_s, _through_j2000_s), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_merge_report_omissions(_report), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_merge_report_provenance(_report), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_selected_nodes(_handle, _satellite, _from_j2000_s, _through_j2000_s), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_merge_continuity_selected_nodes(_report, _satellite, _from_j2000_s, _through_j2000_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def sp3_exact_request_new(_year, _month, _day, _issue, _span, _sample, _expected_agency),
    do: :erlang.nif_error(:nif_not_loaded)

  def sp3_exact_request_from_identity(_identity_fields), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_exact_request_fields(_request), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_exact_request_require_agency(_request, _agency), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_parse_exact(_bytes, _request, _gap_threshold_factor \\ nil), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_validate_exact(_product, _request), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_prediction_summary(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_state(_handle, _system_letter, _prn, _epoch_index), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_states_at(_handle, _epoch_index), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_to_iodata(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def sp3_to_iodata_with_rounding(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_to_iodata_with_accuracy_rounding(_handle, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_precise_ephemeris_samples(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def sp3_precise_ephemeris_accuracy_samples(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_precise_ephemeris_positioning_accuracy_samples(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_record_accuracy_codes(_handle, _system_letter, _prn, _epoch_index), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_record_accuracy(_handle, _system_letter, _prn, _epoch_index), do: :erlang.nif_error(:nif_not_loaded)

  def precise_samples_from_samples(_samples, _gap_threshold_factor \\ nil), do: :erlang.nif_error(:nif_not_loaded)

  def precise_samples_from_cubic_clock_samples(_samples, _accuracy, _gap_threshold_factor),
    do: :erlang.nif_error(:nif_not_loaded)

  def precise_samples_from_samples_with_accuracy(_samples, _accuracy, _gap_threshold_factor \\ nil),
    do: :erlang.nif_error(:nif_not_loaded)

  def precise_samples_gap_threshold_factor(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_from_sp3(_handle, _gap_threshold_factor \\ nil), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_from_samples(_samples, _gap_threshold_factor \\ nil), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_from_precise_samples(_handle, _gap_threshold_factor \\ nil),
    do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_position_at_epoch_query(_source, _system_letter, _prn, _query, _extrapolate),
    do: :erlang.nif_error(:nif_not_loaded)

  def precise_source_exact_epoch_hook(_source, _system_letter, _prn, _state_epoch, _selection_epoch, _hook, _position),
    do: :erlang.nif_error(:nif_not_loaded)

  def ssr_source_exact_epoch_hook(
        _broadcast,
        _store,
        _satellite_id,
        _state_epoch,
        _selection_epoch,
        _fallback_to_broadcast,
        _regional_providers,
        _size_policy,
        _hook,
        _position,
        _satellite_antex,
        _attitude
      ), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_source_exact_epoch_hook(
        _broadcast,
        _store,
        _geo_id,
        _satellite_id,
        _state_epoch,
        _selection_epoch,
        _mode,
        _hook,
        _position
      ), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_gap_threshold_factor(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_time_scale(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_satellite_ids(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_store_bytes_from_sp3(_handle, _gap_threshold_factor \\ nil),
    do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_store_bytes_from_interpolant(_handle, _gap_threshold_factor \\ nil),
    do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_store_open(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_store_from_path_attested(_path, _claimed_checksum64), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_store_checksum64_bytes(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_store_checksum64_handle(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_store_digest_provenance(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_store_verify(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_store_bytes_handle(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_store_byte_len_handle(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_store_memory_mapped(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_store_product_epochs(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def precise_interpolant_store_product_records(_handle, _satellite), do: :erlang.nif_error(:nif_not_loaded)

  def compare_position_series(_source, _satellite, _reference, _extrapolate), do: :erlang.nif_error(:nif_not_loaded)

  def observable_state_missing_position_ecef_m, do: :erlang.nif_error(:nif_not_loaded)

  def observable_states_at_j2000_s(_source, _satellites, _epochs_j2000_s, _sp3_civil_grid, _extrapolate),
    do: :erlang.nif_error(:nif_not_loaded)

  def observable_states_at_j2000_s_detailed(_source, _satellites, _epochs_j2000_s, _extrapolate),
    do: :erlang.nif_error(:nif_not_loaded)

  def observable_states_at_shared_j2000_s(_source, _satellites, _epoch_j2000_s, _extrapolate),
    do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_parse(_text), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_parse_with_preference(_text, _message_preference), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_parse_with_options(_text, _message_preference, _selection_policy, _beidou_first, _beidou_second),
    do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_new_empty(_message_preference, _selection_policy, _beidou_first, _beidou_second),
    do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_with_message_preference(_handle, _preference), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_selection_policy(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_with_selection_policy(_handle, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_beidou_spp_signals(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_with_beidou_spp_signals(_handle, _first, _second), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_beidou_spp_signal_frequency_hz(_signal), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_group_delays_beidou_code_delay_m(_delays, _signal), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_group_delays_try_beidou_code_delay_m(_delays, _signal), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_group_delays_beidou_if_delay_m(_delays, _first, _second), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_group_delays_beidou_if_code_m(_delays, _first, _second, _p1_m, _p2_m),
    do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_beidou_if_code_at(_handle, _system_letter, _prn, _receive_epoch, _first_m, _second_m),
    do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_nav_message_from_rinex(_system_letter, _token), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_nav_message_rinex_token(_message), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_beidou_satellite_type_from_code(_code), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_beidou_satellite_type_reference_axis_m(_sat_type), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_record_new(_term), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_record_from_rinex(_frame), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_record_to_rinex(_term), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_record_beidou_code_delay_s(_term, _signal), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_record_beidou_if_delay_s(_term, _first, _second), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_record_navic_l1_code_delay_s(_term, _data), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_record_navic_l5_code_delay_s(_term), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_record_issue(_term), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_record_validity_limit_s(_term), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_record_is_usable(_term), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_record_delta_a_m(_term), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_record_transmission_time_sow(_term), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_record_evaluate(_term, _toe_offset_s, _toc_offset_s), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_nav_parse_modern_records(_text), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_nav_encode_modern(_terms, _major, _minor), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_modern_records(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_extend_modern_records(_handle, _terms), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_select_modern_record_at(_handle, _system_letter, _prn, _t_j2000_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_select_modern_by_issue_at(_handle, _system_letter, _prn, _message, _issue, _t_j2000_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_record_count(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_records(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_records_detailed(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_message_preference(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_glonass_record_count(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_glonass_records(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_iono_corrections(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_iono_corrections_at(_handle, _t_j2000_s), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_skipped(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_departures(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_leap_seconds(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_position(_handle, _system_letter, _prn, _t_j2000_s), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_encode_nav(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_nav_parse_records(_text), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_nav_parse_lenient(_text), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_nav_encode(_records), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_nav_parse_glonass_records(_text), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_nav_parse_glonass_lenient(_text), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_cnav_ura_nominal(_index), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_cnav_ura_ned(_cnav, _system, _week, _tow_s), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_glonass_record_view(_record), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_glonass_record_clock_bias(_record, _t_j2000_s), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_glonass_frequency_channels(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_sbas_records(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_nav_parse_sbas_records(_text), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_sbas_record_times(_record), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_sbas_record_position_clock(_record, _t_j2000_s), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_retain_candidates(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_retain(_handle, _answers), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_is_beidou_geo(_satellite), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_select_record_at(_handle, _satellite, _t_j2000_s), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_select_by_issue_at(_handle, _satellite, _message, _issue, _t_j2000_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_state_by_iode_at(_handle, _satellite, _iode, _t_j2000_s), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_transmit_epoch_clock(_handle, _satellite, _t_j2000_s, _selection_j2000_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_evaluate_orbit(_elements, _constants, _t_sow_s, _geostationary, _rates),
    do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_evaluate_clock(_clock, _elements, _constants, _t_sow_s, _group_delay_s, _rates),
    do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_evaluate_record(_record, _t_sow_s), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_clock_bias(_clock, _t_sv_sow_s), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_eccentric_anomaly(_mean_anomaly_rad, _eccentricity), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_relativistic_clock_correction(_constants, _eccentricity, _sqrt_a, _sin_e),
    do: :erlang.nif_error(:nif_not_loaded)

  def nav_file_parse(_text), do: :erlang.nif_error(:nif_not_loaded)

  def nav_file_encode(_header, _entries, _crlf, _final_newline), do: :erlang.nif_error(:nif_not_loaded)

  def nav_file_check_entry(_header, _entry), do: :erlang.nif_error(:nif_not_loaded)

  def nav_file_new_entry(_item), do: :erlang.nif_error(:nif_not_loaded)

  def nav_file_set_iono_rows(_header, _rows), do: :erlang.nif_error(:nif_not_loaded)

  def nav_file_ionosphere_view(_frame), do: :erlang.nif_error(:nif_not_loaded)

  def nav_file_known_transmission_time(_item), do: :erlang.nif_error(:nif_not_loaded)

  def bias_parse_sinex(_bytes, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def bias_parse_sinex_lossy(_bytes, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def bias_load_sinex(_path, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def bias_load_sinex_lossy(_path, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def bias_parse_code_dcb(_bytes, _options, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def bias_parse_code_dcb_lossy(_bytes, _options, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def bias_load_code_dcb(_path, _options, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def bias_load_code_dcb_lossy(_path, _options, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def bias_write_sinex(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def bias_write_sinex_bytes(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def bias_write_code_dcb(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def bias_write_code_dcb_bytes(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def bias_info(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def bias_records(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def bias_notices(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def bias_code_osb(_handle, _satellite_id, _obs, _epoch_j2000_s, _scale), do: :erlang.nif_error(:nif_not_loaded)

  def bias_code_dsb(_handle, _satellite_id, _obs1, _obs2, _epoch_j2000_s, _scale),
    do: :erlang.nif_error(:nif_not_loaded)

  def bias_phase_osb(_handle, _satellite_id, _obs, _epoch_j2000_s, _carrier_hz, _scale),
    do: :erlang.nif_error(:nif_not_loaded)

  def bias_receiver_code_osb(_handle, _signal, _station, _obs, _epoch_j2000_s, _scale),
    do: :erlang.nif_error(:nif_not_loaded)

  def bias_receiver_code_dsb(_handle, _signal, _station, _obs1, _obs2, _epoch_j2000_s, _scale),
    do: :erlang.nif_error(:nif_not_loaded)

  def bias_code_bias_model(_handle, _satellite_id, _used, _frequencies, _reference, _epoch_j2000_s, _channel, _scale),
    do: :erlang.nif_error(:nif_not_loaded)

  def bias_clock_reference(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def bias_header(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def bias_set_sinex_header(_handle, _file_agency, _creation_time, _data_agency, _start, _end),
    do: :erlang.nif_error(:nif_not_loaded)

  def bias_set_dcb_meta(_handle, _options), do: :erlang.nif_error(:nif_not_loaded)

  def bias_parse_epoch(_text), do: :erlang.nif_error(:nif_not_loaded)

  def bias_diagnostics(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def bias_line_counts(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def bias_source_lines(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def bias_skipped_lines(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def iono_free_coefficients(_f1_hz, _f2_hz), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_decode(_bytes, _form, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_encode(_kind, _message_type, _preamble, _payload, _form, _pad_bits, _policy),
    do: :erlang.nif_error(:nif_not_loaded)

  def sbas_geo_state(_nav, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def sbas_satellite_of_prn(_prn), do: :erlang.nif_error(:nif_not_loaded)
  def sbas_prn_of_satellite(_satellite), do: :erlang.nif_error(:nif_not_loaded)
  def sbas_pl_sigma_flt_m(_udrei, _degradation), do: :erlang.nif_error(:nif_not_loaded)
  def sbas_pl_sigma_tropo_m(_elevation_rad), do: :erlang.nif_error(:nif_not_loaded)
  def sbas_pl_sigma_air_multipath_m(_elevation_rad), do: :erlang.nif_error(:nif_not_loaded)
  def sbas_pl_obliquity_factor(_elevation_rad), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_iono_grid_variance_at_ipp(_grid, _latitude_deg, _longitude_deg), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_encode_unsupported(_preamble, _message_type, _data, _form, _pad_bits, _policy),
    do: :erlang.nif_error(:nif_not_loaded)

  def sbas_parse_ems(_text), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_parse_rtklib(_text), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_parse_ems_log(_text, _policy, _reference_week), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_parse_rtklib_log(_text, _policy, _reference_week), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_store_new(_max_staleness_s, _allow_partial), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_store_from_ems(_text, _max_staleness_s, _allow_partial), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_store_from_rtklib(_text, _max_staleness_s, _allow_partial), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_store_from_messages(_messages, _max_staleness_s, _allow_partial), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_ready_geos(_handle, _t_j2000_s), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_fast(_handle, _geo_id, _satellite_id), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_unassigned_mask_corrections(_handle, _geo_id), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_long_term(_handle, _geo_id, _satellite_id), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_iono_grid(_handle, _geo_id), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_geo_nav(_handle, _geo_id), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_corrected_position(_broadcast, _store, _geo_id, _satellite_id, _t_j2000_s, _mode),
    do: :erlang.nif_error(:nif_not_loaded)

  def sbas_corrected_position_at_epoch_query(
        _broadcast,
        _store,
        _geo_id,
        _satellite_id,
        _epoch_query,
        _selection_epoch_query,
        _mode
      ), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_give_variance_m2_for_givei(_givei), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_udre_variance_m2_for_udrei(_udrei), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_iono_grid_new(_igps, _iodi, _variance_model), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_iono_grid_from_store(_handle, _geo_id), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_iono_grid_info(_grid), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_iono_grid_variance_model(_grid), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_iono_grid_with_variance_model(_grid, _variance_model), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_iono_grid_slant_delay_m(_grid, _receiver_deg, _elevation_deg, _azimuth_deg, _frequency_hz),
    do: :erlang.nif_error(:nif_not_loaded)

  def sbas_iono_grid_slant_variance_m2(_grid, _receiver_deg, _elevation_deg, _azimuth_deg, _frequency_hz, _t_j2000_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def sbas_iono_grid_slant_variance_do229_m2(_grid, _receiver_deg, _elevation_deg, _azimuth_deg, _frequency_hz),
    do: :erlang.nif_error(:nif_not_loaded)

  def sbas_iono_grid_slant_variance_m2_with_model(
        _grid,
        _receiver_deg,
        _elevation_deg,
        _azimuth_deg,
        _frequency_hz,
        _t_j2000_s,
        _variance_model
      ), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_pl_k_precision_approach, do: :erlang.nif_error(:nif_not_loaded)

  def sbas_pl_k_en_route_npa, do: :erlang.nif_error(:nif_not_loaded)

  def sbas_pl_airborne_aad_a, do: :erlang.nif_error(:nif_not_loaded)

  def sbas_pl_degradation_default, do: :erlang.nif_error(:nif_not_loaded)
  def sbas_pl_degradation_none, do: :erlang.nif_error(:nif_not_loaded)
  def sbas_pl_degradation_is_valid(_degradation), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_pl_protection_levels(_rows, _receiver, _clock_systems, _error_rows, _k),
    do: :erlang.nif_error(:nif_not_loaded)

  def sbas_pl_error_model_from_store(
        _store,
        _geo_id,
        _rows,
        _receiver,
        _clock_systems,
        _airborne,
        _epoch_j2000_s,
        _degradation
      ), do: :erlang.nif_error(:nif_not_loaded)

  def ssr_store_new(_reference_point), do: :erlang.nif_error(:nif_not_loaded)

  def ssr_store_from_rtcm(_bytes, _scale, _week, _tow_s, _reference_point), do: :erlang.nif_error(:nif_not_loaded)

  def ssr_store_from_rtcm_strict(_bytes, _scale, _week, _tow_s, _reference_point),
    do: :erlang.nif_error(:nif_not_loaded)

  def ssr_store_ingest(_handle, _message, _week, _tow_s), do: :erlang.nif_error(:nif_not_loaded)

  def ssr_orbit(_handle, _satellite_id), do: :erlang.nif_error(:nif_not_loaded)

  def ssr_clock(_handle, _satellite_id), do: :erlang.nif_error(:nif_not_loaded)

  def ssr_ura_index(_handle, _satellite_id), do: :erlang.nif_error(:nif_not_loaded)

  def ssr_applied_corrections(
        _broadcast,
        _store,
        _satellite_id,
        _t_j2000_s,
        _regional_providers,
        _correction_size_policy,
        _satellite_antex,
        _satellite_model
      ), do: :erlang.nif_error(:nif_not_loaded)

  def ssr_signal(_raw_signal), do: :erlang.nif_error(:nif_not_loaded)
  def ssr_code_bias(_store, _satellite_id, _signal, _t_j2000_s), do: :erlang.nif_error(:nif_not_loaded)
  def ssr_continuity_token_valid(_token), do: :erlang.nif_error(:nif_not_loaded)
  def ssr_phase_bias(_store, _satellite_id, _signal, _t_j2000_s, _acknowledged), do: :erlang.nif_error(:nif_not_loaded)
  def ssr_vtec(_store), do: :erlang.nif_error(:nif_not_loaded)

  def ssr_evaluate_vtec(_store, _receiver_m, _satellite_m, _scale, _week, _tow_s, _frequency_hz, _max_age_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def ssr_corrected_position(
        _broadcast,
        _store,
        _satellite_id,
        _t_j2000_s,
        _fallback_to_broadcast,
        _regional_providers,
        _size_policy,
        _satellite_antex,
        _attitude
      ), do: :erlang.nif_error(:nif_not_loaded)

  def ssr_corrected_position_at_epoch_query(
        _broadcast,
        _store,
        _satellite_id,
        _epoch_query,
        _selection_epoch_query,
        _fallback_to_broadcast,
        _regional_providers,
        _size_policy,
        _satellite_antex,
        _attitude
      ), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_comparison_at_epochs(_broadcast, _precise, _satellites, _epochs, _velocity_half_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_comparison(
        _broadcast,
        _precise,
        _satellites,
        _broadcast_t0_j2000_s,
        _broadcast_t1_j2000_s,
        _precise_start_jd_whole,
        _precise_start_fraction,
        _step_s,
        _velocity_half_s,
        _max_epochs
      ), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_position(_handle, _system_letter, _prn, _civil, _extrapolate), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_position_at_epoch_query(_handle, _system_letter, _prn, _query, _extrapolate),
    do: :erlang.nif_error(:nif_not_loaded)

  def sp3_selected_state_at_epoch_queries(_handle, _system_letter, _prn, _state_query, _selection_query),
    do: :erlang.nif_error(:nif_not_loaded)

  def sp3_transmit_clock_at_epoch_queries(_handle, _system_letter, _prn, _state_query, _selection_query),
    do: :erlang.nif_error(:nif_not_loaded)

  def sp3_clock_relativity_for_state_at_epoch_query(_handle, _system_letter, _prn, _query, _position),
    do: :erlang.nif_error(:nif_not_loaded)

  def sp3_ephemeris_variance_at_epoch_queries(_handle, _system_letter, _prn, _state_query, _selection_query),
    do: :erlang.nif_error(:nif_not_loaded)

  def velocity_doppler_to_range_rate(_doppler_hz, _carrier_hz), do: :erlang.nif_error(:nif_not_loaded)

  def velocity_range_rate_to_doppler(_range_rate_m_s, _carrier_hz), do: :erlang.nif_error(:nif_not_loaded)

  def velocity_solve(_source, _observations, _t_rx_j2000_s, _receiver_ecef_m, _observable, _light_time, _sagnac),
    do: :erlang.nif_error(:nif_not_loaded)

  def dgnss_corrections(_handle, _base_position_m, _base_observations, _t_rx_j2000_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def dgnss_apply(_rover_observations, _corrections), do: :erlang.nif_error(:nif_not_loaded)

  def observables_predict(_source, _request, _settings), do: :erlang.nif_error(:nif_not_loaded)

  def observables_predict_batch(_source, _requests, _settings, _parallel), do: :erlang.nif_error(:nif_not_loaded)

  def observables_predict_with_media(_source, _request, _settings, _troposphere, _ionosphere),
    do: :erlang.nif_error(:nif_not_loaded)

  def observables_predict_batch_with_media(_source, _requests, _settings, _troposphere, _ionosphere, _parallel),
    do: :erlang.nif_error(:nif_not_loaded)

  def observables_predict_ranges(_source, _requests, _settings, _troposphere, _ionosphere),
    do: :erlang.nif_error(:nif_not_loaded)

  def observables_transmit_state(_source, _request, _settings), do: :erlang.nif_error(:nif_not_loaded)

  def observables_pseudorange_transmit_state(_source, _request, _pseudorange_m, _settings),
    do: :erlang.nif_error(:nif_not_loaded)

  def observables_pseudorange_transmit_geometry(_source, _request, _pseudorange_m, _settings),
    do: :erlang.nif_error(:nif_not_loaded)

  def observables_media_corrections(
        _receiver,
        _elevation_rad,
        _azimuth_rad,
        _t_rx_j2000_s,
        _carrier_hz,
        _troposphere,
        _ionosphere
      ), do: :erlang.nif_error(:nif_not_loaded)

  def emission_media_batch(
        _source,
        _requests,
        _receiver_ecef_m,
        _settings,
        _troposphere,
        _ionosphere,
        _min_elevation_rad
      ), do: :erlang.nif_error(:nif_not_loaded)

  def ephemeris_source_satellites(_source), do: :erlang.nif_error(:nif_not_loaded)

  def ephemeris_source_sample(_source, _satellites, _grid, _extrapolate), do: :erlang.nif_error(:nif_not_loaded)

  def geometry_visible(_source, _receiver_ecef_m, _t_rx_j2000_s, _selection), do: :erlang.nif_error(:nif_not_loaded)

  def geometry_dop(_source, _receiver_ecef_m, _t_rx_j2000_s, _selection, _settings),
    do: :erlang.nif_error(:nif_not_loaded)

  def geometry_dop_series(_source, _receiver_ecef_m, _series, _selection, _settings),
    do: :erlang.nif_error(:nif_not_loaded)

  def geometry_visibility_series(_source, _receiver_ecef_m, _series, _selection), do: :erlang.nif_error(:nif_not_loaded)

  def geometry_passes(_source, _receiver_ecef_m, _series, _selection), do: :erlang.nif_error(:nif_not_loaded)

  def geometry_cofactor(_rows, _lat_rad, _lon_rad, _convention), do: :erlang.nif_error(:nif_not_loaded)

  def geometry_position_covariance_m2(_rows, _lat_rad, _lon_rad, _range_variance_scale_m2),
    do: :erlang.nif_error(:nif_not_loaded)

  def geometry_error_ellipse(_rows, _lat_rad, _lon_rad, _range_variance_scale_m2, _confidence),
    do: :erlang.nif_error(:nif_not_loaded)

  def geometry_dop_from_design_rows(_rows, _weights, _position_dimension, _rotation),
    do: :erlang.nif_error(:nif_not_loaded)

  def geometry_cofactor_from_design_rows(_rows, _weights, _position_dimension, _rotation),
    do: :erlang.nif_error(:nif_not_loaded)

  def geometry_ecef_to_enu_rotation(_lat_rad, _lon_rad), do: :erlang.nif_error(:nif_not_loaded)

  def geometry_rotate_covariance_ecef_to_enu_m2(_covariance_ecef_m2, _lat_rad, _lon_rad),
    do: :erlang.nif_error(:nif_not_loaded)

  def geometry_sagnac_rotate_ecef_m(_position_ecef_m, _flight_time_s, _rate), do: :erlang.nif_error(:nif_not_loaded)

  def geometry_sagnac_range_m(_satellite_ecef_m, _receiver_ecef_m, _rate, _speed_of_light_m_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def geometry_inv4(_matrix), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_clock_reference_offset(_reference, _other, _min_common), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_align_clock_reference(_reference, _other, _min_common), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_merge(
        _handles,
        _position_tolerance_m,
        _clock_tolerance_s,
        _min_agree,
        _clock_min_common,
        _combine,
        _precedence_scope,
        _outlier_reject,
        _target_epoch_interval_s,
        _system_letters,
        _asserted_frame_label_sets,
        _helmert_frame_reconciliation,
        _verify_continuity,
        _provenance
      ), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_merge_input_identity(
        _contributors,
        _position_tolerance_m,
        _clock_tolerance_s,
        _min_agree,
        _clock_min_common,
        _combine,
        _precedence_scope,
        _outlier_reject,
        _target_epoch_interval_s,
        _system_letters,
        _asserted_frame_label_sets,
        _helmert_frame_reconciliation
      ), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_validate_merge_policy(_target_epoch_interval_s, _verify_continuity), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_validate_merge_options(
        _position_tolerance_m,
        _clock_tolerance_s,
        _min_agree,
        _clock_min_common,
        _combine,
        _precedence_scope,
        _outlier_reject,
        _target_epoch_interval_s,
        _systems,
        _asserted_frame_label_sets,
        _helmert,
        _verify_continuity,
        _provenance
      ), do: :erlang.nif_error(:nif_not_loaded)

  def crinex_decode(_text), do: :erlang.nif_error(:nif_not_loaded)

  def crinex_encode(_text), do: :erlang.nif_error(:nif_not_loaded)
  def crinex_stream_parse(_text), do: :erlang.nif_error(:nif_not_loaded)
  def crinex_stream_encode(_stream), do: :erlang.nif_error(:nif_not_loaded)
  def rinex_obs_edit_header(_handle, _edit), do: :erlang.nif_error(:nif_not_loaded)

  def qc_multipath_combination_m(_code_m, _phase_m, _other_phase_m, _frequency_hz, _other_frequency_hz),
    do: :erlang.nif_error(:nif_not_loaded)

  def qc_multipath_arc_rms_m(_series_m), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_parse(_text), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_parse_lossy(_text), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_from_series_rows(_series), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_from_clock_points(_time_scale, _rows), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_info(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_records(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_header_records(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_series(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_skipped_records(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_diagnostics(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_notices(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_source_line(_handle, _line), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_clock_s(_handle, _satellite_id, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_clock_s_at_instant(_handle, _satellite_id, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_clock_s_at_gps_seconds(_handle, _satellite_id, _gps_seconds), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_civil_to_instant(_time_scale, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_civil_to_gps_seconds(_epoch), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_to_string(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_to_string_with_policy(_handle, _nearest_microsecond_epochs), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_set_time_system(_handle, _system), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_set_record_values(_handle, _index, _values), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_insert_record(_handle, _index, _record), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_remove_record(_handle, _index), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_retain_records(_handle, _keep), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_clock_edit_records(_handle, _edits), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_parse(_text), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_to_string(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def crinex_obs_parse(_text), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_approx_position(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_antenna_delta_hen(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_phase_shifts(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_codes(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_glonass_slots(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_epoch_count(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_epochs(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_pseudoranges(_handle, _epoch_index, _overrides), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_values(_handle, _epoch_index, _overrides), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_phases(_handle, _epoch_index, _overrides), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_cycle_slips(_handle, _epoch_index, _overrides), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_header(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_header_at(_handle, _epoch_index), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_header_segments(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_skipped_records(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_downgrade_to_rinex2(_handle, _version), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_band_frequency_hz(_system, _band, _channel), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_obs_observation_qc(_handle, _interval_override_s, _gap_factor, _clock_jump_threshold_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def rinex_qc_report_render_text(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_qc_report_render_html(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_qc_report_to_json(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_qc_lint_obs(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_qc_lint_obs_text(_text), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_qc_lint_nav_text(_text), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_qc_repair_obs_text(_text, _options), do: :erlang.nif_error(:nif_not_loaded)

  def rinex_qc_repair_nav_text(_text, _options), do: :erlang.nif_error(:nif_not_loaded)

  def frequencies_carrier_frequency_hz(_system, _band), do: :erlang.nif_error(:nif_not_loaded)

  def frequencies_wavelength_m(_system, _band), do: :erlang.nif_error(:nif_not_loaded)

  def frequencies_rinex_band_frequency_hz(_system, _band, _glonass_channel), do: :erlang.nif_error(:nif_not_loaded)

  def frequencies_rinex_band_wavelength_m(_system, _band, _glonass_channel), do: :erlang.nif_error(:nif_not_loaded)

  def frequencies_rinex_observation_frequency_hz(_system, _code, _rinex_version, _glonass_channel),
    do: :erlang.nif_error(:nif_not_loaded)

  def frequencies_rinex_observation_wavelength_m(_system, _code, _rinex_version, _glonass_channel),
    do: :erlang.nif_error(:nif_not_loaded)

  def frequencies_default_spp_carrier(_system), do: :erlang.nif_error(:nif_not_loaded)

  def ephemeris_source_code_terms(_source, _satellite_id, _t_j2000_s, _selection_j2000_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def precise_positioning_ssr_bias_report(_source, _epochs, _options), do: :erlang.nif_error(:nif_not_loaded)
  def precise_positioning_ssr_bias_options_default, do: :erlang.nif_error(:nif_not_loaded)

  def araim_geometry_from_solution(_source, _position_m, _receiver, _clock_systems, _used_sats, _t_j2000_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def araim_fault_modes(_rows, _receiver, _clock_systems, _constellations, _satellites, _allocation),
    do: :erlang.nif_error(:nif_not_loaded)

  def frequencies_default_pair(_system), do: :erlang.nif_error(:nif_not_loaded)

  def lnav_word_length, do: :erlang.nif_error(:nif_not_loaded)

  def lnav_subframe_length, do: :erlang.nif_error(:nif_not_loaded)

  def lnav_preamble, do: :erlang.nif_error(:nif_not_loaded)

  def lnav_parity(_data24, _d29_prev, _d30_prev), do: :erlang.nif_error(:nif_not_loaded)

  def lnav_parity_valid(_word30, _d29_prev, _d30_prev), do: :erlang.nif_error(:nif_not_loaded)

  def lnav_tow(_bits), do: :erlang.nif_error(:nif_not_loaded)

  def lnav_subframe_id(_bits), do: :erlang.nif_error(:nif_not_loaded)

  def lnav_encode(_params, _opts), do: :erlang.nif_error(:nif_not_loaded)

  def lnav_decode(_sf1, _sf2, _sf3), do: :erlang.nif_error(:nif_not_loaded)

  def signal_ca_code_length, do: :erlang.nif_error(:nif_not_loaded)

  def signal_ca_chip_rate_hz, do: :erlang.nif_error(:nif_not_loaded)

  def signal_ca_code(_prn), do: :erlang.nif_error(:nif_not_loaded)

  def signal_ca_chip(_prn, _index), do: :erlang.nif_error(:nif_not_loaded)

  def signal_ca_autocorrelation(_code), do: :erlang.nif_error(:nif_not_loaded)

  def signal_ca_cross_correlation(_code_a, _code_b), do: :erlang.nif_error(:nif_not_loaded)

  def signal_ca_correlation_at(_code_a, _code_b, _lag), do: :erlang.nif_error(:nif_not_loaded)

  def signal_correlator_replica(_prn, _num_samples, _sample_rate_hz, _code_phase_chips, _code_doppler_hz, _max_samples),
    do: :erlang.nif_error(:nif_not_loaded)

  def signal_correlator_correlate(_iq, _prn, _sample_rate_hz, _doppler_hz, _code_phase_chips, _code_doppler_hz),
    do: :erlang.nif_error(:nif_not_loaded)

  def signal_correlator_correlate_against(_iq, _code, _sample_rate_hz, _doppler_hz),
    do: :erlang.nif_error(:nif_not_loaded)

  def signal_correlator_acquire(_samples, _prn, _sample_rate_hz, _doppler_min_hz, _doppler_max_hz, _doppler_step_hz),
    do: :erlang.nif_error(:nif_not_loaded)

  def signal_coherent_loss(_freq_error_hz, _integration_time_s), do: :erlang.nif_error(:nif_not_loaded)

  def signal_coherent_loss_db(_freq_error_hz, _integration_time_s), do: :erlang.nif_error(:nif_not_loaded)

  def signal_snr_post_db(_cn0_dbhz, _integration_time_s), do: :erlang.nif_error(:nif_not_loaded)

  def signal_analysis_reference_chip_rate_hz, do: :erlang.nif_error(:nif_not_loaded)

  def signal_analysis_betz_l1_receiver_bandwidth_hz, do: :erlang.nif_error(:nif_not_loaded)

  def signal_analysis_modulation_label(_modulation), do: :erlang.nif_error(:nif_not_loaded)

  def signal_analysis_modulation_code_rate_hz(_modulation), do: :erlang.nif_error(:nif_not_loaded)

  def signal_analysis_psd_hz(_modulation, _offsets_hz), do: :erlang.nif_error(:nif_not_loaded)

  def signal_analysis_power_in_band(_modulation, _receiver_bandwidth_hz), do: :erlang.nif_error(:nif_not_loaded)

  def signal_analysis_fraction_power(_modulation, _receiver_bandwidth_hz), do: :erlang.nif_error(:nif_not_loaded)

  def signal_analysis_rms_bandwidth_hz(_modulation, _receiver_bandwidth_hz), do: :erlang.nif_error(:nif_not_loaded)

  def signal_analysis_ssc_hz(_desired, _interference, _receiver_bandwidth_hz), do: :erlang.nif_error(:nif_not_loaded)

  def signal_analysis_ssc_db_hz(_desired, _interference, _receiver_bandwidth_hz), do: :erlang.nif_error(:nif_not_loaded)

  def signal_analysis_white_noise_ssc_hz(_desired, _receiver_bandwidth_hz), do: :erlang.nif_error(:nif_not_loaded)

  def signal_analysis_effective_cn0_degradation(_desired, _cn0_db_hz, _receiver_bandwidth_hz, _interferences),
    do: :erlang.nif_error(:nif_not_loaded)

  def signal_analysis_dll_jitter(_modulation, _options, _processing), do: :erlang.nif_error(:nif_not_loaded)

  def signal_analysis_dll_lower_bound(_modulation, _options), do: :erlang.nif_error(:nif_not_loaded)

  def signal_analysis_multipath_envelope(_modulation, _options, _delay_chips), do: :erlang.nif_error(:nif_not_loaded)

  def scenario_simulate_json(_text, _ionex, _max_epochs), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_imu_spec_preset(_grade), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_strapdown_new(_state, _model, _config), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_strapdown_state(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_strapdown_propagate(_handle, _sample), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_imu_simulator_new(_spec, _options), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_imu_simulator_sample_increment(_handle, _truth), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_imu_simulator_bias(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_imu_simulator_rate_random_walk(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_true_imu_increment_between(_start, _end), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_simulate_imu_samples(_trajectory, _spec, _options), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_simulate_imu_samples_from_increments(_increments, _spec, _options), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_new(_state, _config), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_from_state_bytes(_bytes, _config), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_state(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_propagate(_handle, _sample), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_propagate_recorded(_handle, _sample, _history), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_update_loose(_handle, _measurement), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_update_loose_recorded(_handle, _measurement, _history), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_update_stationary(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_update_stationary_recorded(_handle, _history), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_update_non_holonomic(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_update_non_holonomic_recorded(_handle, _history), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_update_loose_time_sync(_handle, _measurement), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_update_tight(_handle, _source, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_update_tight_recorded(_handle, _source, _epoch, _history), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_update_tight_time_sync(_handle, _source, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_covariance_positive_semidefinite(_covariance), do: :erlang.nif_error(:nif_not_loaded)
  def fusion_reproject_covariance_psd(_covariance), do: :erlang.nif_error(:nif_not_loaded)
  def fusion_ekf_correct(_state, _innovation, _design, _covariance, _options), do: :erlang.nif_error(:nif_not_loaded)
  def fusion_ukf_correct(_state, _innovation, _design, _covariance, _options), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_joseph_covariance_update(_covariance, _design, _gain, _measurement_covariance),
    do: :erlang.nif_error(:nif_not_loaded)

  def fusion_linearize_error_state(_state, _force, _rate, _imu_spec, _dt_s, _layout, _imu_to_body_dcm),
    do: :erlang.nif_error(:nif_not_loaded)

  def fusion_error_state_transition_matrix(_system_matrix, _dt_s), do: :erlang.nif_error(:nif_not_loaded)
  def fusion_error_state_process_noise(_imu_spec, _dt_s, _layout), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_predict_error_state_covariance(_covariance, _transition_matrix, _process_noise),
    do: :erlang.nif_error(:nif_not_loaded)

  def fusion_apply_error_state(_state, _dx, _layout), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_configure_time_sync(_handle, _config), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_time_sync_status(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_tight_clock_state(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_encode_state(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_restore_state(_handle, _bytes), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_rts_history_builder_new, do: :erlang.nif_error(:nif_not_loaded)

  def fusion_rts_history_builder_from_filter(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_rts_history_builder_finish(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_rts_history_epoch_count(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_rts_history_epochs(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_smooth_rts(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_smoothed_trajectory_epoch_count(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_smoothed_trajectory_epochs(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def fusion_velocity_match_outage(_states, _first_good_fix, _config), do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_fit(_samples, _scale, _model, _validity), do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_piecewise_fit(_samples, _scale, _model, _window_start, _window_end, _segment_s, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def ils_max_lambda_search_iterations, do: :erlang.nif_error(:nif_not_loaded)

  def ils_search(_float_cycles, _covariance, _radius, _candidate_limit, _ratio_threshold),
    do: :erlang.nif_error(:nif_not_loaded)

  def ils_lambda_search(_float_cycles, _covariance, _ratio_threshold), do: :erlang.nif_error(:nif_not_loaded)

  def ils_lambda_search_with_options(_float_cycles, _covariance, _ratio_threshold, _iteration_limit),
    do: :erlang.nif_error(:nif_not_loaded)

  def rtk_double_differences(_base_observations, _rover_observations, _reference, _elevations),
    do: :erlang.nif_error(:nif_not_loaded)

  def rtk_baseline_reference_satellites(_base_m, _epochs, _reference), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_preprocess_arc_epochs(_epochs, _base_m, _preprocessing), do: :erlang.nif_error(:nif_not_loaded)
  def rtk_reference_satellites(_epochs, _base_m, _reference), do: :erlang.nif_error(:nif_not_loaded)
  def rtk_prepare_dual_cycle_slips(_epochs, _config), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_filter_update_epoch(
        _state,
        _epoch,
        _base,
        _model,
        _wavelengths,
        _offsets,
        _opts,
        _receiver_antenna_corrections
      ), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_filter_update_epochs(
        _state,
        _epochs,
        _base,
        _model,
        _wavelengths,
        _offsets,
        _opts,
        _receiver_antenna_corrections
      ), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_solve_arc(_epochs, _config), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_solve_float(
        _epochs,
        _base,
        _ambiguity_ids,
        _initial_baseline_m,
        _model,
        _float_opts,
        _receiver_antenna_corrections,
        _strategy
      ), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_solve_fixed(
        _epochs,
        _base,
        _ambiguity_ids,
        _ambiguity_satellites,
        _wavelengths_m,
        _offsets_m,
        _float_only_systems,
        _initial_baseline_m,
        _model,
        _float_opts,
        _fixed_opts,
        _residual_opts,
        _receiver_antenna_corrections,
        _strategy
      ), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_solve_static_arc(_epochs, _config), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_solve_wide_lane_fixed_arc(_epochs, _wide, _ionosphere, _arc), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_fix_wide_lane_arc(_epochs, _config), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_prepare_ionosphere_free_arc(_epochs, _wide_lane_cycles, _config), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_solve_static_rinex_baseline(_sp3, _base_obs, _rover_obs, _config), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_solve_static_reference_station_rinex(_source, _reference_obs, _rover_obs, _config, _limits, _seeds),
    do: :erlang.nif_error(:nif_not_loaded)

  def rtk_solve_wide_lane_fixed_rinex_baseline(_sp3, _base_obs, _rover_obs, _config),
    do: :erlang.nif_error(:nif_not_loaded)

  def rtk_build_rinex_rtk_arc(_sp3, _base_obs, _rover_obs, _options), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_build_dual_frequency_rinex_rtk_arc(_sp3, _base_obs, _rover_obs, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def rtk_rinex_arc_epochs(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_rinex_arc_wavelengths_m(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_rinex_arc_offsets_m(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_rinex_arc_epoch_count(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_rinex_arc_skipped_epoch_count(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_rinex_arc_unresolved_carriers(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_rinex_dual_frequency_arc_epochs(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_rinex_dual_frequency_arc_epoch_count(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_rinex_dual_frequency_arc_skipped_epoch_count(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_rinex_dual_frequency_arc_unresolved_carriers(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_position(_epoch, _scale, _elements, _query, _frame, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_position_velocity(_epoch, _scale, _elements, _query, _frame, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_drift(_epoch, _scale, _elements, _truth, _threshold_m, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_piecewise_position(
        _window_start,
        _window_end,
        _segment_s,
        _segments,
        _scale,
        _query,
        _frame,
        _validity
      ), do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_piecewise_select_segment(_window_start, _window_end, _segment_s, _segments, _query),
    do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_piecewise_position_velocity(
        _window_start,
        _window_end,
        _segment_s,
        _segments,
        _scale,
        _query,
        _frame,
        _validity
      ), do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_piecewise_drift(
        _window_start,
        _window_end,
        _segment_s,
        _segments,
        _scale,
        _truth,
        _threshold_m,
        _validity
      ), do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_source_time_scale(_source), do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_fit_source(_source, _sampling, _model, _validity), do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_piecewise_fit_source(_source, _sampling, _model, _segment_s, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_drift_source(_epoch, _elements, _source, _sampling, _threshold_m, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_piecewise_drift_source(
        _window_start,
        _window_end,
        _segment_s,
        _segments,
        _source,
        _sampling,
        _threshold_m,
        _validity
      ), do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_sample_source(_source, _sampling, _validity), do: :erlang.nif_error(:nif_not_loaded)

  # Position solves. `inputs` is the map of `Sidereon.GNSS.Positioning.Inputs`.
  def spp_solve(_source, _inputs, _geodetic, _limits, _seeds, _recipe), do: :erlang.nif_error(:nif_not_loaded)

  def spp_solve_with_doppler(_source, _inputs, _doppler, _earth_rotation, _geodetic, _limits, _seeds),
    do: :erlang.nif_error(:nif_not_loaded)

  def spp_solve_with_placement(_source, _inputs, _placement, _bias_corrected, _geodetic, _limits, _seeds),
    do: :erlang.nif_error(:nif_not_loaded)

  def spp_solve_with_fallback(
        _precise,
        _fallback,
        _precise_inputs,
        _fallback_inputs,
        _max_staleness_s,
        _geodetic,
        _limits,
        _seeds
      ), do: :erlang.nif_error(:nif_not_loaded)

  def spp_solve_batch(_source, _epochs, _geodetic, _limits, _seeds, _parallel), do: :erlang.nif_error(:nif_not_loaded)

  def static_positioning_solve(_source, _epochs, _options), do: :erlang.nif_error(:nif_not_loaded)

  def qc_fde(_source, _inputs, _settings, _geodetic, _limits, _seeds), do: :erlang.nif_error(:nif_not_loaded)

  def dgnss_position(
        _source,
        _base_position_m,
        _base_observations,
        _rover_observations,
        _inputs,
        _geodetic,
        _limits,
        _seeds
      ), do: :erlang.nif_error(:nif_not_loaded)

  def spp_inputs_from_rinex_obs(_source, _obs, _options), do: :erlang.nif_error(:nif_not_loaded)

  def spp_inputs_from_rtcm_msm(_source, _messages, _times, _options), do: :erlang.nif_error(:nif_not_loaded)

  def solve_spp_from_rinex_obs(_source, _obs, _options, _geodetic, _limits, _seeds),
    do: :erlang.nif_error(:nif_not_loaded)

  def spp_residual_rms_m(_residuals_m), do: :erlang.nif_error(:nif_not_loaded)

  def staleness_select_sp3(_handles, _requested_epoch_j2000_s, _max_staleness_s), do: :erlang.nif_error(:nif_not_loaded)

  def staleness_select_sp3_over_range(_handles, _start_epoch_j2000_s, _end_epoch_j2000_s, _max_staleness_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def staleness_select_ionex(_handles, _start_epoch, _end_epoch, _max_staleness_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def qc_pseudorange_variance(_elevation_deg, _a_m, _b_m, _model, _cn0, _cn0_scale_m2),
    do: :erlang.nif_error(:nif_not_loaded)

  def qc_sigmas(_entries, _a_m, _b_m, _model, _cn0, _cn0_scale_m2), do: :erlang.nif_error(:nif_not_loaded)

  def qc_weight_vector(_entries, _a_m, _b_m, _model, _cn0, _cn0_scale_m2), do: :erlang.nif_error(:nif_not_loaded)

  def qc_chi2_isf(_p, _dof), do: :erlang.nif_error(:nif_not_loaded)
  def qc_chi2_inv(_p, _dof), do: :erlang.nif_error(:nif_not_loaded)

  def qc_raim(_used_sats, _residuals_m, _variances_m2, _p_fa, _weights_mode, _weights, _n_systems),
    do: :erlang.nif_error(:nif_not_loaded)

  def qc_raim_for_solution(
        _used_sats,
        _residuals_m,
        _variances_m2,
        _estpos_residuals,
        _p_fa,
        _weights_mode,
        _weights,
        _n_systems
      ), do: :erlang.nif_error(:nif_not_loaded)

  def qc_residual_diagnostics(_residuals_m, _weights, _n_parameters, _p_fa), do: :erlang.nif_error(:nif_not_loaded)

  def qc_validate_solution(_position_m, _residuals_m, _pdop, _single_clock_gdop, _limits),
    do: :erlang.nif_error(:nif_not_loaded)

  def qc_no_solution_limits, do: :erlang.nif_error(:nif_not_loaded)

  def qc_raim_fde_design(_rows, _p_fa, _max_exclusions, _min_redundancy, _max_exclusion_rms_m),
    do: :erlang.nif_error(:nif_not_loaded)

  def klobuchar_delay(_lat_deg, _lon_deg, _azimuth_deg, _elevation_deg, _t_gps_s, _frequency_hz, _alpha, _beta),
    do: :erlang.nif_error(:nif_not_loaded)

  def galileo_nequick_g_delay(
        _lat_deg,
        _lon_deg,
        _elevation_deg,
        _azimuth_deg,
        _jd_whole,
        _jd_fraction,
        _frequency_hz,
        _ai0,
        _ai1,
        _ai2,
        _time_scale
      ), do: :erlang.nif_error(:nif_not_loaded)

  def nequick_g_stec_tecu(
        _ai0,
        _ai1,
        _ai2,
        _month,
        _utc_hours,
        _station_lon_deg,
        _station_lat_deg,
        _station_height_m,
        _satellite_lon_deg,
        _satellite_lat_deg,
        _satellite_height_m,
        _arithmetic
      ), do: :erlang.nif_error(:nif_not_loaded)

  def nequick_g_delay_m(
        _ai0,
        _ai1,
        _ai2,
        _month,
        _utc_hours,
        _station_lon_deg,
        _station_lat_deg,
        _station_height_m,
        _satellite_lon_deg,
        _satellite_lat_deg,
        _satellite_height_m,
        _frequency_hz,
        _arithmetic
      ), do: :erlang.nif_error(:nif_not_loaded)

  def ionex_parse(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def ionex_parse_with_warnings(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def ionex_header(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def ionex_skipped_records(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def ionex_to_string(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def ionex_from_samples(_samples), do: :erlang.nif_error(:nif_not_loaded)

  def ionex_from_node_samples(_samples, _shell_height_km, _base_radius_km, _exponent, _header),
    do: :erlang.nif_error(:nif_not_loaded)

  def ionex_tec_grid_samples(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def ionex_tec_samples(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def ionex_slant(_handle, _lat_deg, _lon_deg, _elevation_deg, _azimuth_deg, _epoch_j2000_s, _frequency_hz),
    do: :erlang.nif_error(:nif_not_loaded)

  def ionex_slant_with_height(
        _handle,
        _lat_deg,
        _lon_deg,
        _height_m,
        _elevation_deg,
        _azimuth_deg,
        _epoch_j2000_s,
        _frequency_hz
      ), do: :erlang.nif_error(:nif_not_loaded)

  def ionex_slant_with_policy(
        _handle,
        _lat_deg,
        _lon_deg,
        _elevation_deg,
        _azimuth_deg,
        _epoch_j2000_s,
        _frequency_hz,
        _policy
      ), do: :erlang.nif_error(:nif_not_loaded)

  def ionex_slant_with_policy_and_height(
        _handle,
        _lat_deg,
        _lon_deg,
        _height_m,
        _elevation_deg,
        _azimuth_deg,
        _epoch_j2000_s,
        _frequency_hz,
        _policy
      ), do: :erlang.nif_error(:nif_not_loaded)

  def ionex_slant_batch(_handle, _requests, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def tec_grid_new(_epochs_ns, _latitudes_deg, _longitudes_deg, _values), do: :erlang.nif_error(:nif_not_loaded)

  def tec_grid_vtec_at_pierce_point(_handle, _unix_nanos, _longitude_deg, _latitude_deg, _missing_nodes),
    do: :erlang.nif_error(:nif_not_loaded)

  def tec_grid_epochs_ns(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def tec_grid_latitudes_deg(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def tec_grid_longitudes_deg(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def tec_grid_values(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def tec_grid_tec_xyz_prepare(_handle, _unix_nanos, _satellite_xyz, _receiver_xyz, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def tec_grid_tec_xyz_resume(_stage, _lonlatalt), do: :erlang.nif_error(:nif_not_loaded)

  def tec_grid_iono_delay_xyz_prepare(_handle, _unix_nanos, _frequency_hz, _satellite_xyz, _receiver_xyz, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def tec_grid_iono_delay_xyz_resume(_stage, _lonlatalt), do: :erlang.nif_error(:nif_not_loaded)

  def iono_free_frequencies, do: :erlang.nif_error(:nif_not_loaded)

  def iono_free_default_pair(_system), do: :erlang.nif_error(:nif_not_loaded)

  def iono_free_frequency(_system, _band), do: :erlang.nif_error(:nif_not_loaded)

  def iono_free_gamma(_f1_hz, _f2_hz), do: :erlang.nif_error(:nif_not_loaded)

  def iono_free_noise_amplification(_f1_hz, _f2_hz), do: :erlang.nif_error(:nif_not_loaded)

  def iono_free_code(_pr1_m, _pr2_m, _f1_hz, _f2_hz), do: :erlang.nif_error(:nif_not_loaded)

  def iono_free_phase(_phase1_m, _phase2_m, _f1_hz, _f2_hz), do: :erlang.nif_error(:nif_not_loaded)

  def iono_free_phase_cycles(_phi1_cycles, _phi2_cycles, _f1_hz, _f2_hz), do: :erlang.nif_error(:nif_not_loaded)

  def iono_free_pseudoranges(_band1, _band2, _overrides), do: :erlang.nif_error(:nif_not_loaded)

  def carrier_phase_phase_meters(_phi_cycles, _f_hz), do: :erlang.nif_error(:nif_not_loaded)

  def carrier_phase_geometry_free(_l1_m, _l2_m), do: :erlang.nif_error(:nif_not_loaded)

  def carrier_phase_wide_lane_wavelength(_f1_hz, _f2_hz), do: :erlang.nif_error(:nif_not_loaded)

  def carrier_phase_narrow_lane_code(_p1_m, _p2_m, _f1_hz, _f2_hz), do: :erlang.nif_error(:nif_not_loaded)

  def carrier_phase_melbourne_wubbena(_phi1_cycles, _phi2_cycles, _p1_m, _p2_m, _f1_hz, _f2_hz),
    do: :erlang.nif_error(:nif_not_loaded)

  def carrier_phase_wide_lane_cycles(_phi1_cycles, _phi2_cycles, _p1_m, _p2_m, _f1_hz, _f2_hz),
    do: :erlang.nif_error(:nif_not_loaded)

  def carrier_phase_code_minus_carrier(_p_m, _phi_cycles, _f_hz), do: :erlang.nif_error(:nif_not_loaded)

  def carrier_phase_detect_cycle_slips(_arc, _gf_threshold_m, _mw_threshold_cycles, _min_arc_gap_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def carrier_phase_smooth_code(_arc, _gf_threshold_m, _mw_threshold_cycles, _min_arc_gap_s, _hatch_window_cap),
    do: :erlang.nif_error(:nif_not_loaded)

  def carrier_phase_smooth_iono_free_code(
        _arc,
        _gf_threshold_m,
        _mw_threshold_cycles,
        _min_arc_gap_s,
        _hatch_window_cap
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tropo_zenith_delay(_lat_rad, _height_m, _pressure_hpa, _temperature_k, _relative_humidity),
    do: :erlang.nif_error(:nif_not_loaded)

  def tropo_mapping_factors(_elevation_rad, _lat_rad, _height_m, _jd_whole, _jd_fraction),
    do: :erlang.nif_error(:nif_not_loaded)

  def tropo_slant_delay(
        _elevation_rad,
        _lat_rad,
        _lon_rad,
        _height_m,
        _pressure_hpa,
        _temperature_k,
        _relative_humidity,
        _jd_whole,
        _jd_fraction
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tropo_zenith_delay_detailed(_lat_deg, _height_m, _pressure_hpa, _temperature_k, _relative_humidity),
    do: :erlang.nif_error(:nif_not_loaded)

  def tropo_mapping_factors_detailed(_elevation_deg, _lat_deg, _height_m, _jd_whole, _jd_fraction),
    do: :erlang.nif_error(:nif_not_loaded)

  def tropo_slant_delay_detailed(
        _elevation_deg,
        _lat_deg,
        _lon_deg,
        _height_m,
        _pressure_hpa,
        _temperature_k,
        _relative_humidity,
        _jd_whole,
        _jd_fraction
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tropo_zenith_delay_with_model(_model, _lat_deg, _height_m, _pressure_hpa, _temperature_k, _relative_humidity),
    do: :erlang.nif_error(:nif_not_loaded)

  def tropo_zenith_delay_with_model_detailed(
        _model,
        _lat_deg,
        _height_m,
        _pressure_hpa,
        _temperature_k,
        _relative_humidity
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tropo_mapping_factors_with_model(_model, _elevation_deg, _lat_deg, _height_m, _jd_whole, _jd_fraction),
    do: :erlang.nif_error(:nif_not_loaded)

  def tropo_mapping_factors_with_model_detailed(_model, _elevation_deg, _lat_deg, _height_m, _jd_whole, _jd_fraction),
    do: :erlang.nif_error(:nif_not_loaded)

  def tropo_zwd_zenith_wet_delay(_height_m, _min_m, _max_m, _sea_level_zwd_m, _scale_height_m),
    do: :erlang.nif_error(:nif_not_loaded)

  def tropo_zwd_zenith_wet_delay_detailed(_height_m, _min_m, _max_m, _sea_level_zwd_m, _scale_height_m),
    do: :erlang.nif_error(:nif_not_loaded)

  def tropo_zwd_delay_xyz(
        _sat_xyz,
        _receiver_xyz,
        _unix_nanos,
        _day_of_year,
        _min_m,
        _max_m,
        _sea_level_zwd_m,
        _scale_height_m,
        _receiver_lla
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tropo_zwd_delay_xyz_detailed(
        _sat_xyz,
        _receiver_xyz,
        _unix_nanos,
        _day_of_year,
        _min_m,
        _max_m,
        _sea_level_zwd_m,
        _scale_height_m,
        _receiver_lla
      ), do: :erlang.nif_error(:nif_not_loaded)

  def iod_gauss(
        _decl1,
        _decl2,
        _decl3,
        _rtasc1,
        _rtasc2,
        _rtasc3,
        _jd1,
        _jdf1,
        _jd2,
        _jdf2,
        _jd3,
        _jdf3,
        _rseci1,
        _rseci2,
        _rseci3
      ), do: :erlang.nif_error(:nif_not_loaded)

  def timescale_offset(_from, _to), do: :erlang.nif_error(:nif_not_loaded)

  def timescale_offset_at(_from, _to, _utc_jd), do: :erlang.nif_error(:nif_not_loaded)

  def leap_seconds(_year, _month, _day), do: :erlang.nif_error(:nif_not_loaded)

  def leap_seconds_batch(_dates), do: :erlang.nif_error(:nif_not_loaded)

  def leap_second_table_info, do: :erlang.nif_error(:nif_not_loaded)

  def ut1_coverage_info, do: :erlang.nif_error(:nif_not_loaded)

  def civil_split_julian_date(_year, _month, _day, _hour, _minute, _second), do: :erlang.nif_error(:nif_not_loaded)

  def civil_j2000_seconds(_year, _month, _day, _hour, _minute, _second), do: :erlang.nif_error(:nif_not_loaded)

  def utc_to_tdb_j2000_seconds(_date, _time), do: :erlang.nif_error(:nif_not_loaded)

  def tdb_jd_to_j2000_seconds(_jd), do: :erlang.nif_error(:nif_not_loaded)

  def utc_calendar_to_unix_microseconds(_date, _time), do: :erlang.nif_error(:nif_not_loaded)

  def gps_calendar_to_unix_microseconds(_date, _time), do: :erlang.nif_error(:nif_not_loaded)

  def utc_day_of_year_to_unix_microseconds(_year, _day_of_year), do: :erlang.nif_error(:nif_not_loaded)

  def unix_microseconds_to_utc_day_of_year(_unix_us), do: :erlang.nif_error(:nif_not_loaded)

  def instant_split_julian_date(_instant), do: :erlang.nif_error(:nif_not_loaded)

  def instant_floor_j2000_second(_instant), do: :erlang.nif_error(:nif_not_loaded)

  def utc_split_is_leap_label(_jd_whole, _fraction), do: :erlang.nif_error(:nif_not_loaded)

  def civil_second_of_day(_hour, _minute, _second), do: :erlang.nif_error(:nif_not_loaded)

  def civil_day_of_year(_year, _month, _day, _hour, _minute, _second), do: :erlang.nif_error(:nif_not_loaded)

  def core_constants, do: :erlang.nif_error(:nif_not_loaded)

  def core_defaults, do: :erlang.nif_error(:nif_not_loaded)

  def product_status_retryable(_status), do: :erlang.nif_error(:nif_not_loaded)

  def core_option_defaults, do: :erlang.nif_error(:nif_not_loaded)

  def constellation_from_celestrak_omm(_system_letter, _omms), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_from_celestrak_json(_system_letter, _json), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_from_celestrak_omm_lenient(_system_letter, _omms), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_from_celestrak_json_lenient(_system_letter, _json), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_parse_navcen(_html), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_parse_navcen_at(_html, _evaluated_at_unix_us), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_merge_navcen(_records, _statuses), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_to_csv(_records, _booleans), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_validate(_records), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_validate_against_sp3_ids(_records, _sp3_ids), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_validate_against_sp3_ids_strict(_records, _sp3_ids), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_diff(_previous, _current), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_glonass_fdma_channel(_slot), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_galileo_prn_for_gsat(_gsat), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_glonass_slot_for_number(_number), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_sp3_id(_system_letter, _prn), do: :erlang.nif_error(:nif_not_loaded)

  def observation_sub_solar_point(_sun_ecef), do: :erlang.nif_error(:nif_not_loaded)

  def observation_terminator_latitude_deg(_sub_solar_lat_deg, _sub_solar_lon_deg, _longitude_deg),
    do: :erlang.nif_error(:nif_not_loaded)

  def observation_parallactic_angle_deg(_observer_lat_deg, _hour_angle_deg, _declination_deg),
    do: :erlang.nif_error(:nif_not_loaded)

  def observation_satellite_visual_magnitude(_range_km, _phase_angle_deg, _standard_magnitude, _reference_range_km),
    do: :erlang.nif_error(:nif_not_loaded)

  def observation_sub_observer_point(_observer_from_body, _pole_ra_deg, _pole_dec_deg, _prime_meridian_deg),
    do: :erlang.nif_error(:nif_not_loaded)

  def almanac_seasons_analytic(_start, _end, _step_seconds, _time_tolerance_seconds),
    do: :erlang.nif_error(:nif_not_loaded)

  def almanac_seasons_spk(_handle, _start, _end, _step_seconds, _time_tolerance_seconds),
    do: :erlang.nif_error(:nif_not_loaded)

  def almanac_moon_phases_analytic(_start, _end, _step_seconds, _time_tolerance_seconds),
    do: :erlang.nif_error(:nif_not_loaded)

  def almanac_moon_phases_spk(_handle, _start, _end, _step_seconds, _time_tolerance_seconds),
    do: :erlang.nif_error(:nif_not_loaded)

  def almanac_planetary_events_spk(_handle, _planet, _kind, _start, _end, _step_seconds, _time_tolerance_seconds),
    do: :erlang.nif_error(:nif_not_loaded)

  def almanac_lunar_solar_eclipses_analytic(_start, _end, _step_seconds, _time_tolerance_seconds),
    do: :erlang.nif_error(:nif_not_loaded)

  def almanac_lunar_solar_eclipses_spk(_handle, _start, _end, _step_seconds, _time_tolerance_seconds),
    do: :erlang.nif_error(:nif_not_loaded)

  def elements_rv2coe(_r, _v, _mu), do: :erlang.nif_error(:nif_not_loaded)

  def elements_coe2rv(_p, _ecc, _incl, _raan, _argp, _nu, _arglat, _truelon, _lonper, _orbit_type, _mu),
    do: :erlang.nif_error(:nif_not_loaded)

  def anomaly_mean_to_eccentric(_mean_anom, _ecc), do: :erlang.nif_error(:nif_not_loaded)

  def anomaly_eccentric_to_mean(_ecc_anom, _ecc), do: :erlang.nif_error(:nif_not_loaded)

  def anomaly_eccentric_to_true(_ecc_anom, _ecc), do: :erlang.nif_error(:nif_not_loaded)

  def anomaly_true_to_eccentric(_true_anom, _ecc), do: :erlang.nif_error(:nif_not_loaded)

  def anomaly_mean_to_true(_mean_anom, _ecc), do: :erlang.nif_error(:nif_not_loaded)

  def anomaly_true_to_mean(_true_anom, _ecc), do: :erlang.nif_error(:nif_not_loaded)

  def anomaly_solve_kepler(_mean_anom, _ecc), do: :erlang.nif_error(:nif_not_loaded)

  def anomaly_propagate_kepler(_elements, _mu, _dt), do: :erlang.nif_error(:nif_not_loaded)

  def equinoctial_coe2eq(_coe, _factor), do: :erlang.nif_error(:nif_not_loaded)

  def equinoctial_eq2coe(_eq), do: :erlang.nif_error(:nif_not_loaded)

  def equinoctial_coe2mee(_coe, _factor), do: :erlang.nif_error(:nif_not_loaded)

  def equinoctial_mee2coe(_mee), do: :erlang.nif_error(:nif_not_loaded)

  def equinoctial_rv2eq(_r, _v, _mu, _factor), do: :erlang.nif_error(:nif_not_loaded)

  def equinoctial_eq2rv(_eq, _mu), do: :erlang.nif_error(:nif_not_loaded)

  def equinoctial_rv2mee(_r, _v, _mu, _factor), do: :erlang.nif_error(:nif_not_loaded)

  def equinoctial_mee2rv(_mee, _mu), do: :erlang.nif_error(:nif_not_loaded)

  def equinoctial_eq2mee(_eq), do: :erlang.nif_error(:nif_not_loaded)

  def equinoctial_mee2eq(_mee), do: :erlang.nif_error(:nif_not_loaded)

  def relative_rotation(_frame, _chief), do: :erlang.nif_error(:nif_not_loaded)

  def relative_state(_chief, _deputy), do: :erlang.nif_error(:nif_not_loaded)

  def relative_absolute_from_relative(_chief, _relative), do: :erlang.nif_error(:nif_not_loaded)

  def relative_cw_stm(_n, _dt), do: :erlang.nif_error(:nif_not_loaded)

  def relative_cw_propagate(_relative, _n, _dt), do: :erlang.nif_error(:nif_not_loaded)

  def relative_mean_motion_circular(_radius_km), do: :erlang.nif_error(:nif_not_loaded)

  def relative_mean_motion_from_state(_chief), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_dted_new(_root), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_dted_height(_handle, _longitude_deg, _latitude_deg, _interpolation),
    do: :erlang.nif_error(:nif_not_loaded)

  def terrain_dted_height_batch(_handle, _points, _interpolation), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_dted_tile_load(_path), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_dted_tile_elevation(_handle, _longitude_deg, _latitude_deg), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_dted_tile_horizontal_datum(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_dted_tree_to_mmap_store(_root), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_write_dted_tree_to_mmap_store(_root, _out_path), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_dted_tile_list_to_mmap_store(_entries), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_write_dted_tile_list_to_mmap_store(_entries, _out_path), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_checksum64_bytes(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_mmap_from_bytes(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_mmap_from_vec(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_mmap_from_path(_path), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_mmap_from_path_attested(_path, _claimed_checksum64), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_height_m(_handle, _longitude_deg, _latitude_deg), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_height_m_with_options(_handle, _longitude_deg, _latitude_deg, _interpolation),
    do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_orthometric_height_m(_handle, _longitude_deg, _latitude_deg), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_orthometric_height_m_with_options(_handle, _longitude_deg, _latitude_deg, _interpolation),
    do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_height_batch(_handle, _points, _interpolation), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_orthometric_height_batch(_handle, _points, _interpolation), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_ellipsoidal_height_m(_handle, _longitude_deg, _latitude_deg), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_ellipsoidal_height_m_with_options(_handle, _longitude_deg, _latitude_deg, _interpolation),
    do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_ellipsoidal_height_m_with_model(
        _handle,
        _longitude_deg,
        _latitude_deg,
        _interpolation,
        _model,
        _geoid
      ), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_tile_index(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_vertical_datum(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_digest_provenance(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_mmap_checksum64(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_mmap_verify(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_to_bytes(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_egm96_fifteen_minute_geoid_from_bytes(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_egm96_fifteen_minute_geoid_from_path(_path), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_orthometric_to_ellipsoidal_height_deg(
        _orthometric_height_m,
        _latitude_deg,
        _longitude_deg,
        _model,
        _geoid
      ), do: :erlang.nif_error(:nif_not_loaded)

  def terrain_store_orthometric_to_ellipsoidal_height_rad(
        _orthometric_height_m,
        _latitude_rad,
        _longitude_rad,
        _model,
        _geoid
      ), do: :erlang.nif_error(:nif_not_loaded)

  def data_centers, do: :erlang.nif_error(:nif_not_loaded)
  def data_content_types, do: :erlang.nif_error(:nif_not_loaded)
  def data_allowed_hosts, do: :erlang.nif_error(:nif_not_loaded)

  def data_gp_sources, do: :erlang.nif_error(:nif_not_loaded)
  def data_navcen_constellation_url, do: :erlang.nif_error(:nif_not_loaded)
  def data_celestrak_gp_format_as_str(_format), do: :erlang.nif_error(:nif_not_loaded)
  def data_celestrak_gp_special_as_str(_special), do: :erlang.nif_error(:nif_not_loaded)
  def data_celestrak_gp_url(_selector, _value, _format), do: :erlang.nif_error(:nif_not_loaded)
  def data_gnss_system(_system), do: :erlang.nif_error(:nif_not_loaded)
  def data_celestrak_constellation(_system, _format), do: :erlang.nif_error(:nif_not_loaded)
  def data_parse_celestrak_gp_response(_bytes, _format), do: :erlang.nif_error(:nif_not_loaded)

  def data_validate_exact_product_set(_expected, _available), do: :erlang.nif_error(:nif_not_loaded)
  def data_validate_product_identity_catalog_details(_identity_fields), do: :erlang.nif_error(:nif_not_loaded)

  def data_product_request_target(_source, _url), do: :erlang.nif_error(:nif_not_loaded)

  def data_resolve_product_redirect(_source, _current, _location, _redirects_followed),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_catalog_source_continues(_outcome), do: :erlang.nif_error(:nif_not_loaded)
  def data_summarize_catalog_sources(_outcomes), do: :erlang.nif_error(:nif_not_loaded)
  def data_acquisition_failure_kinds, do: :erlang.nif_error(:nif_not_loaded)
  def data_center_absence_reasons, do: :erlang.nif_error(:nif_not_loaded)
  def data_acquisition_failure_from_status(_status, _credentials_stated), do: :erlang.nif_error(:nif_not_loaded)
  def data_transport_failure_known(_kind), do: :erlang.nif_error(:nif_not_loaded)

  def data_acquisition_failure_outcome(_kind, _source, _status, _transport, _url),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_candidate_walk_step(_candidates, _sources, _attempts), do: :erlang.nif_error(:nif_not_loaded)
  def data_common_issue_step(_centers, _target, _at_least, _outcomes), do: :erlang.nif_error(:nif_not_loaded)
  def data_cache_layout_root, do: :erlang.nif_error(:nif_not_loaded)
  def data_cache_product_relpath(_identity_fields, _source), do: :erlang.nif_error(:nif_not_loaded)
  def data_product_identity_key(_identity_fields), do: :erlang.nif_error(:nif_not_loaded)
  def data_cache_lookup_alternatives(_identity_fields), do: :erlang.nif_error(:nif_not_loaded)

  def data_is_served_by_cached(_identity_fields, _source, _entry_source, _entry_identity_fields),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_exact_cache_open(_path, _identity_fields, _source, _timeout_ms), do: :erlang.nif_error(:nif_not_loaded)

  def data_exact_cache_begin_single_flight(
        _path,
        _identity_fields,
        _source,
        _poll_interval_ms,
        _heartbeat_interval_ms,
        _liveness_timeout_ms,
        _wait_timeout_ms,
        _replace_entry,
        _replace_unreadable
      ), do: :erlang.nif_error(:nif_not_loaded)

  def data_exact_cache_poll_single_flight(_flight), do: :erlang.nif_error(:nif_not_loaded)

  def data_exact_cache_prune(_cache_root, _max_age_s, _max_total_bytes, _path_grace_s, _dry_run),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_exact_cache_read(_cache), do: :erlang.nif_error(:nif_not_loaded)

  def data_exact_cache_read_unlocked(_path, _identity_fields, _source), do: :erlang.nif_error(:nif_not_loaded)

  def data_exact_cache_publish(_cache, _product, _archive, _provenance), do: :erlang.nif_error(:nif_not_loaded)

  def data_exact_cache_cleanup(_cache), do: :erlang.nif_error(:nif_not_loaded)
  def data_exact_cache_close(_cache), do: :erlang.nif_error(:nif_not_loaded)
  def data_exact_cache_owner_heartbeat(_owner), do: :erlang.nif_error(:nif_not_loaded)

  def data_exact_cache_owner_publish(_owner, _product, _archive, _provenance), do: :erlang.nif_error(:nif_not_loaded)

  def data_exact_cache_owner_abandon(_owner), do: :erlang.nif_error(:nif_not_loaded)
  def data_open_mirror_catalog_details(_center, _product), do: :erlang.nif_error(:nif_not_loaded)
  def data_center_entry(_code), do: :erlang.nif_error(:nif_not_loaded)
  def data_default_sample(_center, _product_type), do: :erlang.nif_error(:nif_not_loaded)
  def data_product_solution_class(_center, _product_type), do: :erlang.nif_error(:nif_not_loaded)
  def data_product_solution_class_catalog_details(_center, _product_type), do: :erlang.nif_error(:nif_not_loaded)

  def data_sp3_content_start_convention(_center, _year, _month, _day, _issue), do: :erlang.nif_error(:nif_not_loaded)

  def data_sp3_content_start_convention_catalog_details(_center, _year, _month, _day, _issue),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_default_sample_for_date(_center, _product_type, _year, _month, _day), do: :erlang.nif_error(:nif_not_loaded)

  def data_supported_samples(_center, _product_type, _year, _month, _day, _issue),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_default_sample_for_issue(_center, _product_type, _year, _month, _day, _issue),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_product_identity(_center, _product_type, _year, _month, _day, _sample, _issue),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_product_identity_catalog_details(_center, _product_type, _year, _month, _day, _sample, _issue),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_distribution_location_for_identity(_identity_fields, _source), do: :erlang.nif_error(:nif_not_loaded)

  def data_distribution_location_for_identity_catalog_details(_identity_fields, _source),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_product_request_catalog_details(_identity_fields, _sources), do: :erlang.nif_error(:nif_not_loaded)

  def data_ultra_sp3_locations(_center, _year, _month, _day, _issue), do: :erlang.nif_error(:nif_not_loaded)

  def data_archive_compression(_center, _product_type), do: :erlang.nif_error(:nif_not_loaded)
  def data_unix_compress_decompress(_archive, _limit), do: :erlang.nif_error(:nif_not_loaded)
  def data_gps_week(_year, _month, _day), do: :erlang.nif_error(:nif_not_loaded)
  def data_product_date_from_gps_week_day_catalog_details(_week, _day), do: :erlang.nif_error(:nif_not_loaded)
  def data_day_of_year(_year, _month, _day), do: :erlang.nif_error(:nif_not_loaded)
  def data_predicted_day_offset(_center), do: :erlang.nif_error(:nif_not_loaded)

  def data_canonical_filename(_center, _product_type, _year, _month, _day, _sample, _issue),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_archive_url(_center, _product_type, _year, _month, _day, _sample, _issue),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_gim_date_candidates(_center, _year, _month, _day, _lookback), do: :erlang.nif_error(:nif_not_loaded)

  def data_ultra_issue_candidates(_center, _year, _month, _day, _hour, _minute, _second),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_ultra_issue_candidates_catalog_details(_center, _year, _month, _day, _hour, _minute, _second),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_latest_ultra_issue_catalog_details(_center, _year, _month, _day, _hour, _minute, _second, _available),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_predicted_ionex_line_candidates(_year, _month, _day, _sample), do: :erlang.nif_error(:nif_not_loaded)

  def data_publication_listing_urls(_center, _product, _year, _month, _day), do: :erlang.nif_error(:nif_not_loaded)

  def data_parse_archive_listing(_body), do: :erlang.nif_error(:nif_not_loaded)

  def data_parse_archive_listing_catalog_details(_body), do: :erlang.nif_error(:nif_not_loaded)

  def data_station_obs_filename_catalog_details(_station, _year, _month, _day, _sample),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_newest_published_product(_center, _product, _objects), do: :erlang.nif_error(:nif_not_loaded)
  def data_newest_published_product_catalog_details(_center, _product, _objects), do: :erlang.nif_error(:nif_not_loaded)

  def data_published_issue_age_minutes(
        _year,
        _month,
        _day,
        _issue,
        _filename,
        _now_year,
        _now_month,
        _now_day,
        _now_hour,
        _now_minute,
        _now_second
      ), do: :erlang.nif_error(:nif_not_loaded)

  def data_next_issue_due(_center, _product, _year, _month, _day, _hour, _minute, _second),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_next_issue_due_catalog_details(_center, _product, _year, _month, _day, _hour, _minute, _second),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_resolve_first_published(_candidates, _objects), do: :erlang.nif_error(:nif_not_loaded)

  def data_skadi_source_entry, do: :erlang.nif_error(:nif_not_loaded)
  def data_space_weather_source_entry, do: :erlang.nif_error(:nif_not_loaded)
  def data_space_weather_filename(_product), do: :erlang.nif_error(:nif_not_loaded)
  def data_space_weather_archive_url(_product), do: :erlang.nif_error(:nif_not_loaded)
  def data_space_weather_cache_relpath(_product), do: :erlang.nif_error(:nif_not_loaded)
  def data_skadi_tile_id(_lat_index, _lon_index), do: :erlang.nif_error(:nif_not_loaded)
  def data_skadi_tile_id_catalog_details(_lat_index, _lon_index), do: :erlang.nif_error(:nif_not_loaded)
  def data_skadi_band(_lat_index), do: :erlang.nif_error(:nif_not_loaded)
  def data_skadi_archive_url(_lat_index, _lon_index), do: :erlang.nif_error(:nif_not_loaded)
  def data_terrain_tile_index(_lat_deg, _lon_deg), do: :erlang.nif_error(:nif_not_loaded)

  def data_terrain_tile_index_catalog_details(_lat_deg, _lon_deg), do: :erlang.nif_error(:nif_not_loaded)
  def data_dted_tile_filename(_lat_index, _lon_index), do: :erlang.nif_error(:nif_not_loaded)
  def data_dted_block_dir(_lat_index, _lon_index), do: :erlang.nif_error(:nif_not_loaded)
  def data_dted_cache_relpath(_lat_index, _lon_index), do: :erlang.nif_error(:nif_not_loaded)
  def data_parse_skadi_tile_id(_tile_id), do: :erlang.nif_error(:nif_not_loaded)
  def data_parse_skadi_tile_id_catalog_details(_tile_id), do: :erlang.nif_error(:nif_not_loaded)
  def data_hgt_to_dted(_lat_index, _lon_index, _hgt), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_undulation_rad(_lat_rad, _lon_rad), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_undulations_rad(_points_rad), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_undulations_deg(_points_deg), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_orthometric_height_m(_ellipsoidal_height, _lat_rad, _lon_rad), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_coarse_undulation_rad(_lat_rad, _lon_rad), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_coarse_undulations_rad(_points_rad), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_coarse_undulations_deg(_points_deg), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_coarse_orthometric_height_m(_ellipsoidal_height, _lat_rad, _lon_rad), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_coarse_ellipsoidal_height_m(_orthometric_height, _lat_rad, _lon_rad), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_ellipsoidal_height_m(_orthometric_height, _lat_rad, _lon_rad), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_from_text(_text), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_from_egm96_dac(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_from_proj_egm96_gtx(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_from_egm2008_raster(_bytes, _spacing), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_from_egm2008_raster_window(_bytes, _spacing, _lat_min_deg, _lon_min_deg, _n_lat, _n_lon),
    do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_new(_lat_min_deg, _lon_min_deg, _dlat_deg, _dlon_deg, _n_lat, _n_lon, _values_m),
    do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_undulation_deg(_handle, _lat_deg, _lon_deg), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_undulation_rad(_handle, _lat_rad, _lon_rad), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_undulation_proj_rad(_handle, _lat_rad, _lon_rad, _arithmetic), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_undulations_deg(_handle, _points_deg), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_undulations_rad(_handle, _points_rad), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_orthometric_height_deg(_handle, _ellipsoidal_height_m, _lat_deg, _lon_deg),
    do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_ellipsoidal_height_deg(_handle, _orthometric_height_m, _lat_deg, _lon_deg),
    do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_orthometric_height_rad(_handle, _ellipsoidal_height_m, _lat_rad, _lon_rad),
    do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_ellipsoidal_height_rad(_handle, _orthometric_height_m, _lat_rad, _lon_rad),
    do: :erlang.nif_error(:nif_not_loaded)

  def sgp4_default_opsmode, do: :erlang.nif_error(:nif_not_loaded)

  def sgp4_propagate_batch(_tle_maps, _times_minutes, _opsmode), do: :erlang.nif_error(:nif_not_loaded)

  def sgp4_propagate_batch_parallel(_tle_maps, _times_minutes, _opsmode), do: :erlang.nif_error(:nif_not_loaded)

  def sgp4_propagate_with_decay_latch(_tle_map, _times, _opsmode, _latch), do: :erlang.nif_error(:nif_not_loaded)

  def sgp4_julian_date(_unix_microseconds), do: :erlang.nif_error(:nif_not_loaded)

  def sgp4_propagate_jd(_tle_map, _dates, _opsmode), do: :erlang.nif_error(:nif_not_loaded)

  def sgp4_propagate_utc_batch(_tle_maps, _datetimes, _opsmode, _parallel), do: :erlang.nif_error(:nif_not_loaded)

  def tle_encode_catalog_number(_catalog_number), do: :erlang.nif_error(:nif_not_loaded)

  def tle_decode_catalog_number(_field), do: :erlang.nif_error(:nif_not_loaded)

  def sgp4_decay_latch_new, do: :erlang.nif_error(:nif_not_loaded)
  def sgp4_decay_latch_first_failing_minutes(_latch), do: :erlang.nif_error(:nif_not_loaded)
  def sgp4_decay_latch_clear(_latch), do: :erlang.nif_error(:nif_not_loaded)

  def sgp4_fit_tle(_samples, _config), do: :erlang.nif_error(:nif_not_loaded)

  def nmea_parse_sentence(_line), do: :erlang.nif_error(:nif_not_loaded)

  def nmea_parse(_text), do: :erlang.nif_error(:nif_not_loaded)

  def nmea_group_epochs(_text), do: :erlang.nif_error(:nif_not_loaded)

  def nmea_accumulator_new(_date, _max_sentences_per_epoch), do: :erlang.nif_error(:nif_not_loaded)

  def nmea_accumulator_push(_handle, _bytes), do: :erlang.nif_error(:nif_not_loaded)

  def nmea_accumulator_finish(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def nmea_accumulator_finish_with_output(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def nmea_accumulator_retained_len(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def nmea_write_gga(_gga), do: :erlang.nif_error(:nif_not_loaded)

  def civil_utc_instant_split(_year, _month, _day, _hour, _minute, _second), do: :erlang.nif_error(:nif_not_loaded)

  def civil_utc_instant_split_detailed(_year, _month, _day, _hour, _minute, _second),
    do: :erlang.nif_error(:nif_not_loaded)

  def space_weather_parse(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def space_weather_space_weather_at(_handle, _epoch_j2000_s), do: :erlang.nif_error(:nif_not_loaded)

  def space_weather_sample_at(_handle, _epoch_j2000_s), do: :erlang.nif_error(:nif_not_loaded)

  def space_weather_sample_at_with_policy(_handle, _epoch_j2000_s, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def space_weather_ap_array_at(_handle, _epoch_j2000_s), do: :erlang.nif_error(:nif_not_loaded)

  def space_weather_ap_history_at_with_policy(_handle, _epoch_j2000_s, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def space_weather_diagnostics(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def space_weather_coverage(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def space_weather_to_csv_text(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def space_weather_to_txt_text(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def ntrip_config_new(_config), do: :erlang.nif_error(:nif_not_loaded)
  def ntrip_request_bytes(_config), do: :erlang.nif_error(:nif_not_loaded)
  def ntrip_request_headers(_config), do: :erlang.nif_error(:nif_not_loaded)
  def ntrip_machine_new(_config), do: :erlang.nif_error(:nif_not_loaded)
  def ntrip_machine_push(_machine, _bytes), do: :erlang.nif_error(:nif_not_loaded)
  def ntrip_machine_push_short(_machine, _bytes), do: :erlang.nif_error(:nif_not_loaded)
  def ntrip_machine_finish(_machine), do: :erlang.nif_error(:nif_not_loaded)

  def ntrip_machine_gga(_machine, _now_s, _position, _utc_seconds_of_day), do: :erlang.nif_error(:nif_not_loaded)

  def ntrip_machine_reset(_machine), do: :erlang.nif_error(:nif_not_loaded)
  def ntrip_machine_state(_machine), do: :erlang.nif_error(:nif_not_loaded)

  def ntrip_classify_http_response(_status, _reason, _headers), do: :erlang.nif_error(:nif_not_loaded)

  def ntrip_parse_sourcetable(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def ntrip_sourcetable_to_text(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def ntrip_format_gga(_position, _utc_seconds_of_day), do: :erlang.nif_error(:nif_not_loaded)
  def rtcm_assembler_new(_policy), do: :erlang.nif_error(:nif_not_loaded)
  def rtcm_assembler_push_all(_assembler, _bytes), do: :erlang.nif_error(:nif_not_loaded)
  def rtcm_assembler_finish(_assembler), do: :erlang.nif_error(:nif_not_loaded)
  def rtcm_assembler_diagnostics(_assembler), do: :erlang.nif_error(:nif_not_loaded)
  def rtcm_to_broadcast_record(_type, _fields, _full_week), do: :erlang.nif_error(:nif_not_loaded)
  def rtcm_glonass_code_phase_biases_m(_fields), do: :erlang.nif_error(:nif_not_loaded)
  def rtcm_assembler_push(_assembler, _bytes), do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_decode_messages(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_decode_stream(_bytes, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_decode_message(_bytes, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_message_number(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_lli_bits, do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_minimum_lock_time_ms(_kind, _indicator), do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_derive_lli(_previous_min_lock_time_ms, _elapsed_ms, _current_min_lock_time_ms, _half_cycle_ambiguity),
    do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_msm_epoch_dt_ms(_system, _previous, _current), do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_msm_signal_rinex_code(_system, _signal_id), do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_msm_lli(_messages), do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_ssr_vtec_evaluate(_fields, _receiver_ecef_m, _satellite_transmit_ecef_m, _gps_seconds_of_day, _frequency_hz),
    do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_glonass_to_broadcast_record(_fields, _reception_gpst_j2000_s), do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_decode_frame(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_encode_frame_body(_bytes, _reserved), do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_encode_message(_kind, _fields), do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_encode(_kind, _fields), do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_encode_with_policy(_kind, _fields, _policy), do: :erlang.nif_error(:nif_not_loaded)

  def rtcm_encode_frame(_kind, _fields), do: :erlang.nif_error(:nif_not_loaded)

  def exact_epoch_new(_seconds, _attoseconds), do: :erlang.nif_error(:nif_not_loaded)
  def exact_epoch_checked_add_seconds(_handle, _seconds), do: :erlang.nif_error(:nif_not_loaded)
  def exact_epoch_checked_sub_seconds(_handle, _seconds), do: :erlang.nif_error(:nif_not_loaded)
  def exact_epoch_split_julian_date(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def exact_epoch_compare(_later, _earlier), do: :erlang.nif_error(:nif_not_loaded)
  def exact_epoch_query_equal(_left, _right), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_solve_moving_baseline(_epoch_terms, _opts, _receiver_antenna_corrections),
    do: :erlang.nif_error(:nif_not_loaded)

  # --- generic data-driven trust-region least squares ----------------

  def trls_solve(
        _kind,
        _a,
        _b,
        _m,
        _n,
        _t,
        _y,
        _degree,
        _x0,
        _loss,
        _f_scale,
        _x_scale_kind,
        _x_scale_values,
        _max_nfev,
        _ftol,
        _xtol,
        _gtol,
        _backend
      ), do: :erlang.nif_error(:nif_not_loaded)

  def trls_solve_drop_one(
        _kind,
        _a,
        _b,
        _m,
        _n,
        _t,
        _y,
        _degree,
        _x0,
        _loss,
        _f_scale,
        _x_scale_kind,
        _x_scale_values,
        _max_nfev,
        _ftol,
        _xtol,
        _gtol,
        _backend
      ), do: :erlang.nif_error(:nif_not_loaded)

  def trls_solve_with_options(
        _kind,
        _a,
        _b,
        _m,
        _n,
        _t,
        _y,
        _degree,
        _x0,
        _loss,
        _f_scale,
        _x_scale_kind,
        _x_scale_values,
        _max_nfev,
        _ftol,
        _xtol,
        _gtol,
        _backend,
        _subproblem,
        _diff_step_kind,
        _diff_step_values,
        _diff_step_scaling
      ), do: :erlang.nif_error(:nif_not_loaded)

  def trls_solve_drop_one_with_options(
        _kind,
        _a,
        _b,
        _m,
        _n,
        _t,
        _y,
        _degree,
        _x0,
        _loss,
        _f_scale,
        _x_scale_kind,
        _x_scale_values,
        _max_nfev,
        _ftol,
        _xtol,
        _gtol,
        _backend,
        _subproblem,
        _diff_step_kind,
        _diff_step_values,
        _diff_step_scaling
      ), do: :erlang.nif_error(:nif_not_loaded)

  def trls_solve_lsq_trust_region_lmpar(_n, _m, _uf, _s, _vt, _delta, _initial_alpha),
    do: :erlang.nif_error(:nif_not_loaded)

  def trls_compute_absolute_step_2point(_x0, _f0, _diff_step_kind, _diff_step_values, _x_scale),
    do: :erlang.nif_error(:nif_not_loaded)

  def trls_lsq_linear_bvls(_a, _b, _m, _n, _lb, _ub, _tol, _max_iter, _start_kind, _start_params, _start_mask),
    do: :erlang.nif_error(:nif_not_loaded)

  def trls_nnls(_a, _b, _m, _n, _max_iter, _start_kind, _start_params, _start_mask),
    do: :erlang.nif_error(:nif_not_loaded)

  def trls_qp_default_options, do: :erlang.nif_error(:nif_not_loaded)

  def trls_solve_dense_qp(_h, _c, _eq, _ineq, _lb, _ub, _tolerance, _max_steps), do: :erlang.nif_error(:nif_not_loaded)

  # --- covariance / geometry from a Jacobian -------------------------

  def covariance_normal_covariance(_jacobian, _variance_scale), do: :erlang.nif_error(:nif_not_loaded)

  def covariance_hessian_trace(_jacobian), do: :erlang.nif_error(:nif_not_loaded)

  def covariance_from_jacobian(_jacobian, _cost), do: :erlang.nif_error(:nif_not_loaded)

  def covariance_error_ellipse_2x2(_covariance_2x2, _confidence), do: :erlang.nif_error(:nif_not_loaded)

  # --- DOP convention ------------------------------------------------

  def geometry_dop_with_convention(_rows, _receiver_lat_rad, _receiver_lon_rad, _convention),
    do: :erlang.nif_error(:nif_not_loaded)

  # --- residual-distribution diagnostics -----------------------------

  def normality_skewness(_x, _bias), do: :erlang.nif_error(:nif_not_loaded)

  def normality_kurtosis(_x, _fisher, _bias), do: :erlang.nif_error(:nif_not_loaded)

  def normality_moments(_x, _fisher, _bias), do: :erlang.nif_error(:nif_not_loaded)

  def normality_jarque_bera(_x), do: :erlang.nif_error(:nif_not_loaded)

  def normality_shapiro_wilk(_x), do: :erlang.nif_error(:nif_not_loaded)

  # --- scalar estimation and detection primitives --------------------

  def estimation_mad_gaussian_consistency, do: :erlang.nif_error(:nif_not_loaded)

  def estimation_alpha_beta_steady_state_gains(_tracking_index), do: :erlang.nif_error(:nif_not_loaded)

  def estimation_alpha_beta_predict(_state, _dt), do: :erlang.nif_error(:nif_not_loaded)

  def estimation_alpha_beta_apply_measurement(_predicted, _measurement, _dt, _gains),
    do: :erlang.nif_error(:nif_not_loaded)

  def estimation_alpha_beta_filter_step(_state, _measurement, _dt, _gains), do: :erlang.nif_error(:nif_not_loaded)

  def estimation_kalman_cv_steady_state_gains(_tracking_index, _dt, _measurement_variance),
    do: :erlang.nif_error(:nif_not_loaded)

  def estimation_normalized_innovation(_innovation, _innovation_variance), do: :erlang.nif_error(:nif_not_loaded)

  def estimation_nis(_innovation, _innovation_variance), do: :erlang.nif_error(:nif_not_loaded)

  def estimation_nis_expected_value(_dof), do: :erlang.nif_error(:nif_not_loaded)

  def estimation_nis_gate_threshold(_dof, _confidence), do: :erlang.nif_error(:nif_not_loaded)

  def estimation_nis_gate(_innovation, _innovation_variance, _dof, _confidence), do: :erlang.nif_error(:nif_not_loaded)

  def estimation_mad(_values, _scale_floor), do: :erlang.nif_error(:nif_not_loaded)

  def estimation_ewma(_previous, _sample, _alpha), do: :erlang.nif_error(:nif_not_loaded)

  def estimation_ewma_power_of_two(_previous, _sample, _shift), do: :erlang.nif_error(:nif_not_loaded)

  def estimation_cfar_ca_multiplier_from_pfa(_searched_cells, _false_alarm_probability),
    do: :erlang.nif_error(:nif_not_loaded)

  def estimation_cfar_ca_pfa_from_multiplier(_searched_cells, _multiplier), do: :erlang.nif_error(:nif_not_loaded)

  def estimation_cfar_ca_threshold(_searched_cells, _false_alarm_probability, _noise_level),
    do: :erlang.nif_error(:nif_not_loaded)

  def estimation_cfar_ca_false_alarm_probability(_searched_cells, _threshold, _noise_level),
    do: :erlang.nif_error(:nif_not_loaded)

  # --- no-IMU track filter and RTS smoother --------------------------

  def track_filter_config_new(_config), do: :erlang.nif_error(:nif_not_loaded)

  def track_filter_config_from_position(_config), do: :erlang.nif_error(:nif_not_loaded)

  def track_filter_new(_config), do: :erlang.nif_error(:nif_not_loaded)

  def track_filter_state(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def track_filter_dimension(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def track_filter_acceleration_variance_spectral_density_m2_s3(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def track_filter_predict(_handle, _dt_s), do: :erlang.nif_error(:nif_not_loaded)

  def track_filter_predict_recorded(_handle, _dt_s, _history), do: :erlang.nif_error(:nif_not_loaded)

  def track_filter_position_innovation(_handle, _position_m, _covariance_m2), do: :erlang.nif_error(:nif_not_loaded)

  def track_filter_state_innovation(_handle, _state, _covariance), do: :erlang.nif_error(:nif_not_loaded)

  def track_filter_update_position(_handle, _position_m, _covariance_m2), do: :erlang.nif_error(:nif_not_loaded)

  def track_filter_update_state(_handle, _state, _covariance), do: :erlang.nif_error(:nif_not_loaded)

  def track_filter_update_position_gated(_handle, _position_m, _covariance_m2, _confidence),
    do: :erlang.nif_error(:nif_not_loaded)

  def track_filter_update_position_recorded(_handle, _position_m, _covariance_m2, _history),
    do: :erlang.nif_error(:nif_not_loaded)

  def track_filter_update_position_gated_recorded(_handle, _position_m, _covariance_m2, _confidence, _history),
    do: :erlang.nif_error(:nif_not_loaded)

  def track_filter_record_prediction_only(_handle, _history), do: :erlang.nif_error(:nif_not_loaded)

  def track_rts_history_builder_new, do: :erlang.nif_error(:nif_not_loaded)

  def track_rts_history_builder_from_filter(_filter), do: :erlang.nif_error(:nif_not_loaded)

  def track_rts_history_builder_finish(_builder), do: :erlang.nif_error(:nif_not_loaded)

  def track_rts_history_epoch_count(_history), do: :erlang.nif_error(:nif_not_loaded)

  def track_rts_history_epochs(_history), do: :erlang.nif_error(:nif_not_loaded)

  def track_smooth_rts(_history), do: :erlang.nif_error(:nif_not_loaded)

  def track_smoothed_epoch_count(_track), do: :erlang.nif_error(:nif_not_loaded)

  def track_smoothed_epochs(_track), do: :erlang.nif_error(:nif_not_loaded)

  # --- source localization -------------------------------------------

  def source_localization_locate(_sensors, _arrival_times_s, _propagation_speed_m_s, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def source_localization_locate_batch(_sensors, _arrival_times_s, _propagation_speed_m_s, _options, _parallel),
    do: :erlang.nif_error(:nif_not_loaded)

  def source_localization_closed_form_initial_guess(_sensors, _arrival_times_s, _propagation_speed_m_s, _mode),
    do: :erlang.nif_error(:nif_not_loaded)

  def source_localization_dop(_sensors, _source_position_m, _propagation_speed_m_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def source_localization_crlb(_sensors, _source_position_m, _propagation_speed_m_s, _timing_sigma_s),
    do: :erlang.nif_error(:nif_not_loaded)

  # --- batch observable prediction -----------------------------------

  # --- leap-second accessors -----------------------------------------

  def gps_utc_offset_s(_year, _month, _day), do: :erlang.nif_error(:nif_not_loaded)

  def tai_utc_offset_s(_year, _month, _day), do: :erlang.nif_error(:nif_not_loaded)

  # --- EGM96 geoid ---------------------------------------------------

  def egm96_undulation_rad(_lat_rad, _lon_rad), do: :erlang.nif_error(:nif_not_loaded)

  def egm96_undulations_rad(_points_rad), do: :erlang.nif_error(:nif_not_loaded)

  def egm96_undulations_deg(_points_deg), do: :erlang.nif_error(:nif_not_loaded)

  def egm96_orthometric_height(_ellipsoidal_height, _lat_rad, _lon_rad), do: :erlang.nif_error(:nif_not_loaded)

  def egm96_ellipsoidal_height(_orthometric_height, _lat_rad, _lon_rad), do: :erlang.nif_error(:nif_not_loaded)

  # --- ground-observer Sun/Moon geometry -----------------------------

  def bodies_sun_moon_gcrs(_epoch), do: :erlang.nif_error(:nif_not_loaded)
  def bodies_sun_moon_gcrs_at(_epoch), do: :erlang.nif_error(:nif_not_loaded)
  def bodies_sun_moon_gcrs_at_tdb_seconds(_epoch), do: :erlang.nif_error(:nif_not_loaded)
  def gcrs_to_mean_of_date_matrix(_datetime), do: :erlang.nif_error(:nif_not_loaded)
  def mean_of_date_to_gcrs_matrix(_datetime), do: :erlang.nif_error(:nif_not_loaded)
  def tdb_minus_tt_seconds(_epoch), do: :erlang.nif_error(:nif_not_loaded)
  def tdb_from_tt_j2000_seconds(_epoch), do: :erlang.nif_error(:nif_not_loaded)
  def tt_from_tdb_j2000_seconds(_epoch), do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_moon_shadow_fraction(_satellite, _sun, _moon), do: :erlang.nif_error(:nif_not_loaded)
  def eclipse_shadow_fraction_with_moon(_satellite, _sun, _moon), do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_shadow_fraction_with_model_and_moon(_satellite, _sun, _moon, _model),
    do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_status_with_moon(_satellite, _sun, _moon), do: :erlang.nif_error(:nif_not_loaded)
  def eclipse_status_with_model_and_moon(_satellite, _sun, _moon, _model), do: :erlang.nif_error(:nif_not_loaded)
  def eclipse_shadow_fraction_with_gradient(_satellite, _sun), do: :erlang.nif_error(:nif_not_loaded)
  def eclipse_shadow_fraction_with_model_and_gradient(_satellite, _sun, _model), do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_shadow_fraction_with_model_moon_and_gradient(_satellite, _sun, _moon, _model),
    do: :erlang.nif_error(:nif_not_loaded)

  def de_load(_path), do: :erlang.nif_error(:nif_not_loaded)
  def de_from_bytes(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def de_gm_m3_s2(_handle, _body), do: :erlang.nif_error(:nif_not_loaded)
  def de_sun_moon_at_tdb_seconds(_handle, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def de_sun_moon_positions_at_tdb_seconds(_handle, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def de_version(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def de_record_size(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def de_coverage_tdb_seconds(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def de_constants(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def de_astronomical_unit_m(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def de_earth_moon_mass_ratio(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def analytic_circular_elements_from_cartesian(_value, _position, _options), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_circular_elements_to_cartesian(_value, _position), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_eccentricity(_value), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_keplerian_elements_from_cartesian(_value, _position, _options), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_keplerian_elements_to_cartesian(_value, _position), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_zonal_earth, do: :erlang.nif_error(:nif_not_loaded)
  def analytic_eckstein_hechler_default, do: :erlang.nif_error(:nif_not_loaded)
  def analytic_brouwer_lyddane_default, do: :erlang.nif_error(:nif_not_loaded)
  def analytic_eckstein_hechler_mean_elements(_value, _position, _options), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_eckstein_hechler_osculating_elements(_value, _position), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_eckstein_hechler_new(_value, _position, _options), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_eckstein_hechler_from_mean_elements(_value, _position, _options), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_eckstein_hechler_propagate(_value, _position), do: :erlang.nif_error(:nif_not_loaded)

  def analytic_eckstein_hechler_propagator_osculating_elements(_value, _position),
    do: :erlang.nif_error(:nif_not_loaded)

  def analytic_eckstein_hechler_ephemeris(_value, _position), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_eckstein_hechler_propagator_epoch_tdb_seconds(_value), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_eckstein_hechler_propagator_mean_elements(_value), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_eckstein_hechler_propagator_gravity(_value), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_brouwer_lyddane_mean_elements(_value, _position, _options), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_brouwer_lyddane_osculating_elements(_value, _position), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_brouwer_lyddane_new(_value, _position, _options, _extra), do: :erlang.nif_error(:nif_not_loaded)

  def analytic_brouwer_lyddane_from_mean_elements(_value, _position, _options, _extra),
    do: :erlang.nif_error(:nif_not_loaded)

  def analytic_brouwer_lyddane_propagate(_value, _position), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_brouwer_lyddane_propagator_osculating_elements(_value, _position), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_brouwer_lyddane_ephemeris(_value, _position), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_brouwer_lyddane_propagator_epoch_tdb_seconds(_value), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_brouwer_lyddane_propagator_mean_elements(_value), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_brouwer_lyddane_propagator_gravity(_value), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_brouwer_lyddane_propagator_m2_rad_s2(_value), do: :erlang.nif_error(:nif_not_loaded)

  def force_builtin_model(_model), do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom2_named(_kind, _coefficients), do: :erlang.nif_error(:nif_not_loaded)
  def force_model_new(_description), do: :erlang.nif_error(:nif_not_loaded)
  def force_composite(_models), do: :erlang.nif_error(:nif_not_loaded)
  def force_parameters(_model), do: :erlang.nif_error(:nif_not_loaded)
  def force_parameter_count(_model), do: :erlang.nif_error(:nif_not_loaded)
  def force_acceleration(_model, _state, _de), do: :erlang.nif_error(:nif_not_loaded)
  def force_acceleration_with_parameters(_model, _parameters, _state, _de), do: :erlang.nif_error(:nif_not_loaded)
  def force_acceleration_partials(_model, _parameters, _state, _de), do: :erlang.nif_error(:nif_not_loaded)
  def force_parameter_partials(_model, _parameters, _state, _de), do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom2_coefficient_count(_n_d, _n_b), do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom2_parameter_names(_n_d, _n_b), do: :erlang.nif_error(:nif_not_loaded)
  def force_partials_zeros, do: :erlang.nif_error(:nif_not_loaded)
  def force_partials_position_only(_matrix), do: :erlang.nif_error(:nif_not_loaded)
  def force_empirical_parameter_name(_axis, _harmonic), do: :erlang.nif_error(:nif_not_loaded)
  def force_empirical_constant_terms, do: :erlang.nif_error(:nif_not_loaded)
  def force_empirical_all_terms, do: :erlang.nif_error(:nif_not_loaded)
  def force_empirical_with_zero_terms(_terms), do: :erlang.nif_error(:nif_not_loaded)
  def force_empirical_with_term(_terms, _axis, _harmonic, _value), do: :erlang.nif_error(:nif_not_loaded)
  def force_empirical_coefficient(_terms, _axis, _harmonic), do: :erlang.nif_error(:nif_not_loaded)

  def force_ecom1_coefficients_from_array(_values), do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom1_coefficients_to_array(_values), do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom1_coefficients_names, do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom1_coefficients_parameter_names, do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom2_d2b1_coefficients_from_array(_values), do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom2_d2b1_coefficients_to_array(_values), do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom2_d2b1_coefficients_names, do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom2_d2b1_coefficients_parameter_names, do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom2_d4b1_coefficients_from_array(_values), do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom2_d4b1_coefficients_to_array(_values), do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom2_d4b1_coefficients_names, do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom2_d4b1_coefficients_parameter_names, do: :erlang.nif_error(:nif_not_loaded)

  def force_ecom1_acceleration_with_sun(_description, _position, _velocity, _sun),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_ecom1_acceleration_partials_with_sun(_description, _position, _velocity, _sun),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_ecom1_parameter_partials_with_sun(_description, _position, _velocity, _sun),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_ecom1_acceleration_with_sun_moon(_description, _position, _velocity, _sun, _moon),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_ecom1_acceleration_partials_with_sun_moon(_description, _position, _velocity, _sun, _moon),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_ecom1_parameter_partials_with_sun_moon(_description, _position, _velocity, _sun, _moon),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_ecom2_acceleration_with_sun(_description, _position, _velocity, _sun),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_ecom2_acceleration_partials_with_sun(_description, _position, _velocity, _sun),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_ecom2_parameter_partials_with_sun(_description, _position, _velocity, _sun),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_ecom2_acceleration_with_sun_moon(_description, _position, _velocity, _sun, _moon),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_ecom2_acceleration_partials_with_sun_moon(_description, _position, _velocity, _sun, _moon),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_ecom2_parameter_partials_with_sun_moon(_description, _position, _velocity, _sun, _moon),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_cr_parameter, do: :erlang.nif_error(:nif_not_loaded)

  def force_solar_acceleration_with_sun_moon(_description, _position, _sun, _moon),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_earth_acceleration_with_sun_moon(_description, _state, _sun, _moon), do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_integration_defaults, do: :erlang.nif_error(:nif_not_loaded)
  def orbit_parameter_fit_integration_defaults, do: :erlang.nif_error(:nif_not_loaded)
  def integration_defaults, do: :erlang.nif_error(:nif_not_loaded)
  def variational_epoch_from_tdb_seconds(_initial, _target), do: :erlang.nif_error(:nif_not_loaded)

  def propagate_variational_states(_initial, _epochs, _equations, _integrator, _options, _de),
    do: :erlang.nif_error(:nif_not_loaded)

  def propagate_to_with_context(_initial, _target, _options), do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  def dense_output_eval(_handle, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  def dense_output_coverage(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def attitude_trajectory_validate(_trajectory), do: :erlang.nif_error(:nif_not_loaded)
  def attitude_trajectory_sample(_trajectory, _t_s), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_attitude(_law, _trajectory, _t_s), do: :erlang.nif_error(:nif_not_loaded)

  def propagate_state_nodes(_initial, _epochs, _options), do: :erlang.nif_error(:nif_not_loaded)

  def attitude_nominal_yaw(_position, _velocity, _sun), do: :erlang.nif_error(:nif_not_loaded)
  def attitude_dyb_axes(_position, _sun), do: :erlang.nif_error(:nif_not_loaded)
  def attitude_gps_iia_default_yaw_rate_rad_s(_prn), do: :erlang.nif_error(:nif_not_loaded)
  def attitude_block_from_igs_name(_name), do: :erlang.nif_error(:nif_not_loaded)

  def attitude_block_from_constellation_block_type(_system, _block_type, _orbit_class),
    do: :erlang.nif_error(:nif_not_loaded)

  def attitude_block_igs_name(_block), do: :erlang.nif_error(:nif_not_loaded)
  def attitude_block_system(_block), do: :erlang.nif_error(:nif_not_loaded)
  def attitude_law_for_block(_block, _prn), do: :erlang.nif_error(:nif_not_loaded)
  def attitude_gps_iia_default_yaw_bias_rad, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_gps_iir_default_yaw_rate_rad_s, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_gps_iif_default_yaw_rate_rad_s, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_gps_iif_default_yaw_bias_rad, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_gps_shadow_limit_rad, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_glonass_m_default_yaw_rate_rad_s, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_glonass_m_shadow_limit_rad, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_galileo_iov_beta_x_rad, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_galileo_iov_beta_y_rad, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_gps_iii_beta_x_rad, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_gps_iii_beta_y_rad, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_galileo_foc_turn, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_beidou3_cast_meo_turn, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_beidou3_cast_igso_turn, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_beidou3_secm_beta0_rad, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_beidou2_ys_to_on_beta_rad, do: :erlang.nif_error(:nif_not_loaded)
  def attitude_beidou2_on_to_ys_beta_rad, do: :erlang.nif_error(:nif_not_loaded)

  def iers2010_new(_samples), do: :erlang.nif_error(:nif_not_loaded)
  def iers2010_with_validity(_handle, _validity), do: :erlang.nif_error(:nif_not_loaded)
  def iers2010_equal(_first, _second), do: :erlang.nif_error(:nif_not_loaded)
  def iers2010_orientation_at_utc_mjd(_handle, _mjd, _seconds), do: :erlang.nif_error(:nif_not_loaded)
  def iers2010_orientation_at_tdb_seconds(_handle, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def propagation_context_new, do: :erlang.nif_error(:nif_not_loaded)
  def propagation_context_with_de_ephemeris(_context, _ephemeris), do: :erlang.nif_error(:nif_not_loaded)
  def propagation_context_with_body_fixed_frame_provider(_context, _provider), do: :erlang.nif_error(:nif_not_loaded)
  def propagation_context_ut1_departure(_context), do: :erlang.nif_error(:nif_not_loaded)

  def icgem_parse(_text), do: :erlang.nif_error(:nif_not_loaded)
  def icgem_parse_truncated(_text, _degree, _order), do: :erlang.nif_error(:nif_not_loaded)
  def icgem_equal(_first, _second), do: :erlang.nif_error(:nif_not_loaded)
  def icgem_with_assumed_tide_system(_handle, _tide), do: :erlang.nif_error(:nif_not_loaded)
  def icgem_gravity(_handle, _degree, _order), do: :erlang.nif_error(:nif_not_loaded)
  def icgem_gravity_in_tide_system(_handle, _degree, _order, _tide), do: :erlang.nif_error(:nif_not_loaded)
  def icgem_time_variable_terms(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def icgem_coefficient_at(_handle, _degree, _order, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def icgem_header(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def icgem_is_time_variable(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def icgem_stored_max_degree(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def icgem_stored_max_order(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def icgem_static_coefficient(_handle, _degree, _order), do: :erlang.nif_error(:nif_not_loaded)
  def icgem_static_sigmas(_handle, _degree, _order), do: :erlang.nif_error(:nif_not_loaded)
  def harmonic_gravity_equal(_first, _second), do: :erlang.nif_error(:nif_not_loaded)
  def harmonic_gravity_egm96_truncated(_degree, _order), do: :erlang.nif_error(:nif_not_loaded)
  def harmonic_gravity_coefficient_at(_handle, _degree, _order, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def harmonic_gravity_body_fixed_acceleration_km_s2(_handle, _position), do: :erlang.nif_error(:nif_not_loaded)

  def harmonic_gravity_body_fixed_acceleration_at_km_s2(_handle, _position, _epoch),
    do: :erlang.nif_error(:nif_not_loaded)

  def harmonic_gravity_body_fixed_potential_km2_s2(_handle, _position), do: :erlang.nif_error(:nif_not_loaded)

  def harmonic_gravity_body_fixed_potential_at_km2_s2(_handle, _position, _epoch),
    do: :erlang.nif_error(:nif_not_loaded)

  def harmonic_gravity_mu_km3_s2(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def harmonic_gravity_reference_radius_km(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def harmonic_gravity_max_degree(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def harmonic_gravity_max_order(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def harmonic_gravity_tide_system(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def harmonic_gravity_is_time_variable(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def orbit_score_predicted_sp3(_product, _cutoff), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_broadcast(_ephemeris, _origin), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_trajectory(_frame, _origin, _samples), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_trajectory_configure(_handle, _included), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_trajectory_equal(_first, _second), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_trajectory_epochs(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_trajectory_satellites(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_source_metadata(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_source_state(_handle, _sat, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_source_origin(_handle, _sat), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_evaluate(_source, _reference, _satellites, _options), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_rtn_components(_difference, _position, _velocity), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_inertial_velocity_from_earth_fixed(_position, _velocity), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_orbit_regime(_position, _velocity), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_orbit_regime_display(_regime), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_product_display(_product), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_sisre_weights(_radial, _transverse_normal_squared), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_sisre_montenbruck_2018(_system, _regime), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_sisre_orbit_only_m(_weights, _components), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_sisre_with_clock_m(_weights, _components, _clock), do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_default_velocity_half_step_s, do: :erlang.nif_error(:nif_not_loaded)
  def orbit_score_min_velocity_half_step_s, do: :erlang.nif_error(:nif_not_loaded)

  def fit_inertial_orbit_parameters(_samples, _satellite, _seed, _options, _mode),
    do: :erlang.nif_error(:nif_not_loaded)

  def fit_sp3_ecef_orbit_parameters(_product, _satellite, _seed, _options, _mode, _orientation_provider),
    do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_state_parameter_names, do: :erlang.nif_error(:nif_not_loaded)

  def force_ecom_geometry(_position, _velocity, _sun), do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom_geometry_with_shadow(_position, _velocity, _sun, _moon, _earth), do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom1_coefficient_count, do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom2_d2b1_coefficient_count, do: :erlang.nif_error(:nif_not_loaded)
  def force_ecom2_d4b1_coefficient_count, do: :erlang.nif_error(:nif_not_loaded)
  def force_drag_model(_drag), do: :erlang.nif_error(:nif_not_loaded)
  def eclipse_iau_2015_solar_radius_km, do: :erlang.nif_error(:nif_not_loaded)

  def propagate_covariance_with_context(_state, _covariance, _epochs, _options, _context),
    do: :erlang.nif_error(:nif_not_loaded)

  def state_transition_matrix_to_with_context(_initial, _target, _options, _context),
    do: :erlang.nif_error(:nif_not_loaded)

  def propagate_state_with_covariance_with_context(_initial, _covariance, _span, _options, _context),
    do: :erlang.nif_error(:nif_not_loaded)

  def drag_estimate_decay_with_context(_state, _parameters, _options, _context, _weather),
    do: :erlang.nif_error(:nif_not_loaded)

  def attitude_block_compare(_first, _second), do: :erlang.nif_error(:nif_not_loaded)
  def attitude_manufacturer_compare(_first, _second), do: :erlang.nif_error(:nif_not_loaded)
  def attitude_orbit_class_compare(_first, _second), do: :erlang.nif_error(:nif_not_loaded)
  def analytic_theory_display(_theory), do: :erlang.nif_error(:nif_not_loaded)
  def force_axis_compare(_first, _second), do: :erlang.nif_error(:nif_not_loaded)
  def force_harmonic_compare(_first, _second), do: :erlang.nif_error(:nif_not_loaded)
  def force_all_axes, do: :erlang.nif_error(:nif_not_loaded)
  def force_all_harmonics, do: :erlang.nif_error(:nif_not_loaded)
  def force_solar_au_km(_cr, _area), do: :erlang.nif_error(:nif_not_loaded)

  def force_update_occultation(_model, _change), do: :erlang.nif_error(:nif_not_loaded)

  def rtklib_epoch_new(_whole_j2000_s, _fraction_s), do: :erlang.nif_error(:nif_not_loaded)
  def rtklib_epoch_from_civil(_year, _month, _day, _hour, _minute, _second), do: :erlang.nif_error(:nif_not_loaded)
  def rtklib_epoch_parts(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def rtklib_epoch_checked_add_seconds(_handle, _delta_s), do: :erlang.nif_error(:nif_not_loaded)
  def rtklib_epoch_seconds_since(_later, _earlier), do: :erlang.nif_error(:nif_not_loaded)
  def rtklib_epoch_equal(_left, _right), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_position_rtklib(_handle, _system_letter, _prn, _epoch, _extrapolate), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_transmit_state_rtklib(_handle, _system_letter, _prn, _receive_epoch, _pseudorange_m),
    do: :erlang.nif_error(:nif_not_loaded)

  def rtklib_spp_options_default, do: :erlang.nif_error(:nif_not_loaded)

  def spp_solve_rtklib(
        _handle,
        _observations,
        _receive_epoch,
        _initial_guess,
        _apply_iono,
        _apply_tropo,
        _klobuchar,
        _pseudorange_code,
        _elevation_mask_rad,
        _fault_exclusion
      ), do: :erlang.nif_error(:nif_not_loaded)

  def geometry_azimuth_elevation_rtklib(_receiver, _satellite), do: :erlang.nif_error(:nif_not_loaded)

  def geometry_try_azimuth_elevation_rtklib(_receiver, _satellite), do: :erlang.nif_error(:nif_not_loaded)
  def geometry_dop_rtklib(_azimuth_elevation_rad, _elevation_mask_rad), do: :erlang.nif_error(:nif_not_loaded)

  def ocean_tide_loading_rtklib(_sta_x, _sta_y, _sta_z, _year, _month, _day, _fhr, _amplitude_m, _phase_deg),
    do: :erlang.nif_error(:nif_not_loaded)

  def araim_algorithm_default, do: :erlang.nif_error(:nif_not_loaded)

  def araim_solve_with_algorithm(
        _rows,
        _receiver,
        _clock_systems,
        _constellations,
        _satellites,
        _allocation,
        _algorithm
      ), do: :erlang.nif_error(:nif_not_loaded)

  def araim_solve_detailed(_rows, _receiver, _clock_systems, _constellations, _satellites, _allocation, _algorithm),
    do: :erlang.nif_error(:nif_not_loaded)

  def qc_chi2_inv_accurate(_p, _dof), do: :erlang.nif_error(:nif_not_loaded)
  def qc_chi2_isf_accurate(_p, _dof), do: :erlang.nif_error(:nif_not_loaded)
  def qc_chi2_inv_cephes(_p, _dof), do: :erlang.nif_error(:nif_not_loaded)
  def qc_chi2_isf_cephes(_p, _dof), do: :erlang.nif_error(:nif_not_loaded)

  def attitude_turn_timing_default, do: :erlang.nif_error(:nif_not_loaded)
  def gnss_attitude_with_turn_timing(_law, _trajectory, _epoch, _timing), do: :erlang.nif_error(:nif_not_loaded)
  def orekit_gnss_attitude_provider_new(_law), do: :erlang.nif_error(:nif_not_loaded)
  def orekit_gnss_attitude_provider_attitude(_provider, _trajectory, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_orekit_earth_lighting_ratio_m(_satellite_m, _sun_m, _model), do: :erlang.nif_error(:nif_not_loaded)
  def eclipse_orekit_moon_lighting_ratio_m(_satellite_m, _sun_m, _moon_m), do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_orekit_earth_moon_lighting_ratio_m(_satellite_m, _sun_m, _moon_m, _model),
    do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_orekit_earth_moon_shadow_fraction_m(_satellite_m, _sun_m, _moon_m, _model),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_solar_with_pressure_and_spacecraft(_cr, _area_m2, _mass_kg, _pressure_n_m2, _reference_distance_m),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_solar_acceleration_with_orekit_eclipse_m(_description, _sat_m, _sun_m, _moon_m),
    do: :erlang.nif_error(:nif_not_loaded)

  def force_solar_model_au_km(_description), do: :erlang.nif_error(:nif_not_loaded)

  def gcrs_to_mean_of_date_vector(_vector, _datetime), do: :erlang.nif_error(:nif_not_loaded)
  def mean_of_date_to_gcrs_vector(_vector, _datetime), do: :erlang.nif_error(:nif_not_loaded)

  def itrs_to_topocentric_skyfield(_target_itrs_km, _latitude_deg, _longitude_deg, _altitude_km),
    do: :erlang.nif_error(:nif_not_loaded)

  def iers2010_orientation_handle_at_utc_mjd(_handle, _mjd, _seconds), do: :erlang.nif_error(:nif_not_loaded)
  def iers2010_orientation_handle_at_tdb_seconds(_handle, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def earth_orientation_equal(_first, _second), do: :erlang.nif_error(:nif_not_loaded)
  def earth_orientation_itrf_to_gcrf_position_m(_handle, _position_itrf_m), do: :erlang.nif_error(:nif_not_loaded)
  def iau2006_rotation_new(_tt, _ut1, _polar_motion_rad), do: :erlang.nif_error(:nif_not_loaded)
  def iau2006_rotation_from_utc(_utc, _before, _after), do: :erlang.nif_error(:nif_not_loaded)
  def iau2006_rotation_gcrs_to_cirs_matrix(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def iau2006_rotation_cirs_to_itrs_matrix(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def iau2006_rotation_to_itrs(_handle, _position), do: :erlang.nif_error(:nif_not_loaded)
  def iau2006_rotation_to_gcrs(_handle, _position), do: :erlang.nif_error(:nif_not_loaded)

  def analytic_brouwer_lyddane_new_with_orekit_terms(_state, _gravity, _m2, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def analytic_brouwer_lyddane_from_mean_elements_with_orekit_terms(_epoch, _elements, _gravity, _m2),
    do: :erlang.nif_error(:nif_not_loaded)

  def analytic_brouwer_lyddane_mean_elements_with_orekit_terms(_state, _gravity, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def analytic_brouwer_lyddane_osculating_elements_with_orekit_terms(_elements, _gravity),
    do: :erlang.nif_error(:nif_not_loaded)

  def harmonic_gravity_body_fixed_perturbation_at_si(_handle, _position_m, _epoch),
    do: :erlang.nif_error(:nif_not_loaded)

  def orbit_score_tnw_components(_difference, _position, _velocity), do: :erlang.nif_error(:nif_not_loaded)

  def orbit_score_evaluate_hermite_reference(_source, _reference, _satellites, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def orbit_score_evaluate_with_earth_orientation(_source, _reference, _satellites, _options, _orientation),
    do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_normalized_qr_defaults, do: :erlang.nif_error(:nif_not_loaded)
  def orbit_fit_estimator_default, do: :erlang.nif_error(:nif_not_loaded)

  def fit_inertial_orbit_parameters_with_formal_covariance(_samples, _satellite, _seed, _options, _mode),
    do: :erlang.nif_error(:nif_not_loaded)

  def fit_sp3_ecef_orbit_parameters_with_formal_covariance(
        _product,
        _satellite,
        _seed,
        _options,
        _mode,
        _orientation_provider
      ), do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_fit_gcrs_trust_region(
        _samples,
        _initial,
        _scale,
        _parameter_scales,
        _gtol,
        _ftol,
        _xtol,
        _max_nfev
      ), do: :erlang.nif_error(:nif_not_loaded)

  def reduced_orbit_position_velocity_gcrs_at_offset(_elements, _offset_seconds, _scale),
    do: :erlang.nif_error(:nif_not_loaded)

  def rinex_spp_receive_time_scale(_source), do: :erlang.nif_error(:nif_not_loaded)
  def sp3_query_time_scale(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def sp3_velocity_selected_at_epoch_query(_handle, _system_letter, _prn, _epoch, _selection_j2000_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_query_time_scale(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_velocity_selected_at_epoch_query(_handle, _system_letter, _prn, _epoch, _selection_j2000_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_record_velocity_at_epoch_query(_handle, _system_letter, _prn, _iode, _epoch, _selection),
    do: :erlang.nif_error(:nif_not_loaded)

  def precise_source_query_time_scale(_source), do: :erlang.nif_error(:nif_not_loaded)

  def precise_source_velocity_selected_at_epoch_query(_source, _system_letter, _prn, _epoch, _selection_j2000_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def ssr_query_time_scale(
        _broadcast,
        _store,
        _fallback_to_broadcast,
        _regional_providers,
        _size_policy,
        _satellite_antex,
        _attitude
      ), do: :erlang.nif_error(:nif_not_loaded)

  def ssr_velocity_selected_at_epoch_query(
        _broadcast,
        _store,
        _satellite_id,
        _epoch,
        _selection_j2000_s,
        _fallback_to_broadcast,
        _regional_providers,
        _size_policy,
        _satellite_antex,
        _attitude
      ), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_query_time_scale(_broadcast, _store, _geo_id, _mode), do: :erlang.nif_error(:nif_not_loaded)

  def sbas_velocity_selected_at_epoch_query(
        _broadcast,
        _store,
        _geo_id,
        _satellite_id,
        _epoch,
        _selection_j2000_s,
        _mode
      ), do: :erlang.nif_error(:nif_not_loaded)

  def gnss_attitude_batch(_law, _trajectory, _epochs), do: :erlang.nif_error(:nif_not_loaded)

  def gnss_attitude_batch_with_turn_timing(_law, _trajectory, _epochs, _timing), do: :erlang.nif_error(:nif_not_loaded)

  def orekit_gnss_attitude_provider_attitude_batch(_provider, _trajectory, _epochs),
    do: :erlang.nif_error(:nif_not_loaded)

  def gnss_attitude_provider_new(_law), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_attitude_provider_law(_provider), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_attitude_provider_clear_cache(_provider), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_attitude_provider_attitude(_provider, _trajectory, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_attitude_provider_evaluation(_provider, _trajectory, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def gnss_attitude_provider_attitude_batch(_provider, _trajectory, _epochs), do: :erlang.nif_error(:nif_not_loaded)

  def gnss_attitude_provider_evaluation_batch(_provider, _trajectory, _epochs), do: :erlang.nif_error(:nif_not_loaded)

  def orbit_fit_state_estimator_default, do: :erlang.nif_error(:nif_not_loaded)

  def geometry_quality_default_thresholds, do: :erlang.nif_error(:nif_not_loaded)

  def geometry_quality_classify(
        _rank,
        _n_params,
        _redundancy,
        _condition_number,
        _gdop,
        _has_valid_prior,
        _cond_cutoff,
        _gdop_cutoff
      ), do: :erlang.nif_error(:nif_not_loaded)

  def rtk_solve_wide_lane_fixed_static_arc(_epochs, _wide, _ionosphere, _static_config),
    do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_svn_new(_system_letter, _number), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_svn_parse(_text), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_svn_to_string(_system_letter, _number), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_epoch_new(_year, _day_of_year, _second_of_day), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_epoch_from_calendar(_year, _month, _day, _second_of_day), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_epoch_from_unix_us(_unix_us), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_epoch_parse(_text), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_epoch_to_unix_us(_epoch), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_epoch_calendar_date(_epoch), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_epoch_to_string(_epoch), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_validity_contains(_start, _end, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_parse(_text), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_header(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_identifiers(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_orbital_slots(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_prn_assignments(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_frequency_channels(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_masses(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_centers_of_mass(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_eccentricities(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_transmit_powers(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_other_blocks(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_identifier(_handle, _system_letter, _number), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_cospar_id(_handle, _system_letter, _number), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_norad_id(_handle, _system_letter, _number), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_block(_handle, _system_letter, _number), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_svn_for_norad_id(_handle, _norad_id), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_svn_for_cospar_id(_handle, _cospar_id), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_launch_date(_handle, _system_letter, _number), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_decommission_epoch(_handle, _system_letter, _number), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_prn_at(_handle, _system_letter, _number, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_svn_at(_handle, _prn, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_prn_history(_handle, _prn), do: :erlang.nif_error(:nif_not_loaded)
  def sat_metadata_prn_reassignments(_handle, _start, _end), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_orbital_slot_at(_handle, _system_letter, _number, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_frequency_channel_at(_handle, _system_letter, _number, _epoch),
    do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_mass_kg_at(_handle, _system_letter, _number, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_center_of_mass_at(_handle, _system_letter, _number, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_tx_power_w_at(_handle, _system_letter, _number, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_eccentricities_of(_handle, _system_letter, _number), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_identity_at(_handle, _system_letter, _number, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_identity_for_prn_at(_handle, _prn, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def sat_metadata_satellites_at(_handle, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_from_sat_metadata_at(_system_letter, _metadata, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_merge_sat_metadata_at(_records, _metadata, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_fit_gps_cnav_a_ref_m, do: :erlang.nif_error(:nif_not_loaded)
  def broadcast_fit_gps_cnav_omega_dot_ref_semicircles_s, do: :erlang.nif_error(:nif_not_loaded)
  def broadcast_fit_message_nominal_fit_interval_s(_message), do: :erlang.nif_error(:nif_not_loaded)
  def broadcast_fit_message_reference_time_step_s(_message), do: :erlang.nif_error(:nif_not_loaded)
  def broadcast_fit_options_for_message(_message), do: :erlang.nif_error(:nif_not_loaded)
  def broadcast_fit_quantize_record(_record), do: :erlang.nif_error(:nif_not_loaded)
  def broadcast_fit_ephemeris(_source, _satellite_id, _toe, _options), do: :erlang.nif_error(:nif_not_loaded)
  def broadcast_fit_record_accuracy(_source, _record, _options), do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_season_options_default, do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_season_yaw_rate_beta_limit_rad(_orbital_rate_rad_s, _yaw_rate_rad_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_season_gnss_turn_limits(_law), do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_season_geometry(_position_m, _velocity_m_s, _sun_position_m, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_season_eclipse_seasons(_trajectory, _start_s, _end_s, _options), do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_season_gnss_turn_seasons(_law, _trajectory, _start_s, _end_s, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_season_constellation_serial(_entries, _start_s, _end_s, _options), do: :erlang.nif_error(:nif_not_loaded)

  def eclipse_season_constellation_parallel(_entries, _start_s, _end_s, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def callback_start(_reply, _name, _args), do: :erlang.nif_error(:nif_not_loaded)
  def callback_answer(_calculation, _reply, _value), do: :erlang.nif_error(:nif_not_loaded)
  def callback_end(_calculation, _reply), do: :erlang.nif_error(:nif_not_loaded)
  def callback_running, do: :erlang.nif_error(:nif_not_loaded)

  def ephemeris_source_try_position_optional_clock_selected_at_j2000_s(
        _source,
        _satellite_id,
        _t_j2000_s,
        _selection_j2000_s
      ), do: :erlang.nif_error(:nif_not_loaded)

  def prediction_quality_max_span_epochs, do: :erlang.nif_error(:nif_not_loaded)
  def prediction_quality_default_grid_latitude_bands, do: :erlang.nif_error(:nif_not_loaded)
  def prediction_quality_default_grid_longitudes, do: :erlang.nif_error(:nif_not_loaded)
  def prediction_quality_max_grid_receivers, do: :erlang.nif_error(:nif_not_loaded)
  def prediction_quality_options_default, do: :erlang.nif_error(:nif_not_loaded)
  def prediction_span_new(_start_j2000_s, _end_j2000_s, _step_s), do: :erlang.nif_error(:nif_not_loaded)
  def prediction_span_instant(_t_j2000_s), do: :erlang.nif_error(:nif_not_loaded)
  def prediction_span_epochs(_span), do: :erlang.nif_error(:nif_not_loaded)
  def prediction_receiver_grid_default, do: :erlang.nif_error(:nif_not_loaded)
  def prediction_receiver_grid_equal_area(_latitude_bands, _longitudes), do: :erlang.nif_error(:nif_not_loaded)
  def prediction_receiver_grid_from_ecef_m(_positions), do: :erlang.nif_error(:nif_not_loaded)
  def prediction_receiver_grid_count(_grid), do: :erlang.nif_error(:nif_not_loaded)
  def prediction_receiver_grid_positions_ecef_m(_grid), do: :erlang.nif_error(:nif_not_loaded)

  def prediction_quality_assess(_predicted, _truth, _satellites, _span, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def prediction_quality_continuity(_earlier, _later, _satellites, _span, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def sp3_precise_ephemeris_state_samples(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def tolerances_all, do: :erlang.nif_error(:nif_not_loaded)

  def frame_itrf_position_new(_x_m, _y_m, _z_m), do: :erlang.nif_error(:nif_not_loaded)
  def frame_itrf_position_to_string(_x_m, _y_m, _z_m), do: :erlang.nif_error(:nif_not_loaded)
  def frame_itrf_velocity_new(_vx_m_s, _vy_m_s, _vz_m_s), do: :erlang.nif_error(:nif_not_loaded)
  def frame_wgs84_geodetic_new(_lat_rad, _lon_rad, _height_m), do: :erlang.nif_error(:nif_not_loaded)
  def frame_wgs84_geodetic_to_string(_lat_rad, _lon_rad, _height_m), do: :erlang.nif_error(:nif_not_loaded)
  def frame_geodetic_to_itrf(_lat_rad, _lon_rad, _height_m), do: :erlang.nif_error(:nif_not_loaded)
  def frame_itrf_to_geodetic(_x_m, _y_m, _z_m), do: :erlang.nif_error(:nif_not_loaded)
  def frame_geocentric_up(_position_ecef_m), do: :erlang.nif_error(:nif_not_loaded)
  def frame_geocentric_east(_up), do: :erlang.nif_error(:nif_not_loaded)
  def frame_geocentric_neu_basis(_position_ecef_m), do: :erlang.nif_error(:nif_not_loaded)

  def integrity_error_ellipse_2x2(_covariance, _confidence), do: :erlang.nif_error(:nif_not_loaded)
  def integrity_error_ellipse_2x2_unit(_covariance), do: :erlang.nif_error(:nif_not_loaded)
  def integrity_metric_sigma(_gain_row, _sigmas_m), do: :erlang.nif_error(:nif_not_loaded)
  def integrity_metric_cross(_gain_row_a, _gain_row_b, _sigmas_m), do: :erlang.nif_error(:nif_not_loaded)
  def integrity_erfc_inv(_y), do: :erlang.nif_error(:nif_not_loaded)
  def integrity_normal_q(_x), do: :erlang.nif_error(:nif_not_loaded)
  def integrity_normal_q_inv(_p), do: :erlang.nif_error(:nif_not_loaded)

  def has_constants, do: :erlang.nif_error(:nif_not_loaded)
  def has_mt1_decode(_body), do: :erlang.nif_error(:nif_not_loaded)
  def has_mt1_decode_with_context(_body, _context), do: :erlang.nif_error(:nif_not_loaded)
  def has_mt1_encode(_message), do: :erlang.nif_error(:nif_not_loaded)
  def has_mt1_encode_with_context(_message, _context), do: :erlang.nif_error(:nif_not_loaded)
  def has_mt1_context_info(_context), do: :erlang.nif_error(:nif_not_loaded)

  def has_phase_bias_conversion(_sat, _signal_id, _bias_cycles, _discontinuity_indicator),
    do: :erlang.nif_error(:nif_not_loaded)

  def has_phase_bias_m(_sat, _signal_id, _bias_cycles, _discontinuity_indicator), do: :erlang.nif_error(:nif_not_loaded)

  def has_mt1_reference_j2000_s(_scale, _week, _tow_s, _toh_s), do: :erlang.nif_error(:nif_not_loaded)
  def has_validity_interval_s(_index), do: :erlang.nif_error(:nif_not_loaded)
  def has_dcm_multiplier(_value), do: :erlang.nif_error(:nif_not_loaded)

  def ssr_store_ingest_has_mt1(_store, _message, _scale, _week, _tow_s), do: :erlang.nif_error(:nif_not_loaded)

  def ssr_store_ingest_has_mt1_with_report(_store, _message, _scale, _week, _tow_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def satellite_events_gap_fit_options_default, do: :erlang.nif_error(:nif_not_loaded)
  def satellite_events_sp3_orbit_options_default, do: :erlang.nif_error(:nif_not_loaded)
  def satellite_events_clock_jump_options_default, do: :erlang.nif_error(:nif_not_loaded)
  def satellite_events_broadcast_options_default, do: :erlang.nif_error(:nif_not_loaded)
  def satellite_events_sp3_orbit_events(_products, _options), do: :erlang.nif_error(:nif_not_loaded)
  def satellite_events_sp3_clock_events(_products, _options), do: :erlang.nif_error(:nif_not_loaded)
  def satellite_events_clock_series_jumps(_satellite, _samples, _options), do: :erlang.nif_error(:nif_not_loaded)
  def satellite_events_broadcast_events(_broadcast, _options), do: :erlang.nif_error(:nif_not_loaded)

  def satellite_events_post_event_broadcast_seed(_broadcast, _event, _epoch_j2000_s, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def satellite_events_event_size(_event), do: :erlang.nif_error(:nif_not_loaded)

  def satellite_events_timeline_clean_history_after_s(_timeline, _index), do: :erlang.nif_error(:nif_not_loaded)

  def satellite_events_timeline_event_free_arcs(_timeline, _target), do: :erlang.nif_error(:nif_not_loaded)
  def satellite_events_report_event_free_arcs(_report, _target), do: :erlang.nif_error(:nif_not_loaded)
  def satellite_events_report_combine(_first, _other), do: :erlang.nif_error(:nif_not_loaded)
  def satellite_events_seed_history_s_at(_post_event_j2000_s, _epoch_j2000_s), do: :erlang.nif_error(:nif_not_loaded)

  # --- Terrain Horizon ---
  def terrain_horizon_default_options, do: :erlang.nif_error(:nif_not_loaded)
  def terrain_horizon_compute_mmap(_terrain, _station, _options), do: :erlang.nif_error(:nif_not_loaded)
  def terrain_horizon_compute_dted(_terrain, _station, _options), do: :erlang.nif_error(:nif_not_loaded)
  def terrain_horizon_sectors(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def terrain_horizon_len(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def terrain_horizon_is_empty(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def terrain_horizon_observer_ecef_m(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def terrain_horizon_observer_geodetic(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def terrain_horizon_metadata(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def terrain_horizon_sector_at_azimuth_deg(_handle, _azimuth_deg), do: :erlang.nif_error(:nif_not_loaded)
  def terrain_horizon_sector_at_azimuth_rad(_handle, _azimuth_rad), do: :erlang.nif_error(:nif_not_loaded)
  def terrain_horizon_verdict_rad(_handle, _azimuth_rad, _elevation_rad), do: :erlang.nif_error(:nif_not_loaded)
  def terrain_horizon_verdict_deg(_handle, _azimuth_deg, _elevation_deg), do: :erlang.nif_error(:nif_not_loaded)
  def terrain_horizon_verdict_for_target(_handle, _x_m, _y_m, _z_m), do: :erlang.nif_error(:nif_not_loaded)

  # --- Geoid 4.7 ---
  def geoid_nodata_constants, do: :erlang.nif_error(:nif_not_loaded)
  def geoid_egm96_grid, do: :erlang.nif_error(:nif_not_loaded)
  def geoid_reference_frame_parse_label(_label), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_reference_frame_matches(_left, _right), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_reference_frame_display(_frame), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_vertical_datum_parse_label(_label), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_vertical_datum_display(_datum), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_interpolation_display(_method), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_length_unit_to_meters_factor(_unit), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_reference_preset(_preset), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_from_proj_gtx(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_from_proj_gtx_with_unit(_bytes, _unit), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_from_ngs_bin(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_from_ngs_bin_with_reference(_bytes, _reference), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_from_isg(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_from_samples(_spec, _values, _nodata_sentinel), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_new_cell_centered(_south_deg, _west_deg, _dlat_deg, _dlon_deg, _n_lat, _n_lon, _values_m),
    do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_metadata(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_with_reference(_handle, _reference), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_is_nodata(_handle, _row, _col), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_sample_m(_handle, _row, _col), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_check_frame_compatibility(_handle, _frame), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_undulation_biquadratic_deg(_handle, _lat_deg, _lon_deg), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_undulation_biquadratic_rad(_handle, _lat_rad, _lon_rad), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_undulation_ngs_intg_deg(_handle, _lat_deg, _lon_deg), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_undulation_ngs_intg_rad(_handle, _lat_rad, _lon_rad), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_undulation_checked_rad(_handle, _lat_rad, _lon_rad, _method), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_undulation_checked_deg(_handle, _lat_deg, _lon_deg, _method), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_undulation_or_gap_rad(_handle, _lat_rad, _lon_rad, _method), do: :erlang.nif_error(:nif_not_loaded)
  def geoid_grid_undulation_or_gap_deg(_handle, _lat_deg, _lon_deg, _method), do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_orthometric_height_checked_rad(_handle, _h_m, _lat_rad, _lon_rad, _frame, _method),
    do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_orthometric_height_checked_deg(_handle, _h_m, _lat_deg, _lon_deg, _frame, _method),
    do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_ellipsoidal_height_checked_rad(_handle, _h_m, _lat_rad, _lon_rad, _frame, _method),
    do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_ellipsoidal_height_checked_deg(_handle, _h_m, _lat_deg, _lon_deg, _frame, _method),
    do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_orthometric_height_or_gap_rad(_handle, _h_m, _lat_rad, _lon_rad, _frame, _method),
    do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_orthometric_height_or_gap_deg(_handle, _h_m, _lat_deg, _lon_deg, _frame, _method),
    do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_ellipsoidal_height_or_gap_rad(_handle, _h_m, _lat_rad, _lon_rad, _frame, _method),
    do: :erlang.nif_error(:nif_not_loaded)

  def geoid_grid_ellipsoidal_height_or_gap_deg(_handle, _h_m, _lat_deg, _lon_deg, _frame, _method),
    do: :erlang.nif_error(:nif_not_loaded)

  # --- Geodesic 4.7 ---
  def geodesic_ellipsoid_new(_equatorial_radius_m, _flattening), do: :erlang.nif_error(:nif_not_loaded)
  def geodesic_ellipsoid_wgs84, do: :erlang.nif_error(:nif_not_loaded)
  def geodesic_ellipsoid_grs80, do: :erlang.nif_error(:nif_not_loaded)
  def geodesic_ellipsoid_sphere(_radius_m), do: :erlang.nif_error(:nif_not_loaded)
  def geodesic_ellipsoid_properties(_handle), do: :erlang.nif_error(:nif_not_loaded)

  def geodesic_ellipsoid_direct(_handle, _lat1_deg, _lon1_deg, _azi1_deg, _s12_m),
    do: :erlang.nif_error(:nif_not_loaded)

  def geodesic_ellipsoid_inverse(_handle, _lat1_deg, _lon1_deg, _lat2_deg, _lon2_deg),
    do: :erlang.nif_error(:nif_not_loaded)

  def geodesic_ellipsoid_polygon_area_perimeter(_handle, _vertices, _reverse, _signed),
    do: :erlang.nif_error(:nif_not_loaded)

  def geodesic_ellipsoid_polyline_length(_handle, _vertices), do: :erlang.nif_error(:nif_not_loaded)

  def geodesic_ellipsoid_polygon_with_holes_area_perimeter(_handle, _exterior, _holes, _reverse, _signed),
    do: :erlang.nif_error(:nif_not_loaded)

  def geodesic_polygon_new(_ellipsoid, _is_polyline), do: :erlang.nif_error(:nif_not_loaded)
  def geodesic_polygon_wgs84(_is_polyline), do: :erlang.nif_error(:nif_not_loaded)
  def geodesic_polygon_clear(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def geodesic_polygon_info(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def geodesic_polygon_add_point(_handle, _lat_deg, _lon_deg), do: :erlang.nif_error(:nif_not_loaded)
  def geodesic_polygon_add_edge(_handle, _azi_deg, _length_m), do: :erlang.nif_error(:nif_not_loaded)
  def geodesic_polygon_compute(_handle, _reverse, _signed), do: :erlang.nif_error(:nif_not_loaded)

  def geodesic_polygon_test_point(_handle, _lat_deg, _lon_deg, _reverse, _signed),
    do: :erlang.nif_error(:nif_not_loaded)

  def geodesic_polygon_test_edge(_handle, _azi_deg, _length_m, _reverse, _signed),
    do: :erlang.nif_error(:nif_not_loaded)

  def geodesic_polygon_area_perimeter_wgs84(_vertices, _reverse, _signed), do: :erlang.nif_error(:nif_not_loaded)
  def geodesic_polyline_length_wgs84(_vertices), do: :erlang.nif_error(:nif_not_loaded)

  def geodesic_polygon_with_holes_area_perimeter_wgs84(_exterior, _holes, _reverse, _signed),
    do: :erlang.nif_error(:nif_not_loaded)

  # --- FrameCatalog Plate Motion ---
  def frame_catalog_plate_code(_plate), do: :erlang.nif_error(:nif_not_loaded)
  def frame_catalog_plate_name(_plate), do: :erlang.nif_error(:nif_not_loaded)
  def frame_catalog_plate_from_name(_name), do: :erlang.nif_error(:nif_not_loaded)
  def frame_catalog_plate_model_reference_frame(_model), do: :erlang.nif_error(:nif_not_loaded)
  def frame_catalog_plate_model_provenance(_model), do: :erlang.nif_error(:nif_not_loaded)
  def frame_catalog_plate_motion_poles(_model), do: :erlang.nif_error(:nif_not_loaded)
  def frame_catalog_plate_rotation_pole(_plate, _model), do: :erlang.nif_error(:nif_not_loaded)
  def frame_catalog_plate_motion_origin_rate_bias(_model), do: :erlang.nif_error(:nif_not_loaded)
  def frame_catalog_plate_velocity(_position_m, _plate, _model), do: :erlang.nif_error(:nif_not_loaded)
  def frame_catalog_plate_velocity_enu(_position_m, _plate, _model), do: :erlang.nif_error(:nif_not_loaded)

  def frame_catalog_plate_displacement(_position_m, _plate, _model, _from_epoch_year, _to_epoch_year),
    do: :erlang.nif_error(:nif_not_loaded)

  def frame_catalog_propagate_position_on_plate(_position_m, _plate, _model, _from_epoch_year, _to_epoch_year),
    do: :erlang.nif_error(:nif_not_loaded)

  def frame_catalog_transform_between_epochs(
        _position_m,
        _from_frame,
        _source_epoch_year,
        _to_frame,
        _target_epoch_year,
        _plate,
        _model
      ), do: :erlang.nif_error(:nif_not_loaded)

  # --- NMEA 4.7 ---
  def nmea_parse_message_with_options(_line, _allow_proprietary, _require_checksum),
    do: :erlang.nif_error(:nif_not_loaded)

  def nmea_parse_messages_with_options(_bytes, _allow_proprietary, _require_checksum),
    do: :erlang.nif_error(:nif_not_loaded)

  def nmea_write_gns(_term), do: :erlang.nif_error(:nif_not_loaded)
  def nmea_write_hdt(_term), do: :erlang.nif_error(:nif_not_loaded)
  def nmea_write_ths(_term), do: :erlang.nif_error(:nif_not_loaded)
  def nmea_write_rot(_term), do: :erlang.nif_error(:nif_not_loaded)
  def nmea_write_vtg(_term), do: :erlang.nif_error(:nif_not_loaded)
  def nmea_write_gst(_term), do: :erlang.nif_error(:nif_not_loaded)
  def nmea_write_proprietary(_term), do: :erlang.nif_error(:nif_not_loaded)

  # --- GNSS Almanac ---
  def gnss_almanac_constants, do: :erlang.nif_error(:nif_not_loaded)

  def gnss_almanac_resolve_week_rollover(_raw_week, _reference_week, _modulus), do: :erlang.nif_error(:nif_not_loaded)

  def gnss_almanac_record_new(_satellite, _week, _toa_s), do: :erlang.nif_error(:nif_not_loaded)

  def gnss_almanac_parse_sem(_bytes, _reference, _options), do: :erlang.nif_error(:nif_not_loaded)

  def gnss_almanac_parse_sem_with_reference_week(_bytes, _reference_week, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def gnss_almanac_parse_yuma(_bytes, _reference, _options), do: :erlang.nif_error(:nif_not_loaded)

  def gnss_almanac_parse_yuma_with_reference_week(_bytes, _reference_week, _options),
    do: :erlang.nif_error(:nif_not_loaded)

  def gnss_almanac_to_yuma(_almanac, _options), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_almanac_to_sem(_almanac, _title, _options), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_almanac_decode_gps_health(_raw), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_almanac_decode_qzss_health(_raw), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_almanac_record_health_status(_record), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_almanac_record_toa_instant(_record), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_almanac_record_satellite_state_at(_record, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  # --- IGS ERP ---
  def igs_erp_constants, do: :erlang.nif_error(:nif_not_loaded)
  def igs_erp_lunisolar_fundamental_arguments(_t_jc), do: :erlang.nif_error(:nif_not_loaded)
  def igs_erp_zonal_tide_ut1r_correction(_t_jc), do: :erlang.nif_error(:nif_not_loaded)
  def igs_erp_zonal_tide_ut1s_correction(_t_jc), do: :erlang.nif_error(:nif_not_loaded)
  def igs_erp_parse(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def igs_erp_restore_zonal_tides(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def igs_erp_evaluate(_handle, _epoch, _policy), do: :erlang.nif_error(:nif_not_loaded)
  def igs_erp_evaluate_at_utc_mjd(_handle, _mjd_utc, _policy), do: :erlang.nif_error(:nif_not_loaded)
  def igs_erp_to_iers2010_eop_samples(_handle, _policy, _missing_celestial_pole), do: :erlang.nif_error(:nif_not_loaded)
  def igs_erp_to_iers2010_provider(_handle, _policy, _missing_celestial_pole), do: :erlang.nif_error(:nif_not_loaded)
  def igs_erp_to_polar_motion_samples(_handle), do: :erlang.nif_error(:nif_not_loaded)

  # --- EOP & Loaded TimeTables 4.7 ---
  def eop_parse_finals2000a(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def eop_parse_finals_iau1980(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def eop_parse_eop_20_c04(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def eop_parse_eop_14_c04(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def eop_parse_leap_seconds_list(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def eop_parse_iers_leap_second_dat(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def eop_parse_tai_utc_dat(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def eop_finals_rows(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def eop_finals_row_at(_handle, _index), do: :erlang.nif_error(:nif_not_loaded)
  def eop_finals_row_resolved(_handle, _index, _prefer_bulletin_b), do: :erlang.nif_error(:nif_not_loaded)
  def eop_finals_to_ut1_entries(_handle, _opts), do: :erlang.nif_error(:nif_not_loaded)
  def eop_finals_to_iers2010_samples(_handle, _opts), do: :erlang.nif_error(:nif_not_loaded)
  def eop_finals_to_iers2010_provider(_handle, _opts), do: :erlang.nif_error(:nif_not_loaded)

  def eop_finals_to_iers2010_provider_with_leap_seconds(_handle, _leap_seconds, _opts),
    do: :erlang.nif_error(:nif_not_loaded)

  def eop_finals_to_polar_motion_samples(_handle, _leap_seconds, _opts), do: :erlang.nif_error(:nif_not_loaded)
  def eop_finals_to_polar_motion_provider(_handle, _leap_seconds, _opts), do: :erlang.nif_error(:nif_not_loaded)
  def eop_finals_bracket_iers2010_samples(_handle, _mjd_utc, _opts), do: :erlang.nif_error(:nif_not_loaded)
  def eop_c04_rows(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def eop_c04_row_at(_handle, _index), do: :erlang.nif_error(:nif_not_loaded)
  def eop_c04_to_ut1_entries(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def eop_c04_to_iers2010_samples(_handle, _opts), do: :erlang.nif_error(:nif_not_loaded)
  def eop_c04_to_iers2010_provider(_handle, _opts), do: :erlang.nif_error(:nif_not_loaded)

  def eop_c04_to_iers2010_provider_with_leap_seconds(_handle, _leap_seconds, _opts),
    do: :erlang.nif_error(:nif_not_loaded)

  def eop_c04_to_polar_motion_samples(_handle, _leap_seconds), do: :erlang.nif_error(:nif_not_loaded)
  def eop_c04_to_polar_motion_provider(_handle, _leap_seconds), do: :erlang.nif_error(:nif_not_loaded)
  def eop_c04_bracket_iers2010_samples(_handle, _mjd_utc, _opts), do: :erlang.nif_error(:nif_not_loaded)
  def eop_leap_second_is_expired_at_mjd(_handle, _mjd_utc), do: :erlang.nif_error(:nif_not_loaded)
  def eop_leap_second_is_expired_at_jd(_handle, _jd_utc), do: :erlang.nif_error(:nif_not_loaded)
  def eop_leap_second_expiration_status_at_mjd(_handle, _mjd_utc), do: :erlang.nif_error(:nif_not_loaded)
  def eop_leap_second_to_entries(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def eop_leap_second_table(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def eop_leap_second_tai_minus_utc_at_mjd(_handle, _mjd_utc), do: :erlang.nif_error(:nif_not_loaded)
  def eop_time_tables_new(_leap_seconds, _ut1_utc), do: :erlang.nif_error(:nif_not_loaded)

  def eop_time_scales_from_utc_with_tables(_tables, _year, _month, _day, _hour, _minute, _second, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def eop_time_scales_from_scale_validated_with_tables(
        _tables,
        _scale,
        _year,
        _month,
        _day,
        _hour,
        _minute,
        _second,
        _validity
      ), do: :erlang.nif_error(:nif_not_loaded)

  def eop_gmst_radians_with_tables(_tables, _datetime, _validity), do: :erlang.nif_error(:nif_not_loaded)
  def eop_gcrs_to_itrs_matrix_with_tables(_tables, _datetime, _validity), do: :erlang.nif_error(:nif_not_loaded)

  def eop_teme_to_gcrs_with_tables(_tables, _x, _y, _z, _vx, _vy, _vz, _datetime, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def eop_gcrs_to_itrs_with_tables(_tables, _x, _y, _z, _datetime, _validity), do: :erlang.nif_error(:nif_not_loaded)
  def eop_itrs_to_gcrs_with_tables(_tables, _x, _y, _z, _datetime, _validity), do: :erlang.nif_error(:nif_not_loaded)

  def eop_gcrs_to_topocentric_with_tables(_tables, _x, _y, _z, _lat_deg, _lon_deg, _alt_km, _datetime, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def polar_motion_provider_new(_samples), do: :erlang.nif_error(:nif_not_loaded)
  def polar_motion_provider_with_validity(_handle, _validity), do: :erlang.nif_error(:nif_not_loaded)
  def polar_motion_provider_with_time_tables(_handle, _leap_seconds, _ut1_utc), do: :erlang.nif_error(:nif_not_loaded)
  def polar_motion_provider_equal(_first, _second), do: :erlang.nif_error(:nif_not_loaded)
  def polar_motion_provider_polar_motion_at_tdb_seconds(_handle, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def polar_motion_provider_orientation_at_tdb_seconds(_handle, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def polar_motion_provider_orientation_handle_at_tdb_seconds(_handle, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def iers2010_new_with_leap_seconds(_samples, _leap_seconds), do: :erlang.nif_error(:nif_not_loaded)

  def iau2006_rotation_from_utc_with_leap_seconds(_utc, _before, _after, _leap_seconds),
    do: :erlang.nif_error(:nif_not_loaded)

  def iau2006_rotation_interpolate_eop_utc(_utc, _before, _after), do: :erlang.nif_error(:nif_not_loaded)

  def iau2006_rotation_interpolate_eop_utc_with_leap_seconds(_utc, _before, _after, _leap_seconds),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_earth_orientation_filename(_product_code), do: :erlang.nif_error(:nif_not_loaded)
  def data_earth_orientation_archive_url(_product_code), do: :erlang.nif_error(:nif_not_loaded)
  def data_earth_orientation_cache_relpath(_product_code), do: :erlang.nif_error(:nif_not_loaded)

  # --- Almanac split-JD 4.7 ---
  def almanac_seasons_jd_analytic(_scale, _start, _end, _step_seconds, _time_tolerance_seconds),
    do: :erlang.nif_error(:nif_not_loaded)

  def almanac_seasons_jd_spk(_handle, _scale, _start, _end, _step_seconds, _time_tolerance_seconds),
    do: :erlang.nif_error(:nif_not_loaded)

  def almanac_moon_phases_jd_analytic(_scale, _start, _end, _step_seconds, _time_tolerance_seconds),
    do: :erlang.nif_error(:nif_not_loaded)

  def almanac_moon_phases_jd_spk(_handle, _scale, _start, _end, _step_seconds, _time_tolerance_seconds),
    do: :erlang.nif_error(:nif_not_loaded)

  def almanac_moon_phase_deg_jd_analytic(_scale, _at), do: :erlang.nif_error(:nif_not_loaded)
  def almanac_moon_phase_deg_jd_spk(_handle, _scale, _at), do: :erlang.nif_error(:nif_not_loaded)

  def almanac_lunar_solar_eclipses_jd_analytic(_scale, _start, _end, _step_seconds, _time_tolerance_seconds),
    do: :erlang.nif_error(:nif_not_loaded)

  def almanac_lunar_solar_eclipses_jd_spk(_handle, _scale, _start, _end, _step_seconds, _time_tolerance_seconds),
    do: :erlang.nif_error(:nif_not_loaded)

  # --- TCA Catalog Screening 4.7 ---
  def tca_default_catalog_grid_memory_bytes, do: :erlang.nif_error(:nif_not_loaded)

  def tca_screen_catalog_serial(
        _entries,
        _start_whole,
        _start_fraction,
        _end_whole,
        _end_fraction,
        _miss_distance_threshold_km,
        _coarse_step_seconds,
        _time_tolerance_seconds,
        _max_grid_memory_bytes
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tca_screen_catalog_parallel(
        _entries,
        _start_whole,
        _start_fraction,
        _end_whole,
        _end_fraction,
        _miss_distance_threshold_km,
        _coarse_step_seconds,
        _time_tolerance_seconds,
        _max_grid_memory_bytes
      ), do: :erlang.nif_error(:nif_not_loaded)

  # --- Eckstein-Hechler Terms 4.7 ---
  def analytic_eckstein_hechler_mean_elements_with_terms(_state, _gravity, _options, _terms),
    do: :erlang.nif_error(:nif_not_loaded)

  def analytic_eckstein_hechler_osculating_elements_with_terms(_elements, _gravity, _terms),
    do: :erlang.nif_error(:nif_not_loaded)

  def analytic_eckstein_hechler_new_with_terms(_state, _gravity, _options, _terms),
    do: :erlang.nif_error(:nif_not_loaded)

  def analytic_eckstein_hechler_from_mean_elements_with_terms(_epoch, _elements, _gravity, _terms),
    do: :erlang.nif_error(:nif_not_loaded)

  def analytic_eckstein_hechler_propagator_terms(_handle), do: :erlang.nif_error(:nif_not_loaded)

  # --- Exact passes, look angles at instant, media at RtklibEpoch ---
  def predict_exact_passes(
        _tle_map,
        _station_latitude_deg,
        _station_longitude_deg,
        _station_altitude_m,
        _start_datetime,
        _end_datetime,
        _elevation_mask_deg,
        _min_elevation_deg,
        _coarse_step_seconds,
        _time_tolerance_seconds,
        _opsmode,
        _validity
      ), do: :erlang.nif_error(:nif_not_loaded)

  def pass_instant_to_utc_epoch(_instant), do: :erlang.nif_error(:nif_not_loaded)

  def look_angle_at_instant_nif(
        _tle_map,
        _station_latitude_deg,
        _station_longitude_deg,
        _station_altitude_m,
        _instant,
        _opsmode,
        _validity
      ), do: :erlang.nif_error(:nif_not_loaded)

  def look_angle_arc_at_instants_nif(
        _tle_map,
        _station_latitude_deg,
        _station_longitude_deg,
        _station_altitude_m,
        _instants,
        _opsmode,
        _validity
      ), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_exact_passes(
        _tle_maps,
        _station_latitude_deg,
        _station_longitude_deg,
        _station_altitude_m,
        _start_datetime,
        _end_datetime,
        _elevation_mask_deg,
        _min_elevation_deg,
        _coarse_step_seconds,
        _time_tolerance_seconds,
        _opsmode,
        _validity,
        _parallel
      ), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_exact_passes_detailed(
        _tle_maps,
        _station_latitude_deg,
        _station_longitude_deg,
        _station_altitude_m,
        _start_datetime,
        _end_datetime,
        _elevation_mask_deg,
        _min_elevation_deg,
        _coarse_step_seconds,
        _time_tolerance_seconds,
        _opsmode,
        _validity,
        _parallel
      ), do: :erlang.nif_error(:nif_not_loaded)

  def constellation_look_angle_arcs_at_instants_detailed(
        _tle_maps,
        _station_latitude_deg,
        _station_longitude_deg,
        _station_altitude_m,
        _instants,
        _opsmode,
        _validity,
        _parallel
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tropo_mapping_at_rtklib_epoch(_model, _elevation_deg, _lat_deg, _height_m, _epoch),
    do: :erlang.nif_error(:nif_not_loaded)

  def tropo_mapping_at_rtklib_epoch_detailed(_model, _elevation_deg, _lat_deg, _height_m, _epoch),
    do: :erlang.nif_error(:nif_not_loaded)

  def tropo_slant_at_rtklib_epoch(
        _elevation_deg,
        _lat_deg,
        _lon_deg,
        _height_m,
        _pressure_hpa,
        _temperature_k,
        _relative_humidity,
        _epoch
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tropo_slant_at_rtklib_epoch_detailed(
        _elevation_deg,
        _lat_deg,
        _lon_deg,
        _height_m,
        _pressure_hpa,
        _temperature_k,
        _relative_humidity,
        _epoch
      ), do: :erlang.nif_error(:nif_not_loaded)

  def ionex_slant_at_rtklib_epoch(
        _handle,
        _lat_deg,
        _lon_deg,
        _height_m,
        _elevation_deg,
        _azimuth_deg,
        _epoch,
        _frequency_hz
      ), do: :erlang.nif_error(:nif_not_loaded)

  def ionex_slant_with_policy_at_rtklib_epoch(
        _handle,
        _lat_deg,
        _lon_deg,
        _height_m,
        _elevation_deg,
        _azimuth_deg,
        _epoch,
        _frequency_hz,
        _policy
      ), do: :erlang.nif_error(:nif_not_loaded)

  # --- TEME to GCRS matrix and covariance rotation ---
  def teme_to_gcrs_matrix(_datetime), do: :erlang.nif_error(:nif_not_loaded)

  def teme_to_gcrs_matrix_from_time_scales(
        _jd_whole,
        _ut1_fraction,
        _tt_fraction,
        _tdb_fraction,
        _jd_ut1,
        _jd_tt,
        _jd_tdb,
        _ut1_degraded
      ), do: :erlang.nif_error(:nif_not_loaded)

  def tca_teme_to_gcrs_position_covariance(_covariance_teme_km2, _jd_whole, _jd_fraction),
    do: :erlang.nif_error(:nif_not_loaded)

  # --- TimeScales split TT ---
  def eop_time_scales_from_tt_split(_jd_whole, _tt_fraction), do: :erlang.nif_error(:nif_not_loaded)

  def eop_time_scales_from_tt_split_validated(_jd_whole, _tt_fraction, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  # --- ISO 8601 / RFC 3339 ---
  def iso8601_constants, do: :erlang.nif_error(:nif_not_loaded)

  def iso8601_parse_datetime(
        _text,
        _scale,
        _allow_24_hour,
        _require_utc_designator,
        _allow_space_separator,
        _allow_ordinal_date,
        _allow_lowercase
      ), do: :erlang.nif_error(:nif_not_loaded)

  def iso8601_parse_instant(
        _text,
        _scale,
        _allow_24_hour,
        _require_utc_designator,
        _allow_space_separator,
        _allow_ordinal_date,
        _allow_lowercase
      ), do: :erlang.nif_error(:nif_not_loaded)

  def iso8601_format_fixed(_instant, _fractional_digits), do: :erlang.nif_error(:nif_not_loaded)
  def iso8601_format_full(_instant), do: :erlang.nif_error(:nif_not_loaded)

  def iso8601_format_with_options(_instant, _date_format, _separator, _precision, _utc_suffix),
    do: :erlang.nif_error(:nif_not_loaded)

  # --- GPS coordinate seconds / days & split MJD ---
  def gps_coord_constants, do: :erlang.nif_error(:nif_not_loaded)
  def gps_coord_seconds_new(_scale, _whole_s, _frac_s), do: :erlang.nif_error(:nif_not_loaded)
  def gps_coord_seconds_from_seconds(_scale, _seconds), do: :erlang.nif_error(:nif_not_loaded)
  def gps_coord_seconds_to_seconds(_scale, _whole_s, _frac_s), do: :erlang.nif_error(:nif_not_loaded)
  def gps_coord_seconds_to_instant(_scale, _whole_s, _frac_s), do: :erlang.nif_error(:nif_not_loaded)
  def gps_coord_seconds_from_instant(_instant), do: :erlang.nif_error(:nif_not_loaded)
  def instant_from_gps_coord_seconds(_scale, _seconds), do: :erlang.nif_error(:nif_not_loaded)
  def instant_to_gps_coord_seconds(_instant), do: :erlang.nif_error(:nif_not_loaded)
  def gps_coord_days_new(_scale, _days, _fraction), do: :erlang.nif_error(:nif_not_loaded)
  def gps_coord_days_to_days(_scale, _days, _fraction), do: :erlang.nif_error(:nif_not_loaded)
  def gps_coord_days_to_instant(_scale, _days, _fraction), do: :erlang.nif_error(:nif_not_loaded)
  def gps_coord_days_from_instant(_instant), do: :erlang.nif_error(:nif_not_loaded)
  def mjd_split_new(_scale, _mjd_whole, _fraction), do: :erlang.nif_error(:nif_not_loaded)
  def mjd_split_to_mjd(_scale, _mjd_whole, _fraction), do: :erlang.nif_error(:nif_not_loaded)
  def mjd_split_to_instant(_scale, _mjd_whole, _fraction), do: :erlang.nif_error(:nif_not_loaded)
  def mjd_split_from_instant(_instant), do: :erlang.nif_error(:nif_not_loaded)

  # --- CCSDS CDS & CUC binary time codes ---
  def ccsds_time_constants, do: :erlang.nif_error(:nif_not_loaded)
  def ccsds_cds_p_field_new(_agency_epoch, _day_width, _resolution), do: :erlang.nif_error(:nif_not_loaded)
  def ccsds_cds_p_field_from_byte(_byte), do: :erlang.nif_error(:nif_not_loaded)
  def ccsds_cds_p_field_to_byte(_agency_epoch, _day_width, _resolution), do: :erlang.nif_error(:nif_not_loaded)
  def ccsds_cds_new(_epoch, _day_width, _days, _millis_of_day, _sub_millis), do: :erlang.nif_error(:nif_not_loaded)
  def ccsds_cds_meta(_epoch, _day_width, _days, _millis_of_day, _sub_millis), do: :erlang.nif_error(:nif_not_loaded)

  def ccsds_cds_to_instant(_epoch, _day_width, _days, _millis_of_day, _sub_millis),
    do: :erlang.nif_error(:nif_not_loaded)

  def ccsds_cds_from_instant(_instant, _epoch, _day_width, _resolution), do: :erlang.nif_error(:nif_not_loaded)
  def ccsds_cds_decode(_bytes, _implicit_p_field, _agency_epoch_mjd), do: :erlang.nif_error(:nif_not_loaded)

  def ccsds_cds_encode(_epoch, _day_width, _days, _millis_of_day, _sub_millis, _include_p_field),
    do: :erlang.nif_error(:nif_not_loaded)

  def ccsds_cuc_p_field_new(_agency_epoch, _coarse_octets, _fine_octets, _agency_reserved_bits),
    do: :erlang.nif_error(:nif_not_loaded)

  def ccsds_cuc_p_field_from_bytes(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def ccsds_cuc_p_field_to_bytes(_agency_epoch, _coarse_octets, _fine_octets, _agency_reserved_bits),
    do: :erlang.nif_error(:nif_not_loaded)

  def ccsds_cuc_new(_epoch, _coarse_octets, _fine_octets, _coarse_seconds, _fine_fraction),
    do: :erlang.nif_error(:nif_not_loaded)

  def ccsds_cuc_p_field(_epoch, _coarse_octets, _fine_octets, _coarse_seconds, _fine_fraction),
    do: :erlang.nif_error(:nif_not_loaded)

  def ccsds_cuc_to_instant(_epoch, _coarse_octets, _fine_octets, _coarse_seconds, _fine_fraction),
    do: :erlang.nif_error(:nif_not_loaded)

  def ccsds_cuc_from_instant(_instant, _epoch, _coarse_octets, _fine_octets), do: :erlang.nif_error(:nif_not_loaded)
  def ccsds_cuc_decode(_bytes, _implicit_p_field, _agency_epoch), do: :erlang.nif_error(:nif_not_loaded)

  def ccsds_cuc_encode(_epoch, _coarse_octets, _fine_octets, _coarse_seconds, _fine_fraction, _include_p_field),
    do: :erlang.nif_error(:nif_not_loaded)

  # --- Batch observables with media & direct MmapTerrain DTED builders ---
  def terrain_store_mmap_from_dted_tree(_root), do: :erlang.nif_error(:nif_not_loaded)
  def terrain_store_mmap_from_dted_tile_list(_entries), do: :erlang.nif_error(:nif_not_loaded)

  # --- Body-fixed frames (IAU WGCCRE 2015, binary PCK, lunar PA/ME, surface observers) ---
  def body_frames_moon_constants, do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_iau_bodies, do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_iau_body_from_naif_id(_naif_id), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_iau_body_info(_body_label), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_fixed_position_new(_frame, _pos), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_fixed_state_new(_frame, _pos, _vel), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_inertial_position_new(_center_body_id, _pos), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_inertial_state_new(_center_body_id, _pos, _vel), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_orientation_state_transform_6x6(_frame, _et, _rot, _rate), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_orientation_angular_velocity_icrf(_frame, _et, _rot, _rate), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_orientation_angular_velocity_fixed(_frame, _et, _rot, _rate), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_icrf_to_body_fixed_position(_frame, _et, _rot, _rate, _center_body_id, _pos),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_body_fixed_to_icrf_position(_frame, _et, _rot, _rate, _pos_frame, _pos),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_icrf_to_body_fixed_state(_frame, _et, _rot, _rate, _center_body_id, _pos, _vel),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_body_fixed_to_icrf_state(_frame, _et, _rot, _rate, _state_frame, _pos, _vel),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_iau_orientation_angles(_body_label, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_iau_angles_prime_meridian_0_2pi_rad(_body_label, _et, _ra, _dec, _w, _dra, _ddec, _dw),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_iau_angles_pole_ra_0_2pi_rad(_body_label, _et, _ra, _dec, _w, _dra, _ddec, _dw),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_iau_angles_to_orientation(_body_label, _et, _ra, _dec, _w, _dra, _ddec, _dw),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_iau_orientation(_body_label, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_iau_orientation_by_naif_id(_naif_body_id, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_parse_daf_pck(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_pck_from_bytes(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_pck_load(_path), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_pck_file_record(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_pck_segments(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_pck_raw_transform(_handle, _frame_id, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_pck_orientation(_handle, _frame_id, _center_body_id, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_pck_transform_from_inertial_frame(_handle, _frame_id, _inertial_frame_id, _epoch),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_pck_transform_state_transform_6x6(_frame_id, _base_frame_id, _et, _rot, _rate),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_pck_transform_angular_velocity_base(_frame_id, _base_frame_id, _et, _rot, _rate),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_pck_kernels_new, do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_pck_kernels_push(_handle, _pck), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_pck_kernels_push_bytes(_handle, _bytes), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_pck_kernels_load(_handle, _path), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_pck_kernels_len(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_pck_kernels_is_empty(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_pck_kernels_list(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_pck_kernels_raw_transform(_handle, _frame_id, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_pck_kernels_orientation(_handle, _frame_id, _center_body_id, _epoch),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_pck_kernels_transform_from_inertial_frame(_handle, _frame_id, _inertial_frame_id, _epoch),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_moon_series_info(_series), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_moon_pa_to_me_matrix(_series), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_moon_me_to_pa_matrix(_series), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_moon_pa_to_me_position(_frame, _pos), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_moon_me_to_pa_position(_frame, _pos), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_moon_pa_to_me_state(_frame, _pos, _vel), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_moon_me_to_pa_state(_frame, _pos, _vel), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_moon_pa_to_me_orientation(_frame, _et, _rot, _rate), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_moon_me_to_pa_orientation(_frame, _et, _rot, _rate), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_moon_pa_orientation_from_pck(_handle, _series, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_moon_me_orientation_from_pck(_handle, _series, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_moon_pa_orientation_from_kernels(_handle, _series, _epoch), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_moon_me_orientation_from_kernels(_handle, _series, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_ellipsoid_triaxial(_a, _b, _c), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_ellipsoid_sphere(_r), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_ellipsoid_oblate(_eq, _polar), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_ellipsoid_from_flattening(_eq, _f), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_ellipsoid_from_iau_body(_body_label), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_ellipsoid_is_biaxial(_a, _b, _c), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_ellipsoid_flattening(_a, _b, _c), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_ellipsoid_surface_normal(_a, _b, _c, _pt), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_ellipsoid_nearest_point(_a, _b, _c, _pt), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_ellipsoid_surface_point_at_direction(_a, _b, _c, _dir), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_ellipsoid_surface_intercept(_a, _b, _c, _origin, _dir), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_planetocentric_from_radians(_lon, _lat, _r), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_planetocentric_from_degrees(_lon, _lat, _r), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_planetocentric_longitude_east_deg(_lon, _lat, _r), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_planetocentric_latitude_deg(_lon, _lat, _r), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_planetographic_longitude_deg(_lon, _lat, _alt, _sense), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_planetographic_latitude_deg(_lon, _lat, _alt, _sense), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_planetocentric_to_body_fixed(_frame, _lon, _lat, _r), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_body_fixed_to_planetocentric(_frame, _pos), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_planetocentric_surface_to_body_fixed(_frame, _a, _b, _c, _lon, _lat),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_planetographic_from_radians(_lon, _lat, _alt, _sense), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_planetographic_from_degrees(_lon, _lat, _alt, _sense), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_planetographic_to_body_fixed(_frame, _a, _b, _c, _lon, _lat, _alt, _sense),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_body_fixed_to_planetographic(_frame, _pos, _a, _b, _c, _sense), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_sub_observer_point(_a, _b, _c, _obs_frame, _obs_pos, _method), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_surface_illumination_angles(
        _a,
        _b,
        _c,
        _surf_frame,
        _surf_pos,
        _obs_frame,
        _obs_pos,
        _illum_frame,
        _illum_pos
      ), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_illumination_phase_deg(_phase, _inc, _em), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_illumination_incidence_deg(_phase, _inc, _em), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_illumination_emission_deg(_phase, _inc, _em), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_illumination_illuminator_elevation_deg(_phase, _inc, _em), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_observer_from_body_fixed(_frame, _pos, _a, _b, _c), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_observer_from_planetographic(_frame, _a, _b, _c, _lon, _lat, _alt, _sense),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_observer_from_planetocentric(_frame, _a, _b, _c, _lon, _lat, _r),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_observer_surface_normal(_frame, _a, _b, _c, _pos), do: :erlang.nif_error(:nif_not_loaded)
  def body_frames_observer_local_enu_basis(_frame, _a, _b, _c, _pos), do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_observer_look_angle(_frame, _a, _b, _c, _pos, _target_frame, _target_pos),
    do: :erlang.nif_error(:nif_not_loaded)

  def body_frames_observe_from_body_surface(
        _obs_frame,
        _a,
        _b,
        _c,
        _obs_pos,
        _orient_frame,
        _et,
        _rot,
        _rate,
        _target,
        _light_time,
        _deflection,
        _aberration
      ), do: :erlang.nif_error(:nif_not_loaded)

  # --- instants, frames at stated time scales, observed bodies ---
  def instant_from_calendar(_label, _date, _clock), do: :erlang.nif_error(:nif_not_loaded)
  def instant_to_calendar(_time), do: :erlang.nif_error(:nif_not_loaded)
  def instant_from_day_of_year(_label, _year, _day), do: :erlang.nif_error(:nif_not_loaded)
  def instant_to_day_of_year(_time), do: :erlang.nif_error(:nif_not_loaded)
  def instant_from_gnss_week(_label, _week, _tow_s), do: :erlang.nif_error(:nif_not_loaded)
  def instant_to_gnss_week(_time), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_week_normalized(_label, _week, _tow_s), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_week_unrolled(_label, _week, _rollovers), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_week_from_calendar(_label, _date), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_seconds_of_week(_date, _clock), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_week_epoch_julian_day_number(_label), do: :erlang.nif_error(:nif_not_loaded)
  def gnss_week_and_seconds(_seconds), do: :erlang.nif_error(:nif_not_loaded)
  def instant_from_whole_j2000_seconds(_label, _seconds), do: :erlang.nif_error(:nif_not_loaded)
  def instant_from_j2000_seconds(_label, _seconds), do: :erlang.nif_error(:nif_not_loaded)
  def instant_to_j2000_seconds(_time), do: :erlang.nif_error(:nif_not_loaded)
  def instant_to_whole_j2000_seconds(_time, _round, _leap), do: :erlang.nif_error(:nif_not_loaded)
  def instant_from_normalized_julian_date(_label, _whole, _fraction), do: :erlang.nif_error(:nif_not_loaded)
  def instant_to_julian_date(_time), do: :erlang.nif_error(:nif_not_loaded)
  def instant_from_unix(_label, _unit, _value, _utc), do: :erlang.nif_error(:nif_not_loaded)
  def instant_to_unix(_time, _unit, _utc, _round, _leap), do: :erlang.nif_error(:nif_not_loaded)
  def julian_date_add_seconds(_date, _seconds), do: :erlang.nif_error(:nif_not_loaded)
  def seconds_between_julian_dates(_later, _earlier), do: :erlang.nif_error(:nif_not_loaded)
  def civil_from_julian_date(_date), do: :erlang.nif_error(:nif_not_loaded)
  def civil_from_j2000_seconds(_seconds), do: :erlang.nif_error(:nif_not_loaded)
  def civil_julian_day_number(_year, _month, _day), do: :erlang.nif_error(:nif_not_loaded)
  def civil_from_julian_day_number(_number), do: :erlang.nif_error(:nif_not_loaded)
  def coordinate_scale_jd(_from, _to, _jd), do: :erlang.nif_error(:nif_not_loaded)
  def time_label_states_time(_label_s, _time_s, _label), do: :erlang.nif_error(:nif_not_loaded)
  def check_ut1_coverage_at(_jd_tt, _tables, _validity), do: :erlang.nif_error(:nif_not_loaded)
  def time_scales_at(_time, _tables, _validity), do: :erlang.nif_error(:nif_not_loaded)
  def time_scales_julian_date(_scales, _label), do: :erlang.nif_error(:nif_not_loaded)
  def frame_rotation(_scales, _from, _to, _polar_motion, _validity), do: :erlang.nif_error(:nif_not_loaded)

  def frame_position(_scales, _to_itrs, _position_km, _polar_motion, _skyfield_compat, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def gcrs_to_teme(_scales, _position_km, _velocity_km_s, _skyfield_compat, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def greenwich_sidereal_time(_scales, _validity), do: :erlang.nif_error(:nif_not_loaded)
  def greenwich_mean_sidereal_time_from_j2000_seconds(_seconds), do: :erlang.nif_error(:nif_not_loaded)
  def itrs_to_topocentric(_target_itrs_km, _station), do: :erlang.nif_error(:nif_not_loaded)
  def earth_orientation_at(_scales, _polar_motion, _validity), do: :erlang.nif_error(:nif_not_loaded)
  def earth_orientation_describe(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def earth_orientation_position_km(_handle, _to_itrf, _position_km), do: :erlang.nif_error(:nif_not_loaded)

  def earth_orientation_state_km(_handle, _to_itrf, _position_km, _velocity_km_s),
    do: :erlang.nif_error(:nif_not_loaded)

  def almanac_geocentric_ecliptic(_scales, _position_true_of_date_m, _validity), do: :erlang.nif_error(:nif_not_loaded)
  def body_apparent_geocentric(_kernel, _scales, _target_naif, _validity), do: :erlang.nif_error(:nif_not_loaded)

  def body_apparent_topocentric(_kernel, _scales, _target_naif, _station, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def bodies_az_el(_body, _station, _datetime, _validity), do: :erlang.nif_error(:nif_not_loaded)
  def bodies_elevation_deg(_body, _station, _datetime, _validity), do: :erlang.nif_error(:nif_not_loaded)
  def bodies_moon_illumination(_station, _datetime, _validity), do: :erlang.nif_error(:nif_not_loaded)

  def bodies_find_elevation_crossings(
        _body,
        _station,
        _start_datetime,
        _end_datetime,
        _elevation_threshold_deg,
        _step_seconds,
        _time_tolerance_seconds,
        _validity
      ), do: :erlang.nif_error(:nif_not_loaded)

  def bodies_find_moon_transits(
        _station,
        _start_datetime,
        _end_datetime,
        _step_seconds,
        _time_tolerance_seconds,
        _validity
      ), do: :erlang.nif_error(:nif_not_loaded)

  def spk_file_record(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def spk_directory(_bytes), do: :erlang.nif_error(:nif_not_loaded)
  def spk_segment_state(_bytes, _byte_order, _segment, _et), do: :erlang.nif_error(:nif_not_loaded)
  def spk_state_in_frame(_handle, _target, _center, _et, _frame), do: :erlang.nif_error(:nif_not_loaded)
  def spk_kernels_new(_handles), do: :erlang.nif_error(:nif_not_loaded)
  def spk_kernels_state(_handle, _target, _center, _et, _frame), do: :erlang.nif_error(:nif_not_loaded)
  def spk_inertial_frame_name(_frame), do: :erlang.nif_error(:nif_not_loaded)
  def spk_inertial_frame_rotation(_from, _to), do: :erlang.nif_error(:nif_not_loaded)

  def observe_analytic(_lat_deg, _lon_deg, _alt_km, _datetime, _target, _options, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def observe_spk_body_full(_handle, _lat_deg, _lon_deg, _alt_km, _datetime, _naif_id, _options, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def observe_spk_body_default(_handle, _lat_deg, _lon_deg, _alt_km, _datetime, _naif_id, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def observe_barycentric_state(
        _handle,
        _lat_deg,
        _lon_deg,
        _alt_km,
        _datetime,
        _position_km,
        _velocity_km_s,
        _options,
        _validity
      ), do: :erlang.nif_error(:nif_not_loaded)

  def almanac_meridian_transits(_kernel, _body, _site, _start, _end, _step_seconds, _time_tolerance_seconds, _validity),
    do: :erlang.nif_error(:nif_not_loaded)

  def almanac_moon_phase_deg(_kernel, _at), do: :erlang.nif_error(:nif_not_loaded)
  def frame_catalog_parameters_at(_from_frame, _to_frame, _epoch_year), do: :erlang.nif_error(:nif_not_loaded)
  def sun_moon_ecef_batch(_epochs_unix_us, _polar_motion), do: :erlang.nif_error(:nif_not_loaded)
  def data_is_retryable_product_status(_status), do: :erlang.nif_error(:nif_not_loaded)
  def atmosphere_nrlmsise00(_input), do: :erlang.nif_error(:nif_not_loaded)
  def atmosphere_metric_switches, do: :erlang.nif_error(:nif_not_loaded)
  def atmosphere_local_solar_time(_seconds_of_day, _longitude_deg), do: :erlang.nif_error(:nif_not_loaded)

  def data_exact_cache_build_commit(_fields, _source, _entry_id, _product, _archive, _provenance),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_exact_cache_verify_commit(_fields, _source, _record, _product, _archive, _provenance),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_exact_cache_identity_sha256(_fields), do: :erlang.nif_error(:nif_not_loaded)
  def force_state_derivative(_model, _state, _context), do: :erlang.nif_error(:nif_not_loaded)
  def force_difference_quotients(_model, _parameters, _state, _context), do: :erlang.nif_error(:nif_not_loaded)

  def covariance_ephemeris(_initial_state, _matrix, _epochs_tdb_seconds, _options, _context),
    do: :erlang.nif_error(:nif_not_loaded)

  def covariance_ephemeris_at(_ephemeris, _epoch_tdb_seconds), do: :erlang.nif_error(:nif_not_loaded)

  def data_station_obs_url_catalog_details(_station, _year, _month, _day, _sample),
    do: :erlang.nif_error(:nif_not_loaded)

  def data_station_obs_protocol, do: :erlang.nif_error(:nif_not_loaded)
  def event_sign_change_bracketed(_first, _second), do: :erlang.nif_error(:nif_not_loaded)
  def event_crossings(_function, _window, _threshold), do: :erlang.nif_error(:nif_not_loaded)
  def event_extrema(_function, _window), do: :erlang.nif_error(:nif_not_loaded)
  def event_state_changes(_function, _window), do: :erlang.nif_error(:nif_not_loaded)
  def event_bisect(_function, _low, _high, _refinement), do: :erlang.nif_error(:nif_not_loaded)
  def geofence_distance_to_boundary_planar_fast(_handle, _position), do: :erlang.nif_error(:nif_not_loaded)
  def geofence_planar_fast_path_applies(_handle, _position), do: :erlang.nif_error(:nif_not_loaded)
  def geofence_edge_count(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def harmonic_gravity_earth_egm96_truncated(_degree, _order), do: :erlang.nif_error(:nif_not_loaded)
  def harmonic_gravity_from_coefficients(_constants, _coefficients), do: :erlang.nif_error(:nif_not_loaded)
  def harmonic_gravity_from_table(_constants, _table), do: :erlang.nif_error(:nif_not_loaded)

  def broadcast_ionosphere_delay(_model, _receiver, _direction, _instant, _frequency_hz),
    do: :erlang.nif_error(:nif_not_loaded)

  def galileo_effective_ionisation_level(_coefficients, _modified_dip_latitude_deg),
    do: :erlang.nif_error(:nif_not_loaded)

  def ocean_loading_blq_blocks(_text), do: :erlang.nif_error(:nif_not_loaded)
  def ocean_loading_blq_block(_text), do: :erlang.nif_error(:nif_not_loaded)
  def ocean_loading_blq_write(_blocks), do: :erlang.nif_error(:nif_not_loaded)
  def scenario_ionex_fingerprint(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def scenario_validate(_text), do: :erlang.nif_error(:nif_not_loaded)
  def scenario_epochs(_text, _max_epochs), do: :erlang.nif_error(:nif_not_loaded)
  def scenario_satellites(_text), do: :erlang.nif_error(:nif_not_loaded)
  def scenario_spp_observations(_bytes, _epoch_index), do: :erlang.nif_error(:nif_not_loaded)
  def scenario_rinex_obs(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  def scenario_simulate_with_source(_text, _source, _source_identity, _ionex, _max_epochs),
    do: :erlang.nif_error(:nif_not_loaded)

  def scenario_source_fingerprint(_text, _source, _ionex, _max_epochs), do: :erlang.nif_error(:nif_not_loaded)
  def space_weather_days(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def space_weather_monthly(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def space_weather_day(_handle, _date), do: :erlang.nif_error(:nif_not_loaded)
  def solid_earth_tide_defaults(_gravity), do: :erlang.nif_error(:nif_not_loaded)
  def solid_earth_tide_corrections_at_epoch(_tide, _epoch_tdb_seconds, _context), do: :erlang.nif_error(:nif_not_loaded)

  def solid_earth_tide_corrections_for_bodies(_tide, _sun_itrf_km, _moon_itrf_km),
    do: :erlang.nif_error(:nif_not_loaded)

  def solid_earth_pole_tide_defaults, do: :erlang.nif_error(:nif_not_loaded)

  def solid_earth_pole_tide_correction(_mu_earth_km3_s2, _reference_radius_km, _scales, _polar_motion),
    do: :erlang.nif_error(:nif_not_loaded)
end
