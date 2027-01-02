//! Enables developer-portal capabilities ("entitlements") on an App ID.
//!
//! Capabilities like Increased Memory Limit must be enabled on the App ID by
//! Apple; newly issued provisioning profiles then include them. This is a
//! developer-portal call only (no device), and the app must be signed and
//! installed again to pick up the change.
//!
//! Uses the developerservices2 JSON:API endpoint that Xcode uses (as do
//! GetMoreRam and `isideload::dev::app_ids::add_increased_memory_limit`).
//! Unlike isideload's version, the capability ID is a parameter and the body is
//! built with serde_json, so names containing quotes are escaped correctly.
//!
//! Capability IDs aren't validated here: Apple decides what a team may enable,
//! and `CAPABILITY_FEATURES` below is the only feature-key ↔ capabilityType
//! table (App ID listing reports the mapped ids to Swift). A PATCH replaces the
//! App ID's whole capability set, so the App ID's currently enabled capabilities
//! are read from the bundleIdCapabilities collection, merged with the requested
//! ones and sent in one request. When that read fails, the plist `features` map
//! is used as a fallback. Per-capability results keep the same shape for Swift.

use std::ffi::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};

use isideload::dev::{
    app_ids::AppIdsApi, developer_session::DeveloperSession, device_type::DeveloperDeviceType,
};
use serde::Serialize;

use crate::certs::CertSession;
use crate::error_text::{error_text, report_text};
use crate::ffi_util::{cstr, opt_str};

/// The content type this route speaks, for both request and response.
const JSON_API: &str = "application/vnd.api+json";

/// One App ID, flattened for Swift.
#[derive(Serialize)]
struct AppIdInfo {
    /// Apple's opaque id — what the capability call addresses.
    app_id_id: String,
    /// The reverse-DNS bundle identifier.
    identifier: String,
    name: String,
    /// Feature keys Apple reports as enabled (true) on this App ID.
    enabled_features: Vec<String>,
    /// The matching `capabilityType` ids this app's capability list offers,
    /// mapped from `enabled_features` through `CAPABILITY_FEATURES`.
    enabled_capabilities: Vec<String>,
    /// RFC3339 expiry Apple reports for the App ID, when it has one.
    expiration_date: Option<String>,
}

/// What Apple said about one capability.
#[derive(Serialize)]
struct CapabilityResult {
    capability: String,
    ok: bool,
    /// Apple's message when `ok` is false, trimmed to something displayable.
    error: String,
}

/// List the team's App IDs as a JSON array of `AppIdInfo`.
///
/// # Safety
/// `session` must be a valid pointer from `cert_signin`; out pointers valid.
pub unsafe fn appid_list(
    session: *mut CertSession,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    if session.is_null() {
        *out_error = cstr("null session");
        return 2;
    }
    let session = &mut *session;

    let result = catch_unwind(AssertUnwindSafe(|| {
        let (rt, dev, team) = (&session.rt, &mut session.dev, &session.team);
        rt.block_on(async {
            let response = dev
                .list_app_ids(team, DeveloperDeviceType::Ios)
                .await
                .map_err(|e| format!("list app IDs failed: {}", report_text(&e)))?;
            tracing::info!("Entitlements: {} App ID(s)", response.app_ids.len());
            let infos: Vec<AppIdInfo> = response
                .app_ids
                .iter()
                .map(|a| {
                    let enabled_features: Vec<String> = a
                        .features
                        .iter()
                        .filter(|(_, v)| feature_enabled(v))
                        .map(|(k, _)| k.clone())
                        .collect();
                    let enabled_capabilities = enabled_features
                        .iter()
                        .filter_map(|key| capability_type_for_feature(key))
                        .map(str::to_string)
                        .collect();
                    AppIdInfo {
                        app_id_id: a.app_id_id.clone(),
                        identifier: a.identifier.clone(),
                        name: a.name.clone(),
                        enabled_features,
                        enabled_capabilities,
                        expiration_date: a.expiration_date.map(|d| d.to_xml_format()),
                    }
                })
                .collect();
            serde_json::to_string(&infos).map_err(|e| format!("serialize app IDs: {e}"))
        })
    }));

    match result {
        Ok(Ok(json)) => {
            *out_json = cstr(json);
            0
        }
        Ok(Err(e)) => {
            *out_error = cstr(e);
            1
        }
        Err(_) => {
            *out_error = cstr("panic while listing App IDs");
            2
        }
    }
}

/// Enable each capability in `capabilities` (comma-separated ids) on the App ID
/// with `app_id_id`, keeping the capabilities already on it. Always reports
/// per-capability results in `*out_json` unless the whole call failed before
/// any request went out.
///
/// # Safety
/// `session` must be a valid pointer from `cert_signin`; the C strings valid;
/// out pointers valid and writable.
pub unsafe fn appid_enable(
    session: *mut CertSession,
    app_id_id: *const c_char,
    capabilities: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    if session.is_null() {
        *out_error = cstr("null session");
        return 2;
    }
    let session = &mut *session;
    let app_id_id = opt_str(app_id_id, "");
    let capabilities = opt_str(capabilities, "");
    if app_id_id.is_empty() {
        *out_error = cstr("empty App ID");
        return 2;
    }
    let wanted: Vec<String> = capabilities
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    if wanted.is_empty() {
        *out_error = cstr("no capabilities requested");
        return 2;
    }

    let result = catch_unwind(AssertUnwindSafe(|| {
        let (rt, dev, team) = (&session.rt, &mut session.dev, &session.team);
        rt.block_on(async {
            // Fetch the App ID fresh: its identifier and name go into the request
            // body, and stale values would rename it.
            let listing = dev
                .list_app_ids(team, DeveloperDeviceType::Ios)
                .await
                .map_err(|e| format!("list app IDs failed: {}", report_text(&e)))?;
            let app = listing
                .app_ids
                .into_iter()
                .find(|a| a.app_id_id == app_id_id)
                .ok_or_else(|| format!("App ID {app_id_id} is no longer on this team"))?;

            let team_id = team.team_id.clone();
            let base_url = format!(
                "https://developerservices2.apple.com/services/v1/bundleIds/{}",
                app.app_id_id
            );

            // Apple replaces the whole capability set on PATCH, so start from
            // what is enabled now. The JSON:API collection sees capabilities
            // the plist `features` map does not (the memory limits); fall back
            // to the known feature-key mapping when it cannot be read.
            let capabilities_url = format!("{base_url}/bundleIdCapabilities");
            let existing = match fetch_capabilities(dev, &capabilities_url).await {
                Ok(caps) => caps,
                Err(e) => {
                    tracing::warn!(
                        "Entitlements: reading capabilities of {} failed, falling back to enabled features — {e}",
                        app.identifier
                    );
                    app.features
                        .iter()
                        .filter(|(_, v)| feature_enabled(v))
                        .filter_map(|(k, _)| {
                            capability_type_for_feature(k)
                                .map(|id| (id.to_string(), serde_json::json!([])))
                        })
                        .collect()
                }
            };

            let mut merged = existing;
            for capability in &wanted {
                if !merged.iter().any(|(id, _)| id == capability) {
                    merged.push((capability.clone(), serde_json::json!([])));
                }
            }
            let merged_ids: Vec<&str> = merged.iter().map(|(id, _)| id.as_str()).collect();
            tracing::info!(
                "Entitlements: enabling {:?} on {} with merged capabilities {merged_ids:?}",
                wanted,
                app.identifier
            );

            let entries: Vec<serde_json::Value> = merged
                .iter()
                .map(|(capability, settings)| {
                    serde_json::json!({
                        "relationships": {
                            "capability": {
                                "data": { "id": capability, "type": "capabilities" }
                            }
                        },
                        "type": "bundleIdCapabilities",
                        "attributes": { "settings": settings, "enabled": true }
                    })
                })
                .collect();
            let body = serde_json::json!({
                "data": {
                    "relationships": {
                        "bundleIdCapabilities": { "data": entries }
                    },
                    "id": &app.app_id_id,
                    "attributes": {
                        "hasExclusiveManagedCapabilities": false,
                        "teamId": &team_id,
                        "bundleType": "bundle",
                        "identifier": &app.identifier,
                        "seedId": &team_id,
                        "name": &app.name
                    },
                    "type": "bundleIds"
                }
            })
            .to_string();

            // Fresh headers for the PATCH: they carry a one-time anisette
            // password.
            let mut headers = match dev.get_headers().await {
                Ok(h) => h,
                Err(e) => {
                    let message = format!("anisette headers: {}", report_text(&e));
                    tracing::warn!(
                        "Entitlements: enabling {:?} on {} failed — {message}",
                        wanted,
                        app.identifier
                    );
                    return serde_json::to_string(&all_failed(&wanted, &message))
                        .map_err(|e| format!("serialize results: {e}"));
                }
            };
            // Set the JSON:API content type in this map, not on the builder.
            // `GrandSlam::patch` already sets `text/x-xml-plist`;
            // `RequestBuilder::headers` replaces same-named headers, while
            // `RequestBuilder::header` would add a second Content-Type, which
            // Apple rejects with an empty 400.
            for (name, value) in [("Content-Type", JSON_API), ("Accept", JSON_API)] {
                match value.parse() {
                    Ok(v) => {
                        headers.insert(name, v);
                    }
                    Err(_) => continue,
                }
            }

            let request = match dev.get_grandslam_client().patch(&base_url) {
                Ok(r) => r,
                Err(e) => {
                    let message = format!("build request: {}", report_text(&e));
                    return serde_json::to_string(&all_failed(&wanted, &message))
                        .map_err(|e| format!("serialize results: {e}"));
                }
            };

            let sent = request.headers(headers).body(body).send().await;

            let results: Vec<CapabilityResult> = match sent {
                Ok(response) => {
                    let status = response.status();
                    if status.is_success() {
                        tracing::info!(
                            "Entitlements: {merged_ids:?} enabled on {}",
                            app.identifier
                        );
                        wanted
                            .iter()
                            .map(|capability| CapabilityResult {
                                capability: capability.clone(),
                                ok: true,
                                error: String::new(),
                            })
                            .collect()
                    } else {
                        let detail = response.text().await.unwrap_or_default();
                        tracing::warn!(
                            "Entitlements: enabling {:?} on {} refused ({status}) — {detail}",
                            wanted,
                            app.identifier
                        );
                        all_failed(&wanted, &summarize_apple_error(status.as_u16(), &detail))
                    }
                }
                Err(e) => {
                    let message = format!("request failed: {}", error_text(&e));
                    tracing::warn!(
                        "Entitlements: enabling {:?} on {} failed — {message}",
                        wanted,
                        app.identifier
                    );
                    all_failed(&wanted, &message)
                }
            };

            serde_json::to_string(&results).map_err(|e| format!("serialize results: {e}"))
        })
    }));

    match result {
        Ok(Ok(json)) => {
            *out_json = cstr(json);
            0
        }
        Ok(Err(e)) => {
            *out_error = cstr(e);
            1
        }
        Err(_) => {
            *out_error = cstr("panic while enabling entitlements");
            2
        }
    }
}

/// One failed `CapabilityResult` for each requested capability.
fn all_failed(wanted: &[String], error: &str) -> Vec<CapabilityResult> {
    wanted
        .iter()
        .map(|capability| CapabilityResult {
            capability: capability.clone(),
            ok: false,
            error: error.to_string(),
        })
        .collect()
}

/// Read the enabled capabilities of an App ID from the JSON:API collection as
/// `(capabilityType, settings)` pairs.
async fn fetch_capabilities(
    dev: &mut DeveloperSession,
    url: &str,
) -> Result<Vec<(String, serde_json::Value)>, String> {
    let mut headers = dev
        .get_headers()
        .await
        .map_err(|e| format!("anisette headers: {}", report_text(&e)))?;
    for (name, value) in [("Content-Type", JSON_API), ("Accept", JSON_API)] {
        match value.parse() {
            Ok(v) => {
                headers.insert(name, v);
            }
            Err(_) => continue,
        }
    }
    let request = dev
        .get_grandslam_client()
        .get(url)
        .map_err(|e| format!("build request: {}", report_text(&e)))?;
    let response = request
        .headers(headers)
        .send()
        .await
        .map_err(|e| format!("request failed: {}", error_text(&e)))?;
    let status = response.status();
    let detail = response.text().await.unwrap_or_default();
    if !status.is_success() {
        return Err(summarize_apple_error(status.as_u16(), &detail));
    }
    let value: serde_json::Value =
        serde_json::from_str(&detail).map_err(|e| format!("read capabilities: {e}"))?;
    let items = value
        .get("data")
        .and_then(|d| d.as_array())
        .ok_or_else(|| "unexpected capabilities response".to_string())?;
    let mut capabilities = Vec::new();
    for item in items {
        let attributes = item.get("attributes");
        if attributes
            .and_then(|a| a.get("enabled"))
            .and_then(|e| e.as_bool())
            == Some(false)
        {
            continue;
        }
        let id = attributes
            .and_then(|a| a.get("capabilityType"))
            .and_then(|t| t.as_str())
            .or_else(|| {
                item.pointer("/relationships/capability/data/id")
                    .and_then(|t| t.as_str())
            });
        let Some(id) = id else { continue };
        let settings = attributes
            .and_then(|a| a.get("settings"))
            .filter(|s| s.is_array())
            .cloned()
            .unwrap_or_else(|| serde_json::json!([]));
        capabilities.push((id.to_string(), settings));
    }
    Ok(capabilities)
}

/// Every capability the App ID UI offers, as `(capabilityType, feature key)`
/// pairs. This is the single source for the Swift↔Rust mapping: App ID
/// listing maps Apple's plist features to `capabilityType` ids with it, and
/// the PATCH fallback maps them back the same way. `None` marks the
/// capabilities Apple doesn't report in the plist `features` map.
const CAPABILITY_FEATURES: &[(&str, Option<&str>)] = &[
    ("INCREASED_MEMORY_LIMIT", None),
    ("EXTENDED_VIRTUAL_ADDRESSING", None),
    ("INCREASED_MEMORY_LIMIT_DEBUGGING", None),
    ("APP_GROUPS", Some("APG3427HIY")),
    ("GAME_CENTER", Some("gameCenter")),
    ("IN_APP_PURCHASE", Some("inAppPurchase")),
    ("INTER_APP_AUDIO", Some("IAD53UNK2F")),
    ("HEALTHKIT", Some("HK421J6T7P")),
    ("HOMEKIT", Some("homeKit")),
    ("PERSONAL_VPN", Some("V66P55NK2I")),
    ("WIRELESS_ACCESSORY_CONFIGURATION", Some("WC421J6T7P")),
    ("DATA_PROTECTION", Some("dataProtection")),
];

/// Maps the plist `features` keys `listAppIds` reports to the JSON:API
/// `capabilityType` ids. Only known mappings are included: an unknown id in
/// the PATCH would make Apple refuse the whole request.
fn capability_type_for_feature(key: &str) -> Option<&'static str> {
    CAPABILITY_FEATURES
        .iter()
        .find(|(_, feature)| *feature == Some(key))
        .map(|(id, _)| *id)
}

/// Whether one entry of Apple's `features` dictionary is on. Most services
/// report a boolean; Data Protection carries a protection level string (off is
/// ""), so any meaningful string means on.
fn feature_enabled(value: &plist::Value) -> bool {
    match value {
        plist::Value::Boolean(on) => *on,
        plist::Value::String(text) => {
            let text = text.trim();
            !text.is_empty()
                && !text.eq_ignore_ascii_case("false")
                && !text.eq_ignore_ascii_case("off")
        }
        _ => false,
    }
}

/// Pull the human-readable part out of Apple's JSON:API error body, falling
/// back to the status code. Their payload is
/// `{"errors":[{"title":"...","detail":"..."}]}`, and the detail is the line
/// worth showing ("There is no capability matching ..." and the like).
fn summarize_apple_error(status: u16, body: &str) -> String {
    if let Ok(value) = serde_json::from_str::<serde_json::Value>(body) {
        if let Some(errors) = value.get("errors").and_then(|e| e.as_array()) {
            let messages: Vec<String> = errors
                .iter()
                .filter_map(|e| {
                    e.get("detail")
                        .or_else(|| e.get("title"))
                        .and_then(|d| d.as_str())
                        .map(|s| s.to_string())
                })
                .collect();
            if !messages.is_empty() {
                return messages.join("; ");
            }
        }
    }
    let trimmed = body.trim();
    if trimmed.is_empty() {
        format!("Apple returned HTTP {status}.")
    } else {
        // Truncate long bodies such as HTML error pages.
        let short: String = trimmed.chars().take(200).collect();
        format!("HTTP {status}: {short}")
    }
}
