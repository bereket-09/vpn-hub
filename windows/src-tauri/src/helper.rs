//! VPN Hub Helper: a Windows service (same exe, `--helper-service`) installed by the setup
//! program. It does only the few things that need administrator rights, and only those:
//!   openconnect  start OpenConnect for a gateway (prompts are relayed to the app)
//!   wg_up/wg_down  install/remove a WireGuard tunnel service
//!   input/stop/jobs/tail  talk to the jobs it started
//! Every request is checked (fixed program paths, validated URLs/names), so another program
//! on the PC can't use the helper to run arbitrary commands as administrator.
//!
//! Wire format: one JSON object per line over the named pipe \\.\pipe\vpnhub-helper.
//! Requests carry "rid"; the reply echoes it. Job output is pushed as {"kind":"out"|"exit",...}.

#[allow(unused_imports)]
use serde_json::{json, Value};

pub const PIPE: &str = r"\\.\pipe\vpnhub-helper";

// =====================================================================================
// Server (the service). Windows only.
#[cfg(windows)]
pub mod server {
    use super::*;
    use crate::engine::{valid_name, valid_url, valid_user, PROTOCOLS};
    use crate::job::{JobEvent, Jobs, Sink};
    use std::ffi::OsString;
    use std::os::windows::process::CommandExt;
    use std::path::{Path, PathBuf};
    use std::sync::Arc;
    use std::time::Duration;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::windows::named_pipe::{NamedPipeServer, ServerOptions};
    use tokio::sync::broadcast;
    use windows_service::service::{
        ServiceControl, ServiceControlAccept, ServiceExitCode, ServiceState, ServiceStatus, ServiceType,
    };
    use windows_service::service_control_handler::{self, ServiceControlHandlerResult};
    use windows_service::{define_windows_service, service_dispatcher};

    const NAME: &str = "VPNHubHelper";
    const NO_WINDOW: u32 = 0x0800_0000;

    define_windows_service!(ffi_service_main, service_main);

    /// Entry for `vpn-hub.exe --helper-service` (started by Windows).
    pub fn run_service() {
        let _ = service_dispatcher::start(NAME, ffi_service_main);
    }

    /// Entry for `vpn-hub.exe --helper` (run by hand in an admin console, for debugging).
    pub fn run_console() {
        let rt = tokio::runtime::Runtime::new().expect("runtime");
        rt.block_on(serve(Jobs::default()));
    }

    fn service_main(_args: Vec<OsString>) {
        let (tx, rx) = std::sync::mpsc::channel::<()>();
        let handler = move |c| match c {
            ServiceControl::Stop | ServiceControl::Shutdown => {
                let _ = tx.send(());
                ServiceControlHandlerResult::NoError
            }
            ServiceControl::Interrogate => ServiceControlHandlerResult::NoError,
            _ => ServiceControlHandlerResult::NotImplemented,
        };
        let Ok(h) = service_control_handler::register(NAME, handler) else { return };
        let status = |state, accept| ServiceStatus {
            service_type: ServiceType::OWN_PROCESS,
            current_state: state,
            controls_accepted: accept,
            exit_code: ServiceExitCode::Win32(0),
            checkpoint: 0,
            wait_hint: Duration::from_secs(5),
            process_id: None,
        };
        let _ = h.set_service_status(status(ServiceState::Running, ServiceControlAccept::STOP | ServiceControlAccept::SHUTDOWN));
        let jobs = Jobs::default();
        let rt = tokio::runtime::Runtime::new().expect("runtime");
        let j2 = jobs.clone();
        rt.spawn(async move { serve(j2).await });
        let _ = rx.recv();
        // leave VPNs cleanly on shutdown
        for id in jobs.running() {
            jobs.stop(&id);
        }
        std::thread::sleep(Duration::from_secs(2));
        let _ = h.set_service_status(status(ServiceState::Stopped, ServiceControlAccept::empty()));
    }

    fn pipe(first: bool) -> std::io::Result<NamedPipeServer> {
        use windows_sys::Win32::Security::Authorization::ConvertStringSecurityDescriptorToSecurityDescriptorW;
        use windows_sys::Win32::Security::SECURITY_ATTRIBUTES;
        // SYSTEM + admins: full; signed-in (interactive) users: read/write. Nobody else.
        let sddl: Vec<u16> = "D:(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;IU)\0".encode_utf16().collect();
        let mut sd: *mut core::ffi::c_void = std::ptr::null_mut();
        let ok = unsafe { ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.as_ptr(), 1, &mut sd, std::ptr::null_mut()) };
        if ok == 0 {
            return Err(std::io::Error::last_os_error());
        }
        let mut sa = SECURITY_ATTRIBUTES {
            nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: sd,
            bInheritHandle: 0,
        };
        let mut o = ServerOptions::new();
        o.first_pipe_instance(first).reject_remote_clients(true);
        unsafe { o.create_with_security_attributes_raw(PIPE, &mut sa as *mut _ as *mut core::ffi::c_void) }
    }

    async fn serve(jobs: Jobs) {
        let (events, _) = broadcast::channel::<String>(512);
        let mut server = match pipe(true) {
            Ok(s) => s,
            Err(_) => return,
        };
        loop {
            if server.connect().await.is_err() {
                tokio::time::sleep(Duration::from_millis(500)).await;
                continue;
            }
            let conn = server;
            server = match pipe(false) {
                Ok(s) => s,
                Err(_) => return,
            };
            let jobs = jobs.clone();
            let events = events.clone();
            tokio::spawn(async move { handle(conn, jobs, events).await });
        }
    }

    async fn handle(conn: NamedPipeServer, jobs: Jobs, events: broadcast::Sender<String>) {
        let (r, mut w) = tokio::io::split(conn);
        let (out_tx, mut out_rx) = tokio::sync::mpsc::unbounded_channel::<String>();
        let mut sub = events.subscribe();
        let tx2 = out_tx.clone();
        let fwd = tokio::spawn(async move {
            while let Ok(line) = sub.recv().await {
                if tx2.send(line).is_err() {
                    break;
                }
            }
        });
        let writer = tokio::spawn(async move {
            while let Some(line) = out_rx.recv().await {
                if w.write_all(line.as_bytes()).await.is_err() || w.write_all(b"\n").await.is_err() {
                    break;
                }
            }
        });
        let mut lines = BufReader::new(r).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            if line.len() > 64 * 1024 {
                continue;
            }
            let req: Value = serde_json::from_str(&line).unwrap_or(Value::Null);
            let rid = req["rid"].clone();
            let ev = events.clone();
            let sink: Sink = Arc::new(move |e: JobEvent| {
                if let Ok(s) = serde_json::to_string(&e) {
                    let _ = ev.send(s);
                }
            });
            let jobs2 = jobs.clone();
            let reply = tokio::task::spawn_blocking(move || dispatch(&req, &jobs2, sink)).await.unwrap_or_else(|e| json!({"error": e.to_string()}));
            let mut reply = reply;
            reply["rid"] = rid;
            let _ = out_tx.send(reply.to_string());
        }
        fwd.abort();
        writer.abort();
    }

    fn program(paths: &[&str]) -> Option<String> {
        paths.iter().map(|p| crate::store::expand(p)).find(|p| Path::new(p).exists())
    }
    fn openconnect_exe() -> Option<String> {
        program(&["%ProgramFiles%\\OpenConnect\\openconnect.exe", "%ProgramFiles%\\OpenConnect-GUI\\openconnect.exe"])
    }
    fn wireguard_exe() -> Option<String> {
        program(&["%ProgramFiles%\\WireGuard\\wireguard.exe"])
    }
    /// Tunnel configs live next to the helper (Program Files: only admins can change them).
    fn tunnels_dir() -> PathBuf {
        let d = std::env::current_exe().ok().and_then(|p| p.parent().map(|p| p.join("tunnels"))).unwrap_or_else(|| PathBuf::from(r"C:\ProgramData\VPN Hub\tunnels"));
        let _ = std::fs::create_dir_all(&d);
        d
    }
    fn run(exe: &str, args: &[&str]) -> (bool, String) {
        match std::process::Command::new(exe).args(args).creation_flags(NO_WINDOW).output() {
            Ok(o) => {
                let mut s = String::from_utf8_lossy(&o.stdout).to_string();
                s.push_str(&String::from_utf8_lossy(&o.stderr));
                (o.status.success(), s.trim().to_string())
            }
            Err(e) => (false, e.to_string()),
        }
    }

    fn dispatch(req: &Value, jobs: &Jobs, sink: Sink) -> Value {
        let s = |k: &str| req[k].as_str().unwrap_or("").trim().to_string();
        let job = s("job");
        let job_ok = valid_name(&job);
        match req["op"].as_str().unwrap_or("") {
            "ping" => json!({"ok": true, "version": env!("CARGO_PKG_VERSION")}),
            "jobs" => json!({"ok": true, "jobs": jobs.running()}),
            "tail" if job_ok => json!({"ok": true, "tail": jobs.tail(&job)}),
            "input" if job_ok => match jobs.input(&job, &s("data").chars().take(4096).collect::<String>()) {
                Ok(_) => json!({"ok": true}),
                Err(e) => json!({"error": e}),
            },
            "stop" if job_ok => {
                jobs.stop(&job);
                json!({"ok": true})
            }
            "openconnect" if job_ok => {
                let (url, proto, user) = (s("url"), s("protocol"), s("user"));
                if !valid_url(&url) || !PROTOCOLS.contains(&proto.as_str()) || !valid_user(&user) {
                    return json!({"error": "Gateway, protocol or username not accepted"});
                }
                let Some(exe) = openconnect_exe() else { return json!({"error": "OpenConnect isn't installed (Program Files\\OpenConnect)"}) };
                let mut args = vec![format!("--protocol={proto}")];
                if !user.is_empty() {
                    args.push(format!("--user={user}"));
                }
                args.push(url);
                match jobs.spawn(&job, &exe, &args, &[], sink) {
                    Ok(_) => json!({"ok": true}),
                    Err(e) => json!({"error": e}),
                }
            }
            "wg_up" => {
                let tunnel = s("tunnel");
                if !valid_name(&tunnel) {
                    return json!({"error": "Tunnel name not accepted"});
                }
                let Some(wg) = wireguard_exe() else { return json!({"error": "WireGuard isn't installed"}) };
                let svc = format!("WireGuardTunnel${tunnel}");
                let (exists, _) = run("sc.exe", &["query", &svc]);
                if exists {
                    let (ok, out) = run("sc.exe", &["start", &svc]);
                    return if ok || out.contains("1056") { json!({"ok": true, "msg": format!("Started tunnel {tunnel}.")}) } else { json!({"error": out}) };
                }
                // first time: copy the .conf somewhere only admins can change, then install
                let dest = tunnels_dir().join(format!("{tunnel}.conf"));
                let src = s("config");
                if !src.is_empty() {
                    let p = Path::new(&src);
                    let ok = p.extension().map(|e| e.eq_ignore_ascii_case("conf")).unwrap_or(false)
                        && std::fs::metadata(p).map(|m| m.is_file() && m.len() < 64 * 1024).unwrap_or(false);
                    if !ok {
                        return json!({"error": "Choose a WireGuard .conf file"});
                    }
                    if let Err(e) = std::fs::copy(p, &dest) {
                        return json!({"error": format!("Couldn't copy the config: {e}")});
                    }
                }
                if !dest.exists() {
                    return json!({"error": format!("No tunnel {tunnel} yet: set its config file in Edit")});
                }
                let (ok, out) = run(&wg, &["/installtunnelservice", &dest.to_string_lossy()]);
                if ok { json!({"ok": true, "msg": format!("Tunnel {tunnel} installed and started.")}) } else { json!({"error": out}) }
            }
            "wg_down" => {
                let tunnel = s("tunnel");
                if !valid_name(&tunnel) {
                    return json!({"error": "Tunnel name not accepted"});
                }
                let Some(wg) = wireguard_exe() else { return json!({"error": "WireGuard isn't installed"}) };
                let (ok, out) = run(&wg, &["/uninstalltunnelservice", &tunnel]);
                if ok { json!({"ok": true, "msg": format!("Tunnel {tunnel} stopped.")}) } else { json!({"error": out}) }
            }
            _ => json!({"error": "Not allowed"}),
        }
    }
}

// =====================================================================================
// Client (the app). Keeps one connection to the helper, reconnecting as needed.
#[cfg(windows)]
pub mod client {
    use super::*;
    use std::collections::HashMap;
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::sync::{Arc, Mutex};
    use std::time::Duration;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::net::windows::named_pipe::ClientOptions;
    use tokio::sync::{mpsc, oneshot};

    type Pending = Arc<Mutex<HashMap<u64, oneshot::Sender<Value>>>>;

    #[derive(Clone)]
    pub struct Helper {
        tx: Arc<Mutex<Option<mpsc::UnboundedSender<String>>>>,
        pending: Pending,
        next: Arc<AtomicU64>,
    }

    impl Helper {
        /// `on_event` gets job output pushed by the helper.
        pub fn start(on_event: Arc<dyn Fn(Value) + Send + Sync>) -> Helper {
            let h = Helper { tx: Arc::new(Mutex::new(None)), pending: Arc::new(Mutex::new(HashMap::new())), next: Arc::new(AtomicU64::new(1)) };
            let h2 = h.clone();
            tauri::async_runtime::spawn(async move {
                loop {
                    if let Ok(conn) = ClientOptions::new().open(PIPE) {
                        let (r, mut w) = tokio::io::split(conn);
                        let (tx, mut rx) = mpsc::unbounded_channel::<String>();
                        *h2.tx.lock().unwrap() = Some(tx);
                        let writer = tokio::spawn(async move {
                            while let Some(l) = rx.recv().await {
                                if w.write_all(l.as_bytes()).await.is_err() || w.write_all(b"\n").await.is_err() {
                                    break;
                                }
                            }
                        });
                        let mut lines = BufReader::new(r).lines();
                        while let Ok(Some(line)) = lines.next_line().await {
                            let v: Value = serde_json::from_str(&line).unwrap_or(Value::Null);
                            if let Some(rid) = v["rid"].as_u64() {
                                if let Some(s) = h2.pending.lock().unwrap().remove(&rid) {
                                    let _ = s.send(v);
                                }
                            } else if v["kind"].is_string() {
                                on_event(v);
                            }
                        }
                        writer.abort();
                        *h2.tx.lock().unwrap() = None;
                    }
                    tokio::time::sleep(Duration::from_secs(3)).await;
                }
            });
            h
        }

        pub fn connected(&self) -> bool {
            self.tx.lock().unwrap().is_some()
        }

        pub async fn call(&self, mut req: Value) -> Result<Value, String> {
            let rid = self.next.fetch_add(1, Ordering::SeqCst);
            req["rid"] = json!(rid);
            let (s, r) = oneshot::channel();
            self.pending.lock().unwrap().insert(rid, s);
            let sent = self.tx.lock().unwrap().as_ref().map(|tx| tx.send(req.to_string()).is_ok()).unwrap_or(false);
            if !sent {
                self.pending.lock().unwrap().remove(&rid);
                return Err("VPN Hub's background helper isn't running. Reinstall VPN Hub (it sets the helper up), or start the \"VPN Hub Helper\" service.".into());
            }
            match tokio::time::timeout(Duration::from_secs(60), r).await {
                Ok(Ok(v)) => match v["error"].as_str() {
                    Some(e) => Err(e.to_string()),
                    None => Ok(v),
                },
                _ => {
                    self.pending.lock().unwrap().remove(&rid);
                    Err("The helper didn't answer in time.".into())
                }
            }
        }
    }
}

#[cfg(not(windows))]
pub mod client {
    use super::*;
    use std::sync::Arc;

    #[derive(Clone)]
    pub struct Helper;
    impl Helper {
        pub fn start(_on_event: Arc<dyn Fn(Value) + Send + Sync>) -> Helper {
            Helper
        }
        pub fn connected(&self) -> bool {
            false
        }
        pub async fn call(&self, _req: Value) -> Result<Value, String> {
            Err("The admin helper only exists on Windows.".into())
        }
    }
}
