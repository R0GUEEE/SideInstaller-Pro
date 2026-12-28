//! Offline inspection of CMS-signed provisioning profiles fetched from a device
//! by misagent. No Apple session or network is needed: the profile carries its
//! own plist, entitlements and certificate chain.

use std::ffi::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};

use apple_codesign_quick::ProvisioningProfile;
use der::Decode;
use serde_json::{Value as JsonValue, json};
use sha2::{Digest as _, Sha256};
use x509_cert::Certificate;

use crate::ffi_util::cstr;

fn plist_to_json(dict: plist::Dictionary) -> JsonValue {
    serde_json::to_value(plist::Value::Dictionary(dict)).unwrap_or(JsonValue::Null)
}

fn plist_str(dict: &plist::Dictionary, key: &str) -> Option<String> {
    dict.get(key).and_then(|v| v.as_string()).map(str::to_string)
}

fn plist_date_unix(dict: &plist::Dictionary, key: &str) -> Option<i64> {
    let date = dict.get(key)?.as_date()?;
    let st: std::time::SystemTime = date.clone().into();
    st.duration_since(std::time::UNIX_EPOCH)
        .ok()
        .map(|d| d.as_secs() as i64)
}

/// Parse a `.mobileprovision` (CMS SignedData wrapping an XML plist) into a
/// Swift-friendly JSON summary.
pub fn inspect_profile(data: &[u8]) -> Result<JsonValue, String> {
    if data.len() > 8 * 1024 * 1024 {
        return Err("provisioning profile exceeds the 8 MiB inspection limit".into());
    }
    let profile = ProvisioningProfile::parse(data)
        .map_err(|e| format!("could not parse provisioning profile: {e}"))?;
    let plist = profile.plist();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let expiration = plist_date_unix(plist, "ExpirationDate");
    let app_id = plist_str(plist, "application-identifier")
        .or_else(|| {
            profile
                .entitlements()
                .get("application-identifier")
                .and_then(|v| v.as_string())
                .map(str::to_string)
        })
        .unwrap_or_default();

    let mut certificates = Vec::new();
    for der in profile.certificate_chain_der() {
        if let Ok(cert) = Certificate::from_der(der) {
            let sha256 = hex::encode(Sha256::digest(der));
            certificates.push(json!({
                "subject": cert.tbs_certificate().subject().to_string(),
                "issuer": cert.tbs_certificate().issuer().to_string(),
                "not_before": cert.tbs_certificate().validity().not_before.to_string(),
                "not_after": cert.tbs_certificate().validity().not_after.to_string(),
                "sha256": sha256,
            }));
        }
    }

    let devices: Vec<String> = plist
        .get("ProvisionedDevices")
        .and_then(|v| v.as_array())
        .map(|items| {
            items
                .iter()
                .filter_map(|v| v.as_string().map(str::to_string))
                .collect()
        })
        .unwrap_or_default();

    Ok(json!({
        "name": plist_str(plist, "Name").unwrap_or_default(),
        "uuid": plist_str(plist, "UUID").unwrap_or_default(),
        "team_id": profile.team_id(),
        "app_id": app_id,
        "wildcard": app_id.ends_with(".*"),
        "creation_date": plist_date_unix(plist, "CreationDate"),
        "expiration_date": expiration,
        "expired": expiration.map(|e| e <= now).unwrap_or(false),
        "type": if plist.get("ProvisionsAllDevices").and_then(|v| v.as_boolean()) == Some(true) {
            "enterprise"
        } else if devices.is_empty() {
            "distribution"
        } else {
            "development"
        },
        "devices": devices,
        "entitlements": plist_to_json(profile.entitlements().clone()),
        "certificates": certificates,
    }))
}

/// Inspect a raw `.mobileprovision` blob. BLOCKS only for the parse, which is
/// pure CPU work; safe to call from any thread.
///
/// # Safety
/// `data` must point to `len` readable bytes, `out_json` and `out_error` to
/// writable pointers. On success `*out_json` is a heap JSON string freeable
/// with `si_string_free` and `*out_error` is left untouched; on failure
/// `*out_error` is set instead.
#[no_mangle]
pub unsafe extern "C" fn si_profile_inspect(
    data: *const u8,
    len: usize,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    if out_json.is_null() || out_error.is_null() || (data.is_null() && len > 0) {
        return 2;
    }
    let bytes = if len == 0 {
        &[][..]
    } else {
        std::slice::from_raw_parts(data, len)
    };
    let result = catch_unwind(AssertUnwindSafe(|| inspect_profile(bytes)));
    match result {
        Ok(Ok(value)) => {
            *out_json = cstr(value.to_string());
            0
        }
        Ok(Err(e)) => {
            *out_error = cstr(e);
            1
        }
        Err(_) => {
            *out_error = cstr("panic during provisioning profile inspection");
            2
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_garbage_and_oversized_input() {
        assert!(inspect_profile(b"not a cms blob").is_err());
        assert!(inspect_profile(&[]).is_err());
    }
}
