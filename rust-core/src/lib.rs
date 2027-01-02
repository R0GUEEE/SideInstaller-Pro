//! SideInstaller's Rust core: a C FFI shim over `idevice` and `isideload`.
//!
//! No panic crosses the boundary, and every fallible call returns an error code
//! plus a message the caller frees with `si_string_free`.

// Link idevice's C FFI crate so its `#[no_mangle]` symbols are exported to
// Swift. Aliased to `_` because only the exports are used.
extern crate idevice_ffi as _;

mod account;
mod apple_session;
mod certs;
mod entitlements;
mod error_text;
mod ffi_util;
mod logging;
mod p12;
mod pairing;
mod portal;
mod profiles;
mod wireless_pair;

use std::ffi::{c_char, c_void};

use ffi_util::cstr;

// Re-export FFI types so the generated header / Swift see them.
pub use account::{SignSession, TwoFactorCb};
pub use certs::CertSession;
pub use pairing::{PairResult, PinCb, ReadyCb};
pub use wireless_pair::ClientPinCb;

/// Initialise the logging spine. `cb` receives every formatted log line
/// (idevice's tracing output included). `ctx` is passed back untouched.
///
/// Returns 0 on success, 1 if logging was already initialised.
#[no_mangle]
pub extern "C" fn si_log_init(cb: logging::LogCallback, ctx: *mut c_void) -> i32 {
    logging::init(cb, ctx)
}

/// Liveness probe: logs through `tracing` and returns a string to free.
#[no_mangle]
pub extern "C" fn si_ping() -> *mut c_char {
    tracing::info!("si_ping: Rust core alive (idevice {} linked)", idevice_version());
    cstr(format!(
        "pong from sideinstaller_ffi — idevice {} linked, tokio runtime available",
        idevice_version()
    ))
}

/// Best-effort idevice version string for diagnostics.
fn idevice_version() -> &'static str {
    // idevice exports no runtime version; the pin lives in Cargo.toml.
    "@7bd551c"
}

/// Free a `*mut c_char` previously returned by this library.
///
/// # Safety
/// `p` must be null or a pointer returned by one of this library's functions.
#[no_mangle]
pub unsafe extern "C" fn si_string_free(p: *mut c_char) {
    ffi_util::string_free(p);
}

// ---------------------------------------------------------------------------
// Pairing — the RPPairing host
// ---------------------------------------------------------------------------

/// Run the RPPairing host, blocking until a device pairs, so run it off the
/// main thread. `ready_cb` carries the Bonjour details and `pin_cb` the PIN;
/// `out` receives the device info and the pairing file's path.
///
/// # Safety
/// See `pairing::run_host`. `out` must point to a writable `PairResult`.
#[no_mangle]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn si_pairing_run_host(
    bind_addr: *const c_char,
    port: u16,
    name: *const c_char,
    model: *const c_char,
    out_path: *const c_char,
    host_alt_irk_hex: *const c_char,
    host_identifier: *const c_char,
    ready_cb: ReadyCb,
    pin_cb: PinCb,
    ctx: *mut c_void,
    out: *mut PairResult,
) -> i32 {
    pairing::run_host(
        bind_addr,
        port,
        name,
        model,
        out_path,
        host_alt_irk_hex,
        host_identifier,
        ready_cb,
        pin_cb,
        ctx,
        out,
    )
}

/// Free the heap strings inside a `PairResult`.
///
/// # Safety
/// `r` must be null or a `PairResult` populated by `si_pairing_run_host`.
#[no_mangle]
pub unsafe extern "C" fn si_pairing_result_free(r: *mut PairResult) {
    pairing::result_free(r)
}

/// Wireless pairing client: connect to a Bonjour-discovered RPPairing host at
/// `host:port`, run `setupManualPairing`, and write the pairing file to
/// `out_path`. `pin_cb` is called when the target shows a 6-digit code; it must
/// NUL-terminate a string in `out_buf` (at most `buf_len` bytes) and return 1,
/// or return 0 to abort. On success `*out_device` is a heap string naming the
/// paired device; free with `si_string_free`.
///
/// # Safety
/// All `*const c_char` args must be null or valid C strings; out pointers valid.
#[no_mangle]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn si_pairing_connect_client(
    host: *const c_char,
    port: u16,
    out_path: *const c_char,
    pin_cb: ClientPinCb,
    ctx: *mut c_void,
    out_device: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    wireless_pair::connect_client(host, port, out_path, pin_cb, ctx, out_device, out_error)
}


// ---------------------------------------------------------------------------
// Account — Apple ID sign-in and signing
// ---------------------------------------------------------------------------

/// Sign in, open a developer session and build a signer. Blocks; `twofa_cb` is
/// called when a 2FA code is needed. If `remember_session` is non-zero, a saved
/// developer session is reused while valid and new ones are saved (see
/// `apple_session`).
///
/// # Safety
/// See `account::apple_signin`.
#[no_mangle]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn si_apple_signin(
    apple_id: *const c_char,
    password: *const c_char,
    anisette_url: *const c_char,
    machine_name: *const c_char,
    storage_dir: *const c_char,
    remember_session: i32,
    twofa_cb: TwoFactorCb,
    ctx: *mut c_void,
    out_session: *mut *mut SignSession,
    out_summary: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    account::apple_signin(
        apple_id, password, anisette_url, machine_name, storage_dir, remember_session, twofa_cb,
        ctx, out_session, out_summary, out_error,
    )
}

/// As `si_apple_signin`, but selects the developer team `team_id` (NULL or empty
/// for the first team). For Apple IDs with more than one team.
///
/// # Safety
/// See `account::apple_signin_with_team`.
#[no_mangle]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn si_apple_signin_with_team(
    apple_id: *const c_char,
    password: *const c_char,
    anisette_url: *const c_char,
    machine_name: *const c_char,
    storage_dir: *const c_char,
    remember_session: i32,
    team_id: *const c_char,
    twofa_cb: TwoFactorCb,
    ctx: *mut c_void,
    out_session: *mut *mut SignSession,
    out_summary: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    account::apple_signin_with_team(
        apple_id, password, anisette_url, machine_name, storage_dir, remember_session, team_id,
        twofa_cb, ctx, out_session, out_summary, out_error,
    )
}

/// List the developer teams on an Apple ID as JSON. Reuses the saved developer
/// session, so calling this before `si_apple_signin` doesn't ask for 2FA twice.
///
/// # Safety
/// See `account::signing_teams`.
#[no_mangle]
pub unsafe extern "C" fn si_signing_teams(
    apple_id: *const c_char,
    password: *const c_char,
    anisette_url: *const c_char,
    storage_dir: *const c_char,
    twofa_cb: TwoFactorCb,
    ctx: *mut c_void,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    account::signing_teams(
        apple_id, password, anisette_url, storage_dir, twofa_cb, ctx, out_json, out_error,
    )
}

/// Sign the IPA at `ipa_path`, returning the `.app` bundle's path. Blocks.
/// `udid` is registered with the team first; pass NULL to skip that.
/// `pairing_file_path` goes into AltStore's bundle; pass NULL for none.
/// A non-zero `increased_memory_limit` enables that capability on the app's
/// App IDs first, so the profile grants it. A zero `app_group` leaves them
/// without an app group, for an app that renews its own profile.
///
/// `options_json` is an optional JSON object: `custom_app_id`, `profile_override`,
/// `extensions_behavior` (`RegisterAll` / `ReuseMain` / `RemoveExtensions`), and
/// `entitlements` (scope → entitlement dictionary; `null` removes a key).
///
/// # Safety
/// See `account::sign_ipa`.
#[no_mangle]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn si_sign_ipa(
    session: *mut SignSession,
    ipa_path: *const c_char,
    udid: *const c_char,
    device_name: *const c_char,
    pairing_file_path: *const c_char,
    increased_memory_limit: i32,
    app_group: i32,
    options_json: *const c_char,
    out_signed_path: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    account::sign_ipa(
        session,
        ipa_path,
        udid,
        device_name,
        pairing_file_path,
        increased_memory_limit != 0,
        app_group != 0,
        options_json,
        out_signed_path,
        out_error,
    )
}

/// Set `*out_json` to the sign-in an app needs to renew its own provisioning
/// profile: `{team_id, adsid, token, token_expires, anisette_identifier,
/// anisette_adi_pb}`. Blocks, but asks Apple nothing.
///
/// # Safety
/// See `account::signing_account`.
#[no_mangle]
pub unsafe extern "C" fn si_signing_account(
    session: *mut SignSession,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    account::signing_account(session, out_json, out_error)
}

/// Build SideStore's `Account.sideconf` payload, setting `*out_json` to it.
/// Blocks.
///
/// # Safety
/// See `account::account_config`.
#[no_mangle]
pub unsafe extern "C" fn si_account_config(
    session: *mut SignSession,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    account::account_config(session, out_json, out_error)
}

/// Set `*out_json` to what signing an app whose main bundle ID is `bundle_id`
/// would cost in App IDs. Blocks; registers nothing.
///
/// # Safety
/// See `account::appid_quota`.
#[no_mangle]
pub unsafe extern "C" fn si_appid_quota(
    session: *mut SignSession,
    bundle_id: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    account::appid_quota(session, bundle_id, out_json, out_error)
}

/// Free a sign session.
///
/// # Safety
/// `session` must be null or a pointer from `si_apple_signin`.
#[no_mangle]
pub unsafe extern "C" fn si_sign_session_free(session: *mut SignSession) {
    account::sign_session_free(session)
}

/// Forget the developer session saved for `apple_id`, so its next sign-in logs
/// in to Apple again. Returns 1 if one was saved, 0 otherwise.
///
/// # Safety
/// Both arguments must be null or valid C strings.
#[no_mangle]
pub unsafe extern "C" fn si_forget_apple_session(
    storage_dir: *const c_char,
    apple_id: *const c_char,
) -> i32 {
    match (ffi_util::req_str(storage_dir), ffi_util::req_str(apple_id)) {
        (Some(dir), Some(id)) => apple_session::forget(std::path::Path::new(&dir), &id) as i32,
        _ => 0,
    }
}

// ---------------------------------------------------------------------------
// Certificates — list, revoke, import and export
// ---------------------------------------------------------------------------

/// Open a developer session on the first team for certificate management.
/// Blocks, and needs no device.
///
/// # Safety
/// See `certs::cert_signin`.
#[no_mangle]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn si_cert_signin(
    apple_id: *const c_char,
    password: *const c_char,
    anisette_url: *const c_char,
    machine_name: *const c_char,
    storage_dir: *const c_char,
    twofa_cb: TwoFactorCb,
    ctx: *mut c_void,
    out_session: *mut *mut CertSession,
    out_summary: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    certs::cert_signin(
        apple_id, password, anisette_url, machine_name, storage_dir, twofa_cb, ctx,
        out_session, out_summary, out_error,
    )
}

/// List the team's certificates as JSON in `*out_json`. Blocks.
///
/// # Safety
/// See `certs::cert_list`.
#[no_mangle]
pub unsafe extern "C" fn si_cert_list(
    session: *mut CertSession,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    certs::cert_list(session, out_json, out_error)
}

/// Revoke the development certificate with `serial_number`. Blocks.
///
/// # Safety
/// See `certs::cert_revoke`.
#[no_mangle]
pub unsafe extern "C" fn si_cert_revoke(
    session: *mut CertSession,
    serial_number: *const c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    certs::cert_revoke(session, serial_number, out_error)
}

/// Sign with the certificate in a PKCS#12 archive (SideStore's export) from
/// now on, once the portal lists it on the session's team; JSON in
/// `*out_json`. Returns 3 when no certificate on the team has its key. Blocks.
///
/// # Safety
/// See `certs::cert_import`.
#[no_mangle]
pub unsafe extern "C" fn si_cert_import(
    session: *mut CertSession,
    p12: *const u8,
    p12_len: usize,
    password: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    certs::cert_import(session, p12, p12_len, password, out_json, out_error)
}

/// Write the certificate with `serial_number` and its private key to
/// `out_path` as a PKCS#12 archive encrypted with `password`. Returns 3 when
/// it isn't the certificate SideInstaller signs with. Blocks.
///
/// # Safety
/// See `certs::cert_export`.
#[no_mangle]
pub unsafe extern "C" fn si_cert_export(
    session: *mut CertSession,
    serial_number: *const c_char,
    password: *const c_char,
    out_path: *const c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    certs::cert_export(session, serial_number, password, out_path, out_error)
}

/// Free a certificate session.
///
/// # Safety
/// `session` must be null or a pointer from `si_cert_signin`.
#[no_mangle]
pub unsafe extern "C" fn si_cert_session_free(session: *mut CertSession) {
    certs::cert_session_free(session)
}

/// List the team's App IDs as JSON in `*out_json`. Blocks.
///
/// # Safety
/// See `entitlements::appid_list`.
#[no_mangle]
pub unsafe extern "C" fn si_appid_list(
    session: *mut CertSession,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    entitlements::appid_list(session, out_json, out_error)
}

/// Enable the comma-separated `capabilities` on one App ID, reporting each
/// outcome as JSON in `*out_json`. Blocks.
///
/// # Safety
/// See `entitlements::appid_enable`.
#[no_mangle]
pub unsafe extern "C" fn si_appid_enable(
    session: *mut CertSession,
    app_id_id: *const c_char,
    capabilities: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    entitlements::appid_enable(session, app_id_id, capabilities, out_json, out_error)
}

/// As `si_cert_signin`, but selects the developer team `team_id` on a
/// multi-team Apple ID.
///
/// # Safety
/// See `certs::cert_signin_with_team`.
#[no_mangle]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn si_cert_signin_with_team(
    apple_id: *const c_char,
    password: *const c_char,
    anisette_url: *const c_char,
    machine_name: *const c_char,
    storage_dir: *const c_char,
    team_id: *const c_char,
    twofa_cb: TwoFactorCb,
    ctx: *mut c_void,
    out_session: *mut *mut CertSession,
    out_summary: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    certs::cert_signin_with_team(
        apple_id, password, anisette_url, machine_name, storage_dir, team_id, twofa_cb, ctx,
        out_session, out_summary, out_error,
    )
}

/// Inspect a development certificate's X.509 details and fingerprints as JSON.
/// `serial` may be NULL/empty for the first certificate with bytes.
///
/// # Safety
/// `session` must be null or a pointer from `si_cert_signin`.
#[no_mangle]
pub unsafe extern "C" fn si_cert_inspect(
    session: *mut CertSession,
    serial: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    portal::si_cert_inspect(session, serial, out_json, out_error)
}

/// Live OCSP revocation check for a development certificate as JSON.
///
/// # Safety
/// See `si_cert_inspect`.
#[no_mangle]
pub unsafe extern "C" fn si_cert_ocsp_check(
    session: *mut CertSession,
    serial: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    portal::si_cert_ocsp_check(session, serial, out_json, out_error)
}

/// Dispatch a Developer Portal action from a JSON object (`{"action": ...}`).
/// Supported: list_devices, register_device, remove_device, list_app_ids,
/// add_app_id, delete_app_id, list_app_groups, add_app_group,
/// delete_app_group, list_profiles, create_profile, delete_profile,
/// health_check.
///
/// # Safety
/// `session` must be null or a pointer from `si_cert_signin`.
#[no_mangle]
pub unsafe extern "C" fn si_portal_action(
    session: *mut CertSession,
    action_json: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    portal::si_portal_action(session, action_json, out_json, out_error)
}
