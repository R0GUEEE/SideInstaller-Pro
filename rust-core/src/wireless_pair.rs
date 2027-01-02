//! RPPairing client: initiate a wireless pairing handshake to a pairable host
//! (Apple TV, Vision Pro, another iPhone running an RPPairing host) whose
//! Bonjour service was resolved in Swift. Complements `pairing.rs`, which is
//! the host side.
//!
//! Swift owns the network browser and the PIN prompt; this module owns the
//! handshake and the resulting pairing file.

use std::ffi::{c_char, c_void, CStr};
use std::ptr;

use idevice::remote_pairing::{RpPairingFile, RpPairingSocket, RemotePairingClient};
use tokio::net::TcpStream;

use crate::ffi_util::{cstr, req_str};

/// `int32_t (*)(char *out_buf, size_t buf_len, void *ctx)`: writes a NUL-
/// terminated 6-digit PIN into `out_buf` and returns 1, or returns 0 to abort.
pub type ClientPinCb = Option<
    extern "C" fn(
        out_buf: *mut c_char,
        buf_len: usize,
        ctx: *mut c_void,
    ) -> i32,
>;

struct PinState {
    cb: ClientPinCb,
    ctx: *mut c_void,
}
unsafe impl Send for PinState {}
unsafe impl Sync for PinState {}

/// Connect to `host:port`, run `setupManualPairing`, and write the resulting
/// RPPairing file to `out_path`. On success `*out_device` is a heap string with
/// the peer's name and model; free it with `si_string_free`.
///
/// # Safety
/// `host` and `out_path` must be null or valid NUL-terminated C strings;
/// `out_error` and `out_device` must be valid out pointers.
#[allow(clippy::too_many_arguments)]
pub unsafe fn connect_client(
    host: *const c_char,
    port: u16,
    out_path: *const c_char,
    pin_cb: ClientPinCb,
    ctx: *mut c_void,
    out_device: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    *out_device = ptr::null_mut();
    *out_error = ptr::null_mut();
    let (Some(host), Some(out_path)) = (req_str(host), req_str(out_path)) else {
        *out_error = cstr("wireless pairing needs a host address and an output path");
        return 1;
    };
    if port == 0 {
        *out_error = cstr("wireless pairing needs a non-zero port");
        return 1;
    }

    let state = PinState { cb: pin_cb, ctx };

    let rt = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {
        Ok(rt) => rt,
        Err(e) => {
            *out_error = cstr(format!("failed to start runtime: {e}"));
            return 1;
        }
    };

    match rt.block_on(connect(&host, port, &out_path, &state)) {
        Ok(device) => {
            *out_device = cstr(device);
            0
        }
        Err(e) => {
            *out_error = cstr(e);
            1
        }
    }
}

async fn connect(host: &str, port: u16, out_path: &str, state: &PinState) -> Result<String, String> {
    tracing::info!("RPPairing client: connecting to {host}:{port}");
    let stream = TcpStream::connect((host, port))
        .await
        .map_err(|e| format!("couldn't reach {host}:{port}: {e}"))?;
    let socket = RpPairingSocket::new(stream);
    let mut client = RemotePairingClient::new(socket, "SideInstaller");
    let mut pairing_file = RpPairingFile::generate("SideInstaller");

    client
        .pair(&mut pairing_file, || async {
            request_pin(state).await.unwrap_or_else(|_| "000000".into())
        })
        .await
        .map_err(|e| format!("pairing failed: {e}"))?;

    pairing_file
        .write_to_file(out_path)
        .await
        .map_err(|e| format!("failed to write pairing file: {e}"))?;

    let name = client
        .paired_peer_device()
        .map(|peer| {
            if peer.model.is_empty() {
                peer.name.clone()
            } else {
                format!("{} ({})", peer.name, peer.model)
            }
        })
        .unwrap_or_else(|_| host.to_string());
    tracing::info!("RPPairing client: paired with {name}; wrote {out_path}");
    Ok(name)
}

/// Ask Swift for the 6-digit PIN shown on the target device. A cancelled prompt
/// aborts the handshake with a clear error.
#[derive(Clone, Copy)]
struct SendCtx(*mut c_void);
unsafe impl Send for SendCtx {}

async fn request_pin(state: &PinState) -> Result<String, String> {
    let Some(cb) = state.cb else {
        return Ok("000000".into());
    };
    let ctx = SendCtx(state.ctx);
    tokio::task::spawn_blocking(move || {
        let mut bytes = [0u8; 32];
        let rc = cb(bytes.as_mut_ptr().cast::<c_char>(), bytes.len(), ctx.0);
        if rc == 0 {
            return Err("pairing cancelled".to_string());
        }
        let text = unsafe { CStr::from_ptr(bytes.as_ptr().cast::<c_char>()) }
            .to_string_lossy()
            .trim()
            .to_string();
        let digits: String = text.chars().filter(|c| c.is_ascii_digit()).take(6).collect();
        if digits.is_empty() {
            Ok("000000".to_string())
        } else {
            Ok(digits)
        }
    })
    .await
    .map_err(|e| format!("PIN callback failed: {e}"))?
}
