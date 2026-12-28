//! Developer Portal management and certificate diagnostics on an existing
//! `CertSession`, mirroring SideStore's DeveloperServices and certificate
//! inspector views.

use std::ffi::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::time::{SystemTime, UNIX_EPOCH};

use der::{Decode, Encode};
use isideload::{
    dev::{
        app_groups::AppGroupsApi,
        app_ids::AppIdsApi,
        certificates::CertificatesApi,
        device_type::{DeveloperDeviceType, dev_url},
        devices::DevicesApi,
        developer_session::DeveloperSession,
        teams::DeveloperTeam,
    },
    sideload::cert_identity::APPLE_WWDR_G3_CERTIFICATE_DER,
};
use plist::{Dictionary, Value as PlistValue};
use serde_json::{Value as JsonValue, json};
use sha1::{Digest as _, Sha1};
use sha2::Sha256;
use x509_cert::{
    Certificate,
    ext::pkix::{AccessDescription, AuthorityInfoAccessSyntax, name::GeneralName},
};

use crate::certs::CertSession;
use crate::error_text::report_text;
use crate::ffi_util::{cstr, opt_str, req_str};

fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn date_unix_secs(d: plist::Date) -> i64 {
    let st: SystemTime = d.into();
    st.duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

async fn find_cert(
    dev: &mut DeveloperSession,
    team: &DeveloperTeam,
    serial: &str,
) -> Result<(isideload::dev::certificates::DevelopmentCertificate, Certificate), String> {
    let certs = dev
        .list_ios_certs(team)
        .await
        .map_err(|e| format!("list certificates: {}", report_text(&e)))?;
    let cert = if serial.is_empty() {
        certs
            .iter()
            .find(|c| c.cert_content.is_some())
            .ok_or_else(|| "no iOS development certificate on this team".to_string())?
    } else {
        certs
            .iter()
            .find(|c| c.serial_number.as_deref() == Some(serial))
            .ok_or_else(|| format!("certificate with serial {serial} not found on this team"))?
    };
    let der = cert
        .cert_content
        .as_ref()
        .ok_or_else(|| "Apple returned no certificate bytes".to_string())?;
    let parsed = Certificate::from_der(der.as_ref())
        .map_err(|e| format!("parse certificate: {e}"))?;
    Ok((cert.clone(), parsed))
}

fn ocsp_url(cert: &Certificate) -> Option<String> {
    let aia = cert
        .tbs_certificate()
        .get_extension::<AuthorityInfoAccessSyntax>()
        .ok()
        .flatten()?
        .1;
    for desc in aia.0 {
        let AccessDescription {
            access_method,
            access_location,
        } = desc;
        if access_method.to_string() == "1.3.6.1.5.5.7.48.1" {
            if let GeneralName::UniformResourceIdentifier(uri) = access_location {
                return Some(uri.to_string());
            }
        }
    }
    None
}

/// DER TLV encode/decode helpers for OCSP (RFC 6960), avoiding a full ASN.1
/// OCSP crate dependency.
fn tlv(tag: u8, content: &[u8]) -> Vec<u8> {
    let mut out = vec![tag];
    let len = content.len();
    if len < 128 {
        out.push(len as u8);
    } else {
        let bytes = len.to_be_bytes();
        let first = bytes.iter().position(|b| *b != 0).unwrap_or(7);
        let size = &bytes[first..];
        out.push(0x80 | size.len() as u8);
        out.extend_from_slice(size);
    }
    out.extend_from_slice(content);
    out
}

fn children(content: &[u8]) -> Vec<(u8, &[u8])> {
    let mut out = Vec::new();
    let mut rest = content;
    while let Some((tag, body, tail)) = read_tlv(rest) {
        out.push((tag, body));
        rest = tail;
    }
    out
}

fn read_tlv(data: &[u8]) -> Option<(u8, &[u8], &[u8])> {
    if data.len() < 2 {
        return None;
    }
    let tag = data[0];
    let first = data[1];
    let (header, len) = if first < 0x80 {
        (2, first as usize)
    } else {
        let count = (first & 0x7f) as usize;
        if count == 0 || count > 4 || data.len() < 2 + count {
            return None;
        }
        let mut len = 0usize;
        for byte in &data[2..2 + count] {
            len = (len << 8) | *byte as usize;
        }
        (2 + count, len)
    };
    let end = header.checked_add(len)?;
    if end > data.len() {
        return None;
    }
    Some((tag, &data[header..end], &data[end..]))
}

/// Minimal OCSP request for one certificate, hashed with SHA-1 as Apple's
/// responder expects.
fn ocsp_request(cert: &Certificate, issuer: &Certificate) -> Result<Vec<u8>, String> {
    let issuer_name_der = cert
        .tbs_certificate()
        .issuer()
        .to_der()
        .map_err(|e| format!("encode issuer name: {e}"))?;
    let issuer_key_der = issuer
        .tbs_certificate()
        .subject_public_key_info()
        .subject_public_key
        .raw_bytes();
    let serial_der = cert
        .tbs_certificate()
        .serial_number()
        .to_der()
        .map_err(|e| format!("encode serial: {e}"))?;
    let cert_id = tlv(
        0x30,
        &[
            // AlgorithmIdentifier { sha1 (1.3.14.3.2.26), NULL }
            hex::decode("300906052b0e03021a0500").expect("valid DER"),
            tlv(0x04, &Sha1::digest(&issuer_name_der)),
            tlv(0x04, &Sha1::digest(issuer_key_der)),
            serial_der,
        ]
        .concat(),
    );
    let request = tlv(0x30, &cert_id);
    let request_list = tlv(0x30, &request);
    let tbs = tlv(0x30, &request_list);
    Ok(tlv(0x30, &tbs))
}

/// Extract `certStatus` from a DER OCSP response: "good", "revoked" or
/// "unknown", plus the numeric OCSP `responseStatus`.
fn ocsp_status(der: &[u8]) -> Result<(u8, Option<String>), String> {
    let (tag, body, _) = read_tlv(der).ok_or("truncated OCSP response")?;
    if tag != 0x30 {
        return Err("OCSP response is not a SEQUENCE".into());
    }
    let parts = children(body);
    let response_status = parts
        .iter()
        .find(|(t, _)| *t == 0x0a)
        .and_then(|(_, b)| b.first().copied())
        .ok_or("OCSP response has no status")?;
    if response_status != 0 || parts.len() < 2 {
        return Ok((response_status, None));
    }
    let bytes = parts
        .iter()
        .find(|(t, _)| *t == 0xa0)
        // RFC 6960: responseBytes [0] EXPLICIT ResponseBytes ::= SEQUENCE {
        //   responseType OBJECT IDENTIFIER, response OCTET STRING }
        .and_then(|(_, b)| children(b).into_iter().find(|(t, _)| *t == 0x30))
        .and_then(|(_, b)| children(b).into_iter().find(|(t, _)| *t == 0x04))
        .map(|(_, b)| b)
        .ok_or("successful OCSP response has no responseBytes")?;
    let (tag, basic, _) = read_tlv(bytes).ok_or("truncated BasicOCSPResponse")?;
    if tag != 0x30 {
        return Err("BasicOCSPResponse is not a SEQUENCE".into());
    }
    let (tag, response_data) = children(basic)
        .into_iter()
        .next()
        .ok_or("empty BasicOCSPResponse")?;
    if tag != 0x30 {
        return Err("ResponseData is not a SEQUENCE".into());
    }
    let data_parts = children(response_data);
    // ResponseData: version [0] OPTIONAL, responderID, producedAt, responses.
    let responses = data_parts
        .iter()
        .find(|(t, _)| *t == 0x30)
        .map(|(_, b)| *b)
        .ok_or("ResponseData has no responses")?;
    let (tag, single) = children(responses)
        .into_iter()
        .next()
        .ok_or("empty SingleResponse list")?;
    if tag != 0x30 {
        return Err("SingleResponse is not a SEQUENCE".into());
    }
    let status = children(single)
        .into_iter()
        .nth(1)
        .ok_or_else(|| "SingleResponse has no certStatus".to_string())
        .and_then(|(t, _)| match t {
            0x80 => Ok("good"),
            0xa1 => Ok("revoked"),
            0x82 => Ok("unknown"),
            other => Err(format!("unexpected OCSP certStatus tag 0x{other:02x}")),
        })?;
    Ok((0, Some(status.to_string())))
}

/// Inspect a development certificate's X.509 details and fingerprints.
/// `serial` empty picks the first certificate on the team with bytes.
#[no_mangle]
pub unsafe extern "C" fn si_cert_inspect(
    session: *mut CertSession,
    serial: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    if session.is_null() || out_json.is_null() || out_error.is_null() {
        return 2;
    }
    let session = &mut *session;
    let serial = opt_str(serial, "");
    let result = catch_unwind(AssertUnwindSafe(|| {
        session.rt.block_on(async {
            let (portal, cert) = find_cert(&mut session.dev, &session.team, &serial).await?;
            let der = portal
                .cert_content
                .as_ref()
                .ok_or_else(|| "Apple returned no certificate bytes".to_string())?;
            let tbs = cert.tbs_certificate();
            Ok::<_, String>(json!({
                "name": portal.name.unwrap_or_default(),
                "serial_number": portal.serial_number.unwrap_or_default(),
                "machine_name": portal.machine_name.unwrap_or_default(),
                "certificate_id": portal.certificate_id.unwrap_or_default(),
                "status": portal.status.unwrap_or_default(),
                "expiration": portal.expiration_date.map(|d| d.to_xml_format()).unwrap_or_default(),
                "subject": tbs.subject().to_string(),
                "issuer": tbs.issuer().to_string(),
                "signature_algorithm": tbs.signature().oid.to_string(),
                "public_key_algorithm": tbs.subject_public_key_info().algorithm.oid.to_string(),
                "public_key_bits": tbs.subject_public_key_info().subject_public_key.raw_bytes().len() * 8,
                "not_before": tbs.validity().not_before.to_unix_duration().as_secs(),
                "not_after": tbs.validity().not_after.to_unix_duration().as_secs(),
                "sha1_fingerprint": hex::encode(Sha1::digest(der.as_ref())),
                "sha256_fingerprint": hex::encode(Sha256::digest(der.as_ref())),
                "ocsp_url": ocsp_url(&cert),
                "checked_at": unix_now(),
            }))
        })
    }));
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
            *out_error = cstr("panic while inspecting certificate");
            2
        }
    }
}

/// Live OCSP revocation check for a development certificate, using the
/// responder from its Authority Information Access extension.
#[no_mangle]
pub unsafe extern "C" fn si_cert_ocsp_check(
    session: *mut CertSession,
    serial: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    if session.is_null() || out_json.is_null() || out_error.is_null() {
        return 2;
    }
    let session = &mut *session;
    let serial = opt_str(serial, "");
    let result = catch_unwind(AssertUnwindSafe(|| {
        session.rt.block_on(async {
            let (portal, cert) = find_cert(&mut session.dev, &session.team, &serial).await?;
            let url = ocsp_url(&cert)
                .ok_or_else(|| "this certificate has no OCSP responder URL".to_string())?;
            let issuer = Certificate::from_der(APPLE_WWDR_G3_CERTIFICATE_DER)
                .map_err(|e| format!("parse Apple WWDR G3 issuer: {e}"))?;
            let request = ocsp_request(&cert, &issuer)?;
            let client = reqwest::Client::builder()
                .timeout(std::time::Duration::from_secs(15))
                .build()
                .map_err(|e| format!("HTTP client: {e}"))?;
            let response = client
                .post(&url)
                .header("Content-Type", "application/ocsp-request")
                .body(request)
                .send()
                .await
                .map_err(|e| format!("OCSP request failed: {e}"))?;
            let status = response.status();
            let body = response
                .bytes()
                .await
                .map_err(|e| format!("OCSP response read failed: {e}"))?;
            if !status.is_success() {
                return Err(format!("OCSP responder returned HTTP {status}"));
            }
            let (response_status, cert_status) = ocsp_status(&body)?;
            Ok::<_, String>(json!({
                "serial_number": portal.serial_number.unwrap_or_default(),
                "ocsp_url": url,
                "response_status": response_status,
                "cert_status": cert_status,
                "checked_at": unix_now(),
            }))
        })
    }));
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
            *out_error = cstr("panic during OCSP check");
            2
        }
    }
}

fn plist_dict(args: &JsonValue) -> Dictionary {
    let mut dict = Dictionary::new();
    if let Some(map) = args.as_object() {
        for (key, value) in map {
            if key != "action" && !value.is_null() {
                dict.insert(key.clone(), crate::account::json_to_plist(value.clone()));
            }
        }
    }
    dict
}

fn with_team(args: &JsonValue, team: &DeveloperTeam) -> Dictionary {
    let mut body = plist_dict(args);
    body.insert("teamId".to_string(), PlistValue::String(team.team_id.clone()));
    body
}

fn plist_to_json(dict: Dictionary) -> Result<JsonValue, String> {
    serde_json::to_value(PlistValue::Dictionary(dict)).map_err(|e| e.to_string())
}

async fn run_action(
    dev: &mut DeveloperSession,
    team: &DeveloperTeam,
    args: &JsonValue,
) -> Result<JsonValue, String> {
    let action = args
        .get("action")
        .and_then(|v| v.as_str())
        .ok_or("missing action")?;
    let map_err = |e: rootcause::Report| format!("{}", report_text(&e));
    let ios = DeveloperDeviceType::Ios;
    match action {
        "list_devices" => Ok(serde_json::to_value(
            dev.list_devices(team, None).await.map_err(map_err)?,
        )
        .map_err(|e| e.to_string())?),
        "register_device" => {
            let name = args.get("name").and_then(|v| v.as_str()).unwrap_or("iPhone");
            let udid = args
                .get("udid")
                .and_then(|v| v.as_str())
                .ok_or("register_device needs a udid")?;
            Ok(serde_json::to_value(
                dev.add_device(team, name, udid, None).await.map_err(map_err)?,
            )
            .map_err(|e| e.to_string())?)
        }
        "remove_device" => {
            dev.send_dev_request_no_response(&dev_url("removeDevice", ios), with_team(args, team))
                .await
                .map_err(map_err)?;
            Ok(json!({ "removed": true }))
        }
        "list_app_ids" => Ok(serde_json::to_value(
            dev.list_app_ids(team, None).await.map_err(map_err)?,
        )
        .map_err(|e| e.to_string())?),
        "add_app_id" => {
            let name = args
                .get("name")
                .and_then(|v| v.as_str())
                .ok_or("add_app_id needs a name")?;
            let identifier = args
                .get("identifier")
                .and_then(|v| v.as_str())
                .ok_or("add_app_id needs an identifier")?;
            Ok(serde_json::to_value(
                dev.add_app_id(team, name, identifier, None)
                    .await
                    .map_err(map_err)?,
            )
            .map_err(|e| e.to_string())?)
        }
        "delete_app_id" => {
            let id = args
                .get("appIdId")
                .and_then(|v| v.as_str())
                .ok_or("delete_app_id needs appIdId")?;
            dev.delete_app_id(team, id, None).await.map_err(map_err)?;
            Ok(json!({ "deleted": true }))
        }
        "list_app_groups" => Ok(serde_json::to_value(
            dev.list_app_groups(team, None).await.map_err(map_err)?,
        )
        .map_err(|e| e.to_string())?),
        "add_app_group" => {
            let name = args
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or("App Group");
            let identifier = args
                .get("identifier")
                .and_then(|v| v.as_str())
                .ok_or("add_app_group needs an identifier")?;
            Ok(serde_json::to_value(
                dev.add_app_group(team, name, identifier, None)
                    .await
                    .map_err(map_err)?,
            )
            .map_err(|e| e.to_string())?)
        }
        "delete_app_group" => {
            dev.send_dev_request_no_response(
                &dev_url("deleteApplicationGroup", ios),
                with_team(args, team),
            )
            .await
            .map_err(map_err)?;
            Ok(json!({ "deleted": true }))
        }
        "list_profiles" => {
            let dict = dev
                .send_dev_request_no_response(
                    &dev_url("listProvisioningProfiles", ios),
                    with_team(args, team),
                )
                .await
                .map_err(map_err)?;
            plist_to_json(dict)
        }
        "create_profile" => {
            let app_id = args
                .get("appIdId")
                .and_then(|v| v.as_str())
                .ok_or("create_profile needs an appIdId")?;
            let apps = dev.list_app_ids(team, None).await.map_err(map_err)?;
            if !apps.app_ids.iter().any(|a| a.app_id_id.as_str() == app_id) {
                return Err(format!("App ID {app_id} is not registered on this team"));
            }
            let mut body = with_team(args, team);
            if !body.contains_key("provisioningProfileName") {
                body.insert(
                    "provisioningProfileName".to_string(),
                    PlistValue::String("SideInstaller".into()),
                );
            }
            if !body.contains_key("distributionType") {
                body.insert(
                    "distributionType".to_string(),
                    PlistValue::String("limited".into()),
                );
            }
            if !body.contains_key("certificateIds") {
                let certs = dev.list_ios_certs(team).await.map_err(map_err)?;
                let ids: Vec<PlistValue> = certs
                    .iter()
                    .filter_map(|c| c.certificate_id.as_deref())
                    .map(|id| PlistValue::String(id.to_string()))
                    .collect();
                if ids.is_empty() {
                    return Err("no development certificates on this team".into());
                }
                body.insert("certificateIds".to_string(), PlistValue::Array(ids));
            }
            if !body.contains_key("deviceIds") {
                let devices = dev.list_devices(team, ios.clone()).await.map_err(map_err)?;
                let ids: Vec<PlistValue> = devices
                    .iter()
                    .filter_map(|d| d.device_id.as_deref())
                    .map(|id| PlistValue::String(id.to_string()))
                    .collect();
                if ids.is_empty() {
                    return Err("no registered devices; register a device first".into());
                }
                body.insert("deviceIds".to_string(), PlistValue::Array(ids));
            }
            let dict = dev
                .send_dev_request_no_response(
                    &dev_url("createProvisioningProfile", ios),
                    body,
                )
                .await
                .map_err(map_err)?;
            plist_to_json(dict)
        }
        "delete_profile" => {
            dev.send_dev_request_no_response(
                &dev_url("deleteProvisioningProfile", ios),
                with_team(args, team),
            )
            .await
            .map_err(map_err)?;
            Ok(json!({ "deleted": true }))
        }
        "health_check" => health_check(dev, team).await,
        other => Err(format!("unknown portal action: {other}")),
    }
}

/// Read-only survey of the developer account, collecting problems instead of
/// failing on the first one.
async fn health_check(dev: &mut DeveloperSession, team: &DeveloperTeam) -> Result<JsonValue, String> {
    let mut problems: Vec<String> = Vec::new();
    let mut report = json!({
        "checked_at": unix_now(),
        "team": { "team_id": team.team_id, "name": team.name },
        "problems": problems,
    });

    match dev.list_ios_certs(team).await {
        Ok(certs) => {
            let count = certs.len();
            let now = unix_now() as i64;
            let expiring = certs
                .iter()
                .filter(|c| {
                    c.expiration_date
                        .map(|d| {
                            let left = date_unix_secs(d) - now;
                            left > 0 && left < 7 * 86_400
                        })
                        .unwrap_or(false)
                })
                .count();
            let expired = certs
                .iter()
                .filter(|c| c.expiration_date.map(|d| date_unix_secs(d) <= now).unwrap_or(false))
                .count();
            if expired > 0 {
                problems.push(format!("{expired} development certificate(s) have expired"));
            }
            if expiring > 0 {
                problems.push(format!("{expiring} development certificate(s) expire within 7 days"));
            }
            report["certificates"] = json!({
                "count": count, "expiring_soon": expiring, "expired": expired,
            });
        }
        Err(e) => problems.push(format!("could not list certificates: {}", report_text(&e))),
    }

    match dev.list_devices(team, None).await {
        Ok(devices) => {
            if devices.is_empty() {
                problems.push("no registered devices; profiles cannot be issued".into());
            }
            report["devices"] = json!({ "count": devices.len() });
        }
        Err(e) => problems.push(format!("could not list devices: {}", report_text(&e))),
    }

    match dev.list_app_ids(team, None).await {
        Ok(ids) => {
            if let Some(available) = ids.available_quantity {
                if available <= 2 {
                    problems.push(format!("only {available} App ID(s) left this week"));
                }
            }
            report["app_ids"] = json!({
                "count": ids.app_ids.len(),
                "available": ids.available_quantity,
                "max": ids.max_quantity,
            });
        }
        Err(e) => problems.push(format!("could not list App IDs: {}", report_text(&e))),
    }

    match dev.list_app_groups(team, None).await {
        Ok(groups) => {
            report["app_groups"] = json!({ "count": groups.len() });
        }
        Err(e) => problems.push(format!("could not list App Groups: {}", report_text(&e))),
    }

    match dev
        .send_dev_request_no_response(
            &dev_url("listProvisioningProfiles", DeveloperDeviceType::Ios),
            with_team(&json!({}), team),
        )
        .await
    {
        Ok(dict) => {
            if let Ok(parsed) = plist_to_json(dict.clone()) {
                if let Some(profiles) = parsed
                    .get("provisioningProfileList")
                    .or_else(|| parsed.get("profiles"))
                    .or_else(|| parsed.get("provisioningProfiles"))
                    .and_then(|v| v.as_array())
                {
                    report["profiles"] = json!({ "count": profiles.len() });
                } else {
                    report["profiles"] = json!({ "count": 0 });
                }
            } else {
                report["profiles"] = json!({ "count": 0 });
            }
        }
        Err(e) => problems.push(format!("could not list profiles: {}", report_text(&e))),
    }

    report["problems"] = json!(problems);
    Ok(report)
}

/// Dispatch a Developer Portal action by name. `action_json` is a JSON object
/// with `"action"` plus any arguments; the reply is a JSON value.
#[no_mangle]
pub unsafe extern "C" fn si_portal_action(
    session: *mut CertSession,
    action_json: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    if session.is_null() || out_json.is_null() || out_error.is_null() {
        return 2;
    }
    let session = &mut *session;
    let text = match req_str(action_json) {
        Some(text) => text,
        None => {
            *out_error = cstr("missing portal action");
            return 1;
        }
    };
    let args: JsonValue = match serde_json::from_str(&text) {
        Ok(args) => args,
        Err(e) => {
            *out_error = cstr(format!("invalid portal action: {e}"));
            return 1;
        }
    };
    let result = catch_unwind(AssertUnwindSafe(|| {
        session
            .rt
            .block_on(async { run_action(&mut session.dev, &session.team, &args).await })
    }));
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
            *out_error = cstr("panic during portal action");
            2
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn der_tlv_round_trips_short_and_long_lengths() {
        for len in [0, 1, 127, 128, 300] {
            let body = vec![0x42u8; len];
            let encoded = tlv(0x30, &body);
            let (tag, content, rest) = read_tlv(&encoded).unwrap();
            assert_eq!(tag, 0x30);
            assert_eq!(content, body);
            assert!(rest.is_empty());
        }
        assert!(read_tlv(&[0x30]).is_none());
        assert!(read_tlv(&[0x30, 0x82, 0xff]).is_none());
    }

    fn ocsp_response(status: u8, cert_status_tag: u8) -> Vec<u8> {
        let single = tlv(0x30, &[tlv(0x30, &[]), tlv(cert_status_tag, &[])].concat());
        let responses = tlv(0x30, &single);
        let response_data = tlv(
            0x30,
            &[tlv(0x18, &[0x17]), responses].concat(),
        );
        let basic = tlv(0x30, &[response_data, tlv(0x30, &[]), tlv(0x04, &[1])].concat());
        // RFC 6960: responseBytes is an EXPLICIT [0] SEQUENCE, not an
        // IMPLICIT OCTET STRING.
        let response_bytes = tlv(
            0x30,
            &[
                tlv(0x06, &[0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x30, 0x01, 0x01]),
                tlv(0x04, &basic),
            ]
            .concat(),
        );
        tlv(
            0x30,
            &[tlv(0x0a, &[status]), tlv(0xa0, &response_bytes)].concat(),
        )
    }

    #[test]
    fn ocsp_status_reads_good_revoked_and_unknown() {
        assert_eq!(ocsp_status(&ocsp_response(0, 0x80)).unwrap(), (0, Some("good".into())));
        assert_eq!(
            ocsp_status(&ocsp_response(0, 0xa1)).unwrap(),
            (0, Some("revoked".into()))
        );
        assert_eq!(
            ocsp_status(&ocsp_response(0, 0x82)).unwrap(),
            (0, Some("unknown".into()))
        );
        assert_eq!(ocsp_status(&ocsp_response(3, 0x80)).unwrap(), (3, None));
    }

    #[test]
    fn ocsp_status_rejects_implicit_response_bytes() {
        let implicit = tlv(
            0x30,
            &[tlv(0x0a, &[0]), tlv(0xa0, &tlv(0x04, &[1]))].concat(),
        );
        assert!(ocsp_status(&implicit).is_err());
    }
}
