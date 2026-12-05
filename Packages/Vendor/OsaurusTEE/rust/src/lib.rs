//! Intel TDX quote verification for the Osaurus app.
//!
//! One entry point, `osaurus_tee_verify_quote`: fetch the quote's DCAP collateral from a PCCS
//! through the host's HTTP callback, verify the quote against Intel's production root with
//! `dcap-qvl`, and return the verified TD report fields as JSON. Debug TDs are rejected here; the
//! app checks report data, MRCONFIGID and RTMR3 against the attestation document itself.

use std::collections::BTreeMap;
use std::ffi::{c_char, c_void, CStr, CString};
use std::ptr;
use std::slice;

use anyhow::{anyhow, Context, Result};
use dcap_qvl::verify::QuoteVerifier;
use serde_json::json;

mod collateral;

/// Host HTTP GET. Fills `response` through the `osaurus_tee_response_*` setters and returns 0, or
/// returns non-zero on a transport failure. Called synchronously on the verifying thread.
pub type OsaurusTeeHttpGet =
    Option<unsafe extern "C" fn(ctx: *mut c_void, url: *const c_char, response: *mut c_void) -> i32>;

#[derive(Default)]
struct ResponseSink {
    status: u16,
    headers: BTreeMap<String, String>,
    body: Vec<u8>,
}

/// # Safety
/// `response` must be the pointer passed to the HTTP callback.
#[no_mangle]
pub unsafe extern "C" fn osaurus_tee_response_set_status(response: *mut c_void, status: u16) {
    if let Some(sink) = (response as *mut ResponseSink).as_mut() {
        sink.status = status;
    }
}

/// # Safety
/// `response` must be the pointer passed to the HTTP callback; `name` and `value` NUL-terminated.
#[no_mangle]
pub unsafe extern "C" fn osaurus_tee_response_add_header(
    response: *mut c_void,
    name: *const c_char,
    value: *const c_char,
) {
    let Some(sink) = (response as *mut ResponseSink).as_mut() else { return };
    if name.is_null() || value.is_null() {
        return;
    }
    let name = CStr::from_ptr(name).to_string_lossy().into_owned();
    let value = CStr::from_ptr(value).to_string_lossy().into_owned();
    sink.headers.insert(name, value);
}

/// # Safety
/// `response` must be the pointer passed to the HTTP callback; `body` valid for `len` bytes.
#[no_mangle]
pub unsafe extern "C" fn osaurus_tee_response_set_body(
    response: *mut c_void,
    body: *const u8,
    len: usize,
) {
    let Some(sink) = (response as *mut ResponseSink).as_mut() else { return };
    sink.body = if body.is_null() || len == 0 {
        Vec::new()
    } else {
        slice::from_raw_parts(body, len).to_vec()
    };
}

struct HostHttp {
    get: unsafe extern "C" fn(*mut c_void, *const c_char, *mut c_void) -> i32,
    ctx: *mut c_void,
}

impl collateral::Get for HostHttp {
    fn get(&self, url: &str) -> Result<collateral::Response> {
        let c_url = CString::new(url).context("URL contains NUL")?;
        let mut sink = ResponseSink::default();
        let rc = unsafe {
            (self.get)(self.ctx, c_url.as_ptr(), &mut sink as *mut ResponseSink as *mut c_void)
        };
        if rc != 0 {
            return Err(anyhow!("GET {url} failed ({rc})"));
        }
        Ok(collateral::Response { status: sink.status, headers: sink.headers, body: sink.body })
    }
}

fn verify(quote: &[u8], pccs_url: &str, now_secs: u64, http: HostHttp) -> Result<serde_json::Value> {
    let collateral = collateral::fetch(&http, pccs_url, quote).context("collateral")?;
    let verified = QuoteVerifier::new_prod()
        .allow_debug(false)
        .verify(quote, &collateral, now_secs)
        .context("quote verification")?;
    let td = verified
        .report
        .as_td10()
        .ok_or_else(|| anyhow!("not a TDX quote"))?;
    Ok(json!({
        "ok": true,
        "status": verified.status,
        "advisory_ids": verified.advisory_ids,
        "td_attributes": hex::encode(td.td_attributes),
        "mr_td": hex::encode(td.mr_td),
        "mr_config_id": hex::encode(td.mr_config_id),
        "rt_mr0": hex::encode(td.rt_mr0),
        "rt_mr1": hex::encode(td.rt_mr1),
        "rt_mr2": hex::encode(td.rt_mr2),
        "rt_mr3": hex::encode(td.rt_mr3),
        "report_data": hex::encode(td.report_data),
    }))
}

/// Verify a TDX quote. Writes a JSON object to `*out_json` (free it with
/// `osaurus_tee_string_free`): `{"ok": true, "status", "advisory_ids", "td_attributes",
/// "mr_td", "mr_config_id", "rt_mr0".."rt_mr3", "report_data"}` (hex) or
/// `{"ok": false, "error"}`. Returns 0 when verified, 1 when not, 2 on bad arguments.
///
/// # Safety
/// `quote` valid for `quote_len` bytes; `pccs_url` NUL-terminated; `out_json` writable.
#[no_mangle]
pub unsafe extern "C" fn osaurus_tee_verify_quote(
    quote: *const u8,
    quote_len: usize,
    pccs_url: *const c_char,
    now_secs: u64,
    http_get: OsaurusTeeHttpGet,
    ctx: *mut c_void,
    out_json: *mut *mut c_char,
) -> i32 {
    if out_json.is_null() {
        return 2;
    }
    *out_json = ptr::null_mut();
    let (Some(get), false, false) = (http_get, quote.is_null(), pccs_url.is_null()) else {
        return 2;
    };
    let quote = slice::from_raw_parts(quote, quote_len);
    let pccs_url = CStr::from_ptr(pccs_url).to_string_lossy().into_owned();
    let (value, rc) = match verify(quote, &pccs_url, now_secs, HostHttp { get, ctx }) {
        Ok(v) => (v, 0),
        Err(e) => (json!({ "ok": false, "error": format!("{e:#}") }), 1),
    };
    match CString::new(value.to_string()) {
        Ok(s) => {
            *out_json = s.into_raw();
            rc
        }
        Err(_) => 2,
    }
}

/// # Safety
/// `s` must come from `osaurus_tee_verify_quote` (or be null).
#[no_mangle]
pub unsafe extern "C" fn osaurus_tee_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(CString::from_raw(s));
    }
}
