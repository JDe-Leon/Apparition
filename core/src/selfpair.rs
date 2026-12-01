//! Pairing a device with Apparition on itself, from the device's own Settings (iOS 27 and later).
//!
//! iOS 27 can start a RemotePairing pairing from Settings > Privacy & Security > Developer Mode,
//! to any "pairable host" it finds on the network: something advertising
//! `_remotepairing-pairable-host._tcp`. Apparition becomes one: it listens on a port, the app
//! advertises that port over Bonjour (Swift's NetService, which needs no multicast entitlement),
//! and when the person taps "Pair with Apparition" the device connects and drives the pairing.
//! Apparition shows the 6-digit code; the person types it into Settings. The result is an
//! ordinary RemotePairing record, used through LocalDevVPN like one a computer made. Before
//! iOS 27 nothing on the device offers this, so a device can't pair with itself.
//!
//! Needs Local Network permission and Developer Mode on, not the tunnel.

use std::ffi::{CString, c_char, c_void};
use std::path::PathBuf;
use std::sync::OnceLock;
use std::time::Duration;

use idevice::remote_pairing::{PairableHost, PairableHostInfo, RpPairingFile, RpPairingSocket};
use rootcause::prelude::*;
use serde_json::json;
use tokio::net::TcpListener;
use tokio::sync::watch;

use crate::{reply, runtime, text};

/// Told the port and Bonjour record to advertise: `port`, the service name (`identifier`) and the
/// TXT record as a JSON object of strings.
pub type ReadyFn = Option<extern "C" fn(context: *mut c_void, port: u16, identifier: *const c_char, txt_json: *const c_char)>;
/// Told the 6-digit code Settings asks for, once a device has connected.
pub type CodeFn = Option<extern "C" fn(context: *mut c_void, code: *const c_char)>;

/// How long to wait for the device to connect: the person has to find the page in Settings.
const WAIT_FOR_DEVICE: Duration = Duration::from_secs(10 * 60);
/// How long the pairing itself may take once the device connected (typing the code included).
const PAIRING: Duration = Duration::from_secs(5 * 60);

fn cancels() -> &'static watch::Sender<u64> {
    static CANCELS: OnceLock<watch::Sender<u64>> = OnceLock::new();
    CANCELS.get_or_init(|| watch::channel(0).0)
}

struct Context(*mut c_void);
unsafe impl Send for Context {}
unsafe impl Sync for Context {}

async fn run(name: String, sending_host: String, out_path: PathBuf, ready: ReadyFn, code: CodeFn, context: Context) -> Result<serde_json::Value, Report> {
    let listener = TcpListener::bind(("0.0.0.0", 0)).await.context("listening for the device")?;
    let port = listener.local_addr()?.port();

    let mut pairing_file = RpPairingFile::generate(&sending_host);
    let identifier = pairing_file.identifier().to_string();
    // A Mac model: Settings treats a pairable host as a computer.
    let host_info = PairableHostInfo::generate(name, "Mac17,7");
    let txt: serde_json::Map<String, serde_json::Value> =
        host_info.mdns_txt_records(&identifier).into_iter().map(|(k, v)| (k, json!(v))).collect();
    if let Some(ready) = ready {
        let identifier = CString::new(identifier.clone())?;
        let txt = CString::new(serde_json::Value::Object(txt).to_string())?;
        ready(context.0, port, identifier.as_ptr(), txt.as_ptr());
    }

    let (stream, _) = tokio::time::timeout(WAIT_FOR_DEVICE, listener.accept())
        .await
        .map_err(|_| report!("No device connected within {} minutes. Open Settings > Privacy & Security > Developer Mode and tap Pair with Apparition while pairing runs.", WAIT_FOR_DEVICE.as_secs() / 60))?
        .context("accepting the device's connection")?;
    drop(listener);

    let mut host = PairableHost::new(RpPairingSocket::new_device(stream), host_info);
    let peer = tokio::time::timeout(
        PAIRING,
        host.accept(&mut pairing_file, |pin| {
            if let (Some(code), Ok(pin)) = (code, CString::new(pin)) {
                code(context.0, pin.as_ptr());
            }
            async {}
        }),
    )
    .await
    .map_err(|_| report!("The pairing didn't finish within {} minutes.", PAIRING.as_secs() / 60))?
    .context("pairing with the device")?;

    std::fs::write(&out_path, pairing_file.to_bytes()).context("saving the pairing")?;
    Ok(json!({ "udid": peer.remotepairing_udid, "name": peer.name, "model": peer.model }))
}

/// Runs the pairable host until a device has paired with it, then writes the RemotePairing record
/// to `out_path`. `name` is what Settings shows ("Pair with <name>"); `sending_host` is the name
/// later pair-verifies send (the app's hostname). `ready` is told what to advertise, `code` the
/// code to show. Blocks; `apparition_self_pair_cancel` ends it. Returns `{ok, udid, name, model}`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn apparition_self_pair_run(
    name: *const c_char,
    sending_host: *const c_char,
    out_path: *const c_char,
    ready: ReadyFn,
    code: CodeFn,
    context: *mut c_void,
) -> *mut c_char {
    let context = Context(context);
    reply((|| {
        let name = unsafe { text(name) }?;
        let sending_host = unsafe { text(sending_host) }?;
        let out_path = PathBuf::from(unsafe { text(out_path) }?);
        let mut cancel = cancels().subscribe();
        cancel.mark_unchanged();
        runtime().block_on(async move {
            tokio::select! {
                result = run(name, sending_host, out_path, ready, code, context) => result,
                _ = cancel.changed() => Err(report!("Pairing stopped.")),
            }
        })
    })())
}

/// Ends a running `apparition_self_pair_run`.
#[unsafe(no_mangle)]
pub extern "C" fn apparition_self_pair_cancel() {
    cancels().send_modify(|count| *count += 1);
}
