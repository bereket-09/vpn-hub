// VPN Hub for Windows (also runs on macOS for development).
// The window is plain HTML/JS in ../ui; this file is the bridge to the system:
// connections (engine.rs), jobs in a hidden terminal (job.rs), the admin helper
// service (helper.rs), files (store.rs), tray menu, notifications and login item.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod engine;
mod helper;
mod job;
mod store;

use engine::Action;
use helper::client::Helper;
use job::{JobEvent, Jobs, Sink};
use serde_json::{json, Value};
use std::sync::Arc;
use tauri::menu::{Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Emitter, Manager, State, WindowEvent};
use tauri_plugin_autostart::ManagerExt as _;
use tauri_plugin_dialog::DialogExt;
use tauri_plugin_notification::NotificationExt;
use tauri_plugin_opener::OpenerExt;

struct App {
    jobs: Jobs,
    helper: Helper,
}

fn sink(app: &AppHandle) -> Sink {
    let app = app.clone();
    Arc::new(move |e: JobEvent| {
        let _ = app.emit("job", &e);
    })
}

fn say(app: &AppHandle, job: &str, text: &str, code: i32) {
    let _ = app.emit("job", JobEvent::Out { job: job.into(), data: format!("{text}\n") });
    let _ = app.emit("job", JobEvent::Exit { job: job.into(), code });
}

fn show(app: &AppHandle) {
    if let Some(w) = app.get_webview_window("main") {
        let _ = w.show();
        let _ = w.unminimize();
        let _ = w.set_focus();
    }
}

// ---------------------------------------------------------------- commands

#[tauri::command]
fn boot(app: AppHandle, state: State<App>) -> Value {
    let first = store::read("vpns.json").is_none();
    json!({
        "vpns": store::vpns(),
        "templates": store::templates(),
        "landmask": store::LANDMASK,
        "platform": if cfg!(windows) { "windows" } else { "mac" },
        "version": app.package_info().version.to_string(),
        "dataDir": store::dir().to_string_lossy(),
        "firstRun": first,
        "helper": state.helper.connected(),
        "prefs": store::read("prefs.json").and_then(|s| serde_json::from_str::<Value>(&s).ok()).unwrap_or(json!({})),
        "history": store::read("history.json").and_then(|s| serde_json::from_str::<Value>(&s).ok()).unwrap_or(json!([])),
        "autostart": app.autolaunch().is_enabled().unwrap_or(false),
    })
}

#[tauri::command]
fn save_vpns(vpns: Value) -> Result<(), String> {
    store::save_vpns(&vpns)
}

#[tauri::command]
fn write_file(name: String, text: String) -> Result<(), String> {
    match name.as_str() {
        "prefs.json" | "history.json" | "status.json" => store::write(&name, &text),
        _ => Err("Not allowed".into()),
    }
}

#[tauri::command]
fn read_log(id: String) -> Value {
    store::read_log(&id).and_then(|s| serde_json::from_str(&s).ok()).unwrap_or(json!([]))
}

#[tauri::command]
fn write_log(id: String, lines: Value) -> Result<(), String> {
    store::write_log(&id, &lines.to_string())
}

/// Status of every VPN plus the network adapters behind them (IP, bytes).
#[tauri::command]
async fn status(vpns: Value, state: State<'_, App>) -> Result<Value, String> {
    let helper_jobs: Vec<String> = match state.helper.call(json!({"op": "jobs"})).await {
        Ok(v) => serde_json::from_value(v["jobs"].clone()).unwrap_or_default(),
        Err(_) => vec![],
    };
    let connected = state.helper.connected();
    let list = vpns.as_array().cloned().unwrap_or_default();
    let out = tauri::async_runtime::spawn_blocking(move || {
        let ads = engine::adapters();
        let st = engine::status_all(&list, &helper_jobs, &ads);
        let mut tunnels = serde_json::Map::new();
        for v in &list {
            if let Some(a) = engine::adapter_for(v, &ads) {
                tunnels.insert(engine::id(v), json!({"iface": a.name, "ip": a.ip.split(',').next().unwrap_or(""), "rx": a.rx, "tx": a.tx}));
            }
        }
        json!({ "status": st.into_iter().map(|(k, v)| (k, Value::String(v))).collect::<serde_json::Map<String, Value>>(), "tunnels": tunnels })
    })
    .await
    .map_err(|e| e.to_string())?;
    let mut out = out;
    out["helper"] = json!(connected);
    Ok(out)
}

/// Milliseconds to reach host (TCP port, or ping when port is 0); -1 = no reply.
#[tauri::command]
async fn probe(host: String, port: u16) -> i64 {
    if !engine::valid_host(&host) {
        return -1;
    }
    tauri::async_runtime::spawn_blocking(move || {
        let start = std::time::Instant::now();
        if port == 0 {
            #[cfg(windows)]
            let args = ["-n", "1", "-w", "2000"];
            #[cfg(not(windows))]
            let args = ["-c", "1", "-t", "2"];
            let mut c = std::process::Command::new("ping");
            c.args(args).arg(&host);
            #[cfg(windows)]
            {
                use std::os::windows::process::CommandExt;
                c.creation_flags(0x0800_0000);
            }
            let Ok(o) = c.output() else { return -1 };
            let s = String::from_utf8_lossy(&o.stdout);
            if !o.status.success() {
                return -1;
            }
            let re = regex::Regex::new(r"time[=<]([\d.]+)").unwrap();
            re.captures(&s).and_then(|c| c[1].parse::<f64>().ok()).map(|v| v.round() as i64).unwrap_or(start.elapsed().as_millis() as i64)
        } else {
            use std::net::ToSocketAddrs;
            let Some(addr) = (host.as_str(), port).to_socket_addrs().ok().and_then(|mut a| a.next()) else { return -1 };
            match std::net::TcpStream::connect_timeout(&addr, std::time::Duration::from_secs(3)) {
                Ok(_) => start.elapsed().as_millis() as i64,
                Err(_) => -1,
            }
        }
    })
    .await
    .unwrap_or(-1)
}

#[tauri::command]
fn detect(kind: String) -> bool {
    engine::installed(&kind)
}

/// Connect / disconnect a VPN, or install a client. Output arrives as "job" events.
#[tauri::command]
async fn start(app: AppHandle, state: State<'_, App>, job: String, action: String, vpn: Value, fields: Value) -> Result<String, String> {
    let act = match action.as_str() {
        "up" => engine::up(&vpn)?,
        "down" => engine::down(&vpn)?,
        "install" => engine::install(vpn.as_str().unwrap_or(""), &fields)?,
        _ => return Err("Unknown action".into()),
    };
    match act {
        Action::Local { exe, args } => {
            state.jobs.spawn(&job, &exe, &args, &[], sink(&app))?;
            Ok("started".into())
        }
        Action::Helper(req) => {
            let streaming = req["op"] == "openconnect";
            match state.helper.call(req).await {
                Ok(v) => {
                    if !streaming {
                        say(&app, &job, v["msg"].as_str().unwrap_or("Done."), 0);
                    }
                    Ok(if streaming { "helper".into() } else { "done".into() })
                }
                Err(e) => {
                    say(&app, &job, &e, 1);
                    Ok("failed".into())
                }
            }
        }
        Action::Open { target, note } => {
            let r = if target.starts_with("http") { app.opener().open_url(&target, None::<&str>) } else { app.opener().open_path(&target, None::<&str>) };
            match r {
                Ok(_) => say(&app, &job, &note, 0),
                Err(e) => say(&app, &job, &format!("Couldn't open {target}: {e}"), 1),
            }
            Ok("done".into())
        }
        Action::Message(m) => {
            say(&app, &job, &m, 0);
            Ok("done".into())
        }
    }
}

#[tauri::command]
async fn input(state: State<'_, App>, job: String, data: String) -> Result<(), String> {
    if state.jobs.is_running(&job) {
        return state.jobs.input(&job, &data);
    }
    state.helper.call(json!({"op": "input", "job": job, "data": data})).await.map(|_| ())
}

#[tauri::command]
async fn stop(state: State<'_, App>, job: String) -> Result<(), String> {
    if state.jobs.is_running(&job) {
        state.jobs.stop(&job);
        return Ok(());
    }
    state.helper.call(json!({"op": "stop", "job": job})).await.map(|_| ())
}

#[tauri::command]
async fn pick_file(app: AppHandle, title: String, exts: Vec<String>) -> Option<String> {
    let exts: Vec<&str> = exts.iter().map(|s| s.as_str()).collect();
    let mut d = app.dialog().file().set_title(&title);
    if !exts.is_empty() {
        d = d.add_filter("Files", &exts);
    }
    let f = tauri::async_runtime::spawn_blocking(move || d.blocking_pick_file()).await.ok()??;
    f.into_path().ok().map(|p| p.to_string_lossy().to_string())
}

#[tauri::command]
fn read_text(path: String) -> Result<String, String> {
    let m = std::fs::metadata(&path).map_err(|e| e.to_string())?;
    if m.len() > 2 * 1024 * 1024 {
        return Err("File too large".into());
    }
    std::fs::read_to_string(&path).map_err(|e| e.to_string())
}

#[tauri::command]
async fn save_as(app: AppHandle, name: String, text: String) -> Result<Option<String>, String> {
    let d = app.dialog().file().set_file_name(&name).add_filter("VPN Hub profile", &["vpnhub"]);
    let f = tauri::async_runtime::spawn_blocking(move || d.blocking_save_file()).await.map_err(|e| e.to_string())?;
    let Some(f) = f else { return Ok(None) };
    let p = f.into_path().map_err(|e| e.to_string())?;
    std::fs::write(&p, text).map_err(|e| e.to_string())?;
    Ok(Some(p.to_string_lossy().to_string()))
}

#[tauri::command]
fn open(app: AppHandle, target: String) -> Result<(), String> {
    if target.starts_with("https://") || target.starts_with("http://") || target.starts_with("mailto:") {
        app.opener().open_url(&target, None::<&str>).map_err(|e| e.to_string())
    } else {
        Err("Only web links can be opened".into())
    }
}

#[tauri::command]
fn notify(app: AppHandle, title: String, body: String) {
    let _ = app.notification().builder().title(title).body(body).show();
}

#[tauri::command]
fn set_autostart(app: AppHandle, on: bool) -> Result<bool, String> {
    let a = app.autolaunch();
    if on { a.enable() } else { a.disable() }.map_err(|e| e.to_string())?;
    Ok(a.is_enabled().unwrap_or(on))
}

#[tauri::command]
fn update_tray(app: AppHandle, items: Value) -> Result<(), String> {
    let menu = tray_menu(&app, &items).map_err(|e| e.to_string())?;
    if let Some(t) = app.tray_by_id("main") {
        t.set_menu(Some(menu)).map_err(|e| e.to_string())?;
        let on = items.as_array().map(|a| a.iter().filter(|i| i["on"] == true).count()).unwrap_or(0);
        let _ = t.set_tooltip(Some(if on == 0 { "VPN Hub: no VPN connected".to_string() } else { format!("VPN Hub: {on} connected") }));
    }
    Ok(())
}

#[tauri::command]
fn show_window(app: AppHandle) {
    show(&app);
}

#[tauri::command]
fn quit(app: AppHandle) {
    app.exit(0);
}

// ---------------------------------------------------------------- tray

fn tray_menu(app: &AppHandle, items: &Value) -> tauri::Result<Menu<tauri::Wry>> {
    let menu = Menu::new(app)?;
    menu.append(&MenuItem::with_id(app, "open", "Open VPN Hub", true, None::<&str>)?)?;
    menu.append(&PredefinedMenuItem::separator(app)?)?;
    let mut any_on = false;
    for i in items.as_array().cloned().unwrap_or_default() {
        let id = i["id"].as_str().unwrap_or("");
        let on = i["on"] == true;
        any_on |= on;
        let label = format!("{}  {}", if on { "●" } else { "○" }, i["name"].as_str().unwrap_or(id));
        menu.append(&MenuItem::with_id(app, format!("toggle:{id}"), label, true, None::<&str>)?)?;
    }
    menu.append(&PredefinedMenuItem::separator(app)?)?;
    menu.append(&MenuItem::with_id(app, "disconnect-all", "Disconnect all", any_on, None::<&str>)?)?;
    menu.append(&MenuItem::with_id(app, "quit", "Quit VPN Hub", true, None::<&str>)?)?;
    Ok(menu)
}

// ---------------------------------------------------------------- main

fn main() {
    let args: Vec<String> = std::env::args().collect();
    #[cfg(windows)]
    {
        if args.iter().any(|a| a == "--helper-service") {
            helper::server::run_service();
            return;
        }
        if args.iter().any(|a| a == "--helper") {
            helper::server::run_console();
            return;
        }
    }
    let hidden = args.iter().any(|a| a == "--hidden");

    tauri::Builder::default()
        .plugin(tauri_plugin_single_instance::init(|app, _argv, _cwd| show(app)))
        .plugin(tauri_plugin_notification::init())
        .plugin(tauri_plugin_autostart::init(tauri_plugin_autostart::MacosLauncher::LaunchAgent, Some(vec!["--hidden"])))
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_opener::init())
        .setup(move |app| {
            let handle = app.handle().clone();
            let h2 = handle.clone();
            let helper = Helper::start(Arc::new(move |v: Value| {
                let _ = h2.emit("job", v);
            }));
            app.manage(App { jobs: Jobs::default(), helper });

            let menu = tray_menu(&handle, &json!([]))?;
            TrayIconBuilder::with_id("main")
                .icon(app.default_window_icon().cloned().expect("icon"))
                .tooltip("VPN Hub")
                .menu(&menu)
                .show_menu_on_left_click(false)
                .on_menu_event(|app, e| match e.id().as_ref() {
                    "open" => show(app),
                    "quit" => app.exit(0),
                    other => {
                        let _ = app.emit("tray", other.to_string());
                    }
                })
                .on_tray_icon_event(|tray, e| {
                    if let TrayIconEvent::Click { button: MouseButton::Left, button_state: MouseButtonState::Up, .. } = e {
                        show(tray.app_handle());
                    }
                })
                .build(app)?;

            if !hidden {
                show(&handle);
            }
            Ok(())
        })
        .on_window_event(|w, e| {
            // closing the window keeps VPN Hub in the tray (connections keep being watched)
            if let WindowEvent::CloseRequested { api, .. } = e {
                api.prevent_close();
                let _ = w.hide();
            }
        })
        .invoke_handler(tauri::generate_handler![
            boot, save_vpns, write_file, read_log, write_log, status, probe, detect, start, input, stop,
            pick_file, read_text, save_as, open, notify, set_autostart, update_tray, show_window, quit
        ])
        .run(context())
        .expect("error while running VPN Hub");
}

#[cfg(not(vpnhub_typecheck))]
fn context() -> tauri::Context<tauri::Wry> {
    tauri::generate_context!()
}
// Cross-checking the Windows build from a Mac can't embed the app context; real builds never use this.
#[cfg(vpnhub_typecheck)]
fn context() -> tauri::Context<tauri::Wry> {
    unimplemented!()
}
