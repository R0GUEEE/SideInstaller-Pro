pub mod remote_v3;

use crate::auth::grandslam::GrandSlam;
use plist::Dictionary;
use plist_macro::plist;
use reqwest::header::HeaderMap;
use rootcause::prelude::*;
use serde::Deserialize;
use std::{collections::HashMap, sync::Arc, time::SystemTime};
use tokio::sync::RwLock;
use tracing::warn;

#[derive(Deserialize, Debug, Clone)]
pub struct AnisetteClientInfo {
    pub client_info: String,
    pub user_agent: String,
}

/// Apple's GSA edge rejects `<macOS;` in `X-Mme-Client-Info` with HTTP 503
/// before looking at credentials or anisette data (2026-12-26). SideStore's
/// client info uses `<Mac OS X;` for the same Mac, which gets past the edge.
pub fn normalize_client_info(client_info: &str) -> String {
    client_info.replace("<macOS;", "<Mac OS X;")
}

/// A non-zero `X-Apple-I-SRL-NO` is required by GrandSlam's Xcode client;
/// anisette servers and stored identities report `"0"` when none was set.
///
/// Apple rejects sign-ins that send `C02000000000` with `-20970` ("Your account
/// information was entered incorrectly") before it looks at the credentials,
/// since about 2027-01-01 (FrizzleM/siboot#43, SideStore#1895). `C02000010000`
/// is the replacement iLoader 2.4.9 and siboot 2.6.2 use.
pub const FALLBACK_SERIAL_NUMBER: &str = "C02000010000";

/// Serial numbers Apple has started refusing at GrandSlam `init`. Identities
/// provisioned with one of these are replaced before a sign-in.
pub const RETIRED_SERIAL_NUMBERS: [&str; 1] = ["C02000000000"];

pub fn resolved_serial_number(serial: &str) -> String {
    let trimmed = serial.trim();
    if trimmed.is_empty() || trimmed == "0" {
        FALLBACK_SERIAL_NUMBER.to_string()
    } else {
        trimmed.to_string()
    }
}

#[derive(Debug, Clone)]
pub struct AnisetteData {
    machine_id: String,
    one_time_password: String,
    pub routing_info: String,
    _device_description: String,
    device_unique_identifier: String,
    _local_user_id: String,
    serial_number: String,
    generated_at: SystemTime,
}

// Some headers don't seem to be required. I guess not including them is technically more efficient soooo
impl AnisetteData {
    pub fn get_headers(&self) -> HashMap<String, String> {
        //let dt: DateTime<Utc> = Utc::now().round_subsecs(0);

        HashMap::from_iter([
            // (
            //     "X-Apple-I-Client-Time".to_string(),
            //     dt.format("%+").to_string().replace("+00:00", "Z"),
            // ),
            // ("X-Apple-I-SRL-NO".to_string(), serial),
            // ("X-Apple-I-TimeZone".to_string(), "UTC".to_string()),
            // ("X-Apple-Locale".to_string(), "en_US".to_string()),
            // ("X-Apple-I-MD-RINFO".to_string(), self.routing_info.clone()),
            // ("X-Apple-I-MD-LU".to_string(), self.local_user_id.clone()),
            (
                "X-Mme-Device-Id".to_string(),
                self.device_unique_identifier.clone(),
            ),
            ("X-Apple-I-MD".to_string(), self.one_time_password.clone()),
            ("X-Apple-I-MD-M".to_string(), self.machine_id.clone()),
            (
                "X-Apple-I-SRL-NO".to_string(),
                resolved_serial_number(&self.serial_number),
            ),
            // (
            //     "X-Mme-Client-Info".to_string(),
            //     normalize_client_info(&self.device_description),
            // ),
        ])
    }

    pub fn get_header_map(&self) -> Result<HeaderMap, Report> {
        let headers_map = self.get_headers();
        let mut header_map = HeaderMap::new();

        for (key, value) in headers_map {
            header_map.insert(
                reqwest::header::HeaderName::from_bytes(key.as_bytes())?,
                reqwest::header::HeaderValue::from_str(&value)?,
            );
        }

        Ok(header_map)
    }

    pub fn get_client_provided_data(&self) -> Dictionary {
        let headers = self.get_headers();

        let mut cpd = plist!(dict {
            "bootstrap": "true",
            "icscrec": "true",
            "loc": "en_US",
            "pbe": "false",
            "prkgen": "true",
            "svct": "iCloud",
            "capp": "Xcode"
        });

        for (key, value) in headers {
            cpd.insert(key.to_string(), plist::Value::String(value));
        }

        cpd
    }

    /// Placeholder values, for tests that send requests to a local server.
    #[cfg(test)]
    pub(crate) fn for_tests() -> Self {
        AnisetteData {
            machine_id: "machine-id".into(),
            one_time_password: "otp".into(),
            routing_info: "17106176".into(),
            _device_description: "<test>".into(),
            device_unique_identifier: "device-id".into(),
            _local_user_id: "local-user".into(),
            serial_number: FALLBACK_SERIAL_NUMBER.into(),
            generated_at: SystemTime::now(),
        }
    }

    pub fn needs_refresh(&self) -> bool {
        let elapsed = self.generated_at.elapsed();
        match elapsed {
            Ok(elapsed) => elapsed.as_secs() > 60,
            Err(_) => {
                warn!("Unable to determine anisette data age, treating as expired");
                true
            }
        }
    }
}

#[async_trait::async_trait]
pub trait AnisetteProvider {
    /// Fails with `SideloadError::AnisetteNotProvisioned` when the server says
    /// the identity in use isn't provisioned with it (ADI error -45061).
    async fn get_anisette_data(&self) -> Result<AnisetteData, Report>;

    /// Anisette data made after applying the resync data (`sim`, base64)
    /// GrandSlam sent with an hsc 434.
    async fn resync(&self, _sim: &str) -> Result<AnisetteData, Report> {
        Err(report!("This anisette provider can't resync"))
    }

    async fn get_client_info(&self) -> Result<AnisetteClientInfo, Report>;

    /// Whether the server makes its anisette data with Apple's Android ADI
    /// library (`remote_v3::android_adi`), once its client info has been
    /// asked for.
    fn runs_android_adi(&self) -> bool {
        false
    }

    /// From now on, only picks an identity provisioned as the client it
    /// reports when that is a current Mac (`remote_v3`'s `Slots::fits`). For a
    /// full sign-in; a saved token stays with the identity it was issued to.
    fn require_current_mac_identity(&mut self) {}

    /// Forget the identity in use after Apple rejected its `adi.pb` as stale
    /// or foreign (ADI -45061/-45062/-45001), so the next `provision` makes a
    /// fresh one instead of replaying the same blob.
    fn clear_stale_identity(&mut self) {}

    /// Picks the identity to use, provisioning one if needed. `rejected` says
    /// the server has just refused the identity in use as not provisioned.
    async fn provision(&mut self, gs: Arc<GrandSlam>, rejected: bool) -> Result<(), Report>;

    fn needs_provisioning(&self) -> Result<bool, Report>;
}

/// True if `report` is, or was caused by, `SideloadError::AnisetteNotProvisioned`.
pub fn is_not_provisioned(report: &Report) -> bool {
    report.iter_reports().any(|cause| {
        matches!(
            cause.downcast_current_context::<crate::SideloadError>(),
            Some(crate::SideloadError::AnisetteNotProvisioned)
        )
    })
}

#[derive(Clone)]
pub struct AnisetteDataGenerator {
    provider: Arc<RwLock<dyn AnisetteProvider + Send + Sync>>,
    data: Option<Arc<AnisetteData>>,
}

impl AnisetteDataGenerator {
    pub fn new(provider: Arc<RwLock<dyn AnisetteProvider + Send + Sync>>) -> Self {
        AnisetteDataGenerator {
            provider,
            data: None,
        }
    }

    pub async fn get_anisette_data(
        &mut self,
        gs: Arc<GrandSlam>,
    ) -> Result<Arc<AnisetteData>, Report> {
        if let Some(data) = &self.data
            && !data.needs_refresh()
        {
            return Ok(data.clone());
        }

        // An identity the server refuses as not provisioned (one made on
        // another ADI library, or one the server lost) gets one more pick.
        let mut rejected = false;
        for _ in 0..2 {
            // trying to avoid locking as write unless necessary to promote concurrency
            let provider = self.provider.read().await;
            if rejected || provider.needs_provisioning()? {
                drop(provider);
                let mut provider_write = self.provider.write().await;
                provider_write.provision(gs.clone(), rejected).await?;
            }

            let provider = self.provider.read().await;
            match provider.get_anisette_data().await {
                Ok(data) => {
                    let arc_data = Arc::new(data);
                    self.data = Some(arc_data.clone());
                    return Ok(arc_data);
                }
                Err(e) if !rejected && is_not_provisioned(&e) => {
                    warn!("The anisette server says this identity isn't provisioned with it");
                    rejected = true;
                }
                Err(e) => return Err(e),
            }
        }
        unreachable!("the second pass returns")
    }

    /// Resyncs with `sim` (see `AnisetteProvider::resync`) and replaces the
    /// cached data with what comes back.
    pub async fn resync(&mut self, sim: &str) -> Result<Arc<AnisetteData>, Report> {
        let provider = self.provider.read().await;
        let data = Arc::new(provider.resync(sim).await?);
        self.data = Some(data.clone());
        Ok(data)
    }

    pub async fn get_client_info(&self) -> Result<AnisetteClientInfo, Report> {
        let provider = self.provider.read().await;
        provider.get_client_info().await
    }

    /// See `AnisetteProvider::runs_android_adi`.
    pub async fn runs_android_adi(&self) -> bool {
        self.provider.read().await.runs_android_adi()
    }

    /// See `AnisetteProvider::require_current_mac_identity`. Drops this
    /// generator's cached data, which may come from an identity that no longer
    /// fits.
    pub async fn require_current_mac_identity(&mut self) {
        self.provider.write().await.require_current_mac_identity();
        self.data = None;
    }

    /// See `AnisetteProvider::clear_stale_identity`.
    pub async fn clear_stale_identity(&mut self) {
        self.provider.write().await.clear_stale_identity();
        self.data = None;
    }
}
