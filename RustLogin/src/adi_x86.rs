// SPDX-License-Identifier: GPL-2.0-only
//! macOS / Windows ADI backends (x86_64 guest on TCI Unicorn), vendored
//! from anisette-server-rs (GPL-2.0-only, see vendor-adi/). One call:
//! restore state if present, otherwise provision through Apple's
//! exchange, then mint fresh OTP headers. State bytes persist to the
//! caller-provided path; the ADI binary itself is user-imported and
//! SHA-256-pinned by the vendored crates, never bundled.
use anisette::protocol::{ClientInfo, Identifier, DSID};
use anisette::provisioning::{self, Exchange, ProvisioningHeaders};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde::Deserialize;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::Path;

#[derive(Deserialize)]
struct Request {
    backend: String,
    #[serde(rename = "binaryPath")]
    binary_path: String,
    #[serde(rename = "statePath")]
    state_path: String,
    identifier: String,
}

enum Device {
    Macos(adi_macos::Runtime),
    Windows(adi_windows::Runtime),
}
impl Device {
    fn start(&mut self, spim: &[u8]) -> provisioning::Result<(Vec<u8>, u32)> {
        Ok(match self {
            Self::Macos(r) => r.start_provisioning(DSID, spim)?,
            Self::Windows(r) => r.start_provisioning(spim)?,
        })
    }
    fn finish(&mut self, s: u32, p: &[u8], t: &[u8]) -> provisioning::Result<()> {
        match self {
            Self::Macos(r) => r.finish_provisioning(s, p, t)?,
            Self::Windows(r) => r.finish_provisioning(s, p, t)?,
        };
        Ok(())
    }
    fn cancel(&mut self, s: u32) {
        match self {
            Self::Macos(r) => { let _ = r.cancel_provisioning(s); }
            Self::Windows(r) => { let _ = r.cancel_provisioning(s); }
        }
    }
    fn set_routing(&mut self, n: u64) -> provisioning::Result<()> {
        match self {
            Self::Macos(r) => r.set_routing(DSID, n)?,
            Self::Windows(r) => r.set_routing(n)?,
        };
        Ok(())
    }
    fn provisioned(&mut self) -> provisioning::Result<bool> {
        Ok(match self {
            Self::Macos(r) => r.is_machine_provisioned(DSID)?,
            Self::Windows(r) => r.is_provisioned()?,
        })
    }
    fn routing(&mut self) -> provisioning::Result<u64> {
        Ok(match self {
            Self::Macos(r) => r.routing(DSID)?,
            Self::Windows(r) => r.routing()?,
        })
    }
    fn otp(&mut self) -> provisioning::Result<(Vec<u8>, Vec<u8>)> {
        Ok(match self {
            Self::Macos(r) => r.request_otp(DSID)?,
            Self::Windows(r) => r.request_otp()?,
        })
    }
    fn export(&self, id: [u8; 16]) -> provisioning::Result<Vec<u8>> {
        Ok(match self {
            Self::Macos(r) => r.export_state(id)?,
            Self::Windows(r) => r.export_state(id)?,
        })
    }
}

fn run(req: &Request) -> Result<serde_json::Value, String> {
    let id = Identifier::from_uuid(&req.identifier).map_err(|e| e.to_string())?;
    let id_bytes = id.bytes();
    let (client_info, user_agent) = match req.backend.as_str() {
        "macos" => (adi_macos::provisioning::CLIENT_INFO, adi_macos::provisioning::USER_AGENT),
        "windows" => (adi_windows::CLIENT_INFO, adi_windows::USER_AGENT),
        other => return Err(format!("unknown ADI backend: {other}")),
    };
    let binary = Path::new(&req.binary_path);
    let state_path = Path::new(&req.state_path);
    let saved = std::fs::read(state_path).ok().filter(|b| !b.is_empty());
    let mut device = match (&req.backend[..], &saved) {
        ("macos", Some(bytes)) => {
            let b = adi_macos::Binary::open(binary).map_err(|e| e.to_string())?;
            Device::Macos(adi_macos::Runtime::restore(&b, id_bytes, bytes).map_err(|e| e.to_string())?)
        }
        ("macos", None) => {
            let b = adi_macos::Binary::open(binary).map_err(|e| e.to_string())?;
            let mut r = adi_macos::Runtime::new(&b).map_err(|e| e.to_string())?;
            r.boot().map_err(|e| e.to_string())?;
            Device::Macos(r)
        }
        ("windows", Some(bytes)) => {
            let b = adi_windows::Binary::open(binary).map_err(|e| e.to_string())?;
            Device::Windows(adi_windows::Runtime::restore(&b, id_bytes, bytes).map_err(|e| e.to_string())?)
        }
        _ => {
            let b = adi_windows::Binary::open(binary).map_err(|e| e.to_string())?;
            let mut r = adi_windows::Runtime::new(&b).map_err(|e| e.to_string())?;
            if r.initialize().map_err(|e| e.to_string())? < 0 {
                return Err("Windows ADI initialization failed".into());
            }
            Device::Windows(r)
        }
    };
    if !device.provisioned().map_err(|e| e.to_string())? {
        let headers = ProvisioningHeaders {
            profile: ClientInfo { client_info, user_agent },
            serial: provisioning::DEFAULT_SERIAL,
            client_app_name: provisioning::DEFAULT_CLIENT_APP_NAME,
        };
        let (exchange, spim) = Exchange::start_with_headers(id_bytes, headers)
            .map_err(|e| e.to_string())?;
        let (cpim, session) = device.start(&spim).map_err(|e| e.to_string())?;
        let result = (|| -> provisioning::Result<u64> {
            let finish = exchange.finish(&cpim)?;
            device.finish(session, &finish.ptm, &finish.tk)?;
            Ok(finish.routing)
        })();
        let routing = match result {
            Ok(r) => r,
            Err(e) => { device.cancel(session); return Err(e.to_string()); }
        };
        device.set_routing(routing).map_err(|e| e.to_string())?;
        if !device.provisioned().map_err(|e| e.to_string())? {
            return Err("device provisioning did not complete".into());
        }
    }
    let (mid, otp) = device.otp().map_err(|e| e.to_string())?;
    let routing = device.routing().map_err(|e| e.to_string())?;
    if routing == 0 { return Err("missing routing".into()); }
    let state = device.export(id_bytes).map_err(|e| e.to_string())?;
    if let Some(parent) = state_path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    std::fs::write(state_path, &state).map_err(|e| e.to_string())?;
    Ok(serde_json::json!({
        "machineID": STANDARD.encode(&mid),
        "oneTimePassword": STANDARD.encode(&otp),
        "routingInfo": routing.to_string(),
        "localUserID": provisioning::local_user_id(id_bytes),
        "deviceID": id.uuid(),
        "serialNumber": provisioning::DEFAULT_SERIAL,
        "clientInfo": client_info,
        "userAgent": user_agent,
        "clientTime": provisioning::client_time().map_err(|e| e.to_string())?,
    }))
}

/// JSON in, JSON out. Caller frees the returned string with
/// `eili_adi_x86_free`. Errors come back as `{"error": "..."}`.
#[no_mangle]
pub extern "C" fn eili_adi_x86_headers(request_json: *const c_char) -> *mut c_char {
    let out = (|| -> Result<serde_json::Value, String> {
        if request_json.is_null() { return Err("null request".into()); }
        let text = unsafe { CStr::from_ptr(request_json) }
            .to_str().map_err(|e| e.to_string())?;
        let req: Request = serde_json::from_str(text).map_err(|e| e.to_string())?;
        run(&req)
    })();
    let value = match out {
        Ok(v) => v,
        Err(e) => serde_json::json!({ "error": e }),
    };
    CString::new(value.to_string())
        .unwrap_or_else(|_| CString::new("{\"error\":\"encoding\"}").unwrap())
        .into_raw()
}

#[no_mangle]
pub extern "C" fn eili_adi_x86_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe { drop(CString::from_raw(ptr)) };
    }
}
