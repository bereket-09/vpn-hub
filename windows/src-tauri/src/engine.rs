//! What "connect", "disconnect", "status" and "install" mean for each connection type.
//! Types and their fields come from shared/templates.json; a VPN's settings are in its
//! `connect` block, e.g. {"type":"openconnect","url":"https://vpn.example.com","protocol":"anyconnect"}.
//!
//! Windows: drives each client's own command line (wireguard.exe, warp-cli.exe, netbird.exe,
//! openconnect.exe…). Steps that need admin rights go to the VPN Hub Helper service.
//! macOS (only for developing the UI): everything goes through mac/vpnctl.

use serde_json::Value;
#[allow(unused_imports)]
use serde_json::json;

pub enum Action {
    /// Run in a hidden terminal inside the app; questions show up in the app.
    Local { exe: String, args: Vec<String> },
    /// Ask the admin helper service to do it (OpenConnect, WireGuard tunnel services).
    Helper(Value),
    /// Open a web page, file or app, then report `note`.
    Open { target: String, note: String },
    /// Nothing to run, just tell the user.
    Message(String),
}

pub fn field(v: &Value, k: &str) -> String {
    v["connect"][k].as_str().unwrap_or("").trim().to_string()
}
pub fn kind(v: &Value) -> String {
    field(v, "type")
}
pub fn id(v: &Value) -> String {
    v["id"].as_str().unwrap_or("").to_string()
}

fn valid(re: &str, s: &str) -> bool {
    regex::Regex::new(re).map(|r| r.is_match(s)).unwrap_or(false)
}
pub fn valid_host(s: &str) -> bool {
    valid(r"^[A-Za-z0-9][A-Za-z0-9.-]{0,252}(:\d{1,5})?$", s)
}
pub fn valid_url(s: &str) -> bool {
    valid(r"^https://[A-Za-z0-9][A-Za-z0-9.-]{0,252}(:\d{1,5})?(/[A-Za-z0-9._~/%+=&?-]*)?$", s)
}
pub fn valid_name(s: &str) -> bool {
    valid(r"^[A-Za-z0-9_=+.-]{1,32}$", s)
}
pub fn valid_user(s: &str) -> bool {
    valid(r"^[A-Za-z0-9@._\\-]{0,64}$", s)
}
pub const PROTOCOLS: [&str; 6] = ["anyconnect", "pulse", "nc", "fortinet", "gp", "array"];

/// PowerShell single-quoted string.
pub fn ps_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "''"))
}

#[derive(Clone, Debug, Default, serde::Serialize, serde::Deserialize)]
pub struct Adapter {
    pub name: String,
    pub desc: String,
    pub ip: String,
    pub rx: f64,
    pub tx: f64,
}

// =====================================================================================
#[cfg(windows)]
mod platform {
    use super::*;
    use std::os::windows::process::CommandExt;
    use std::path::Path;
    use std::process::Command;
    const NO_WINDOW: u32 = 0x0800_0000;

    pub fn run(exe: &str, args: &[&str]) -> Option<String> {
        let o = Command::new(exe).args(args).creation_flags(NO_WINDOW).output().ok()?;
        let mut s = String::from_utf8_lossy(&o.stdout).to_string();
        s.push_str(&String::from_utf8_lossy(&o.stderr));
        Some(s)
    }

    /// First existing path from the template's windows.detect list.
    pub fn exe_for(kind: &str) -> Option<String> {
        let t = crate::store::template(kind)?;
        t["windows"]["detect"]
            .as_array()?
            .iter()
            .filter_map(|p| p.as_str())
            .map(crate::store::expand)
            .find(|p| Path::new(p).exists())
    }

    pub fn installed(kind: &str) -> bool {
        kind == "app" || exe_for(kind).is_some()
    }

    fn ps(script: String) -> Action {
        Action::Local {
            exe: "powershell.exe".into(),
            args: vec!["-NoProfile".into(), "-ExecutionPolicy".into(), "Bypass".into(), "-Command".into(), script],
        }
    }

    pub fn adapters() -> Vec<Adapter> {
        let script = "$ErrorActionPreference='SilentlyContinue'; Get-NetAdapter | Where-Object Status -eq 'Up' | ForEach-Object { $s = Get-NetAdapterStatistics -Name $_.Name; $ip = (Get-NetIPAddress -InterfaceIndex $_.ifIndex -AddressFamily IPv4).IPAddress -join ','; [pscustomobject]@{name=$_.Name; desc=$_.InterfaceDescription; ip=$ip; rx=[double]$s.ReceivedBytes; tx=[double]$s.SentBytes} } | ConvertTo-Json -Compress";
        let out = run("powershell.exe", &["-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", script]).unwrap_or_default();
        let v: Value = serde_json::from_str(out.trim()).unwrap_or(Value::Null);
        let list = match v {
            Value::Array(a) => a,
            Value::Object(_) => vec![v],
            _ => vec![],
        };
        list.into_iter().filter_map(|a| serde_json::from_value(a).ok()).collect()
    }

    /// Which network adapter belongs to this VPN (for its IP and traffic).
    pub fn adapter_for<'a>(v: &Value, ads: &'a [Adapter]) -> Option<&'a Adapter> {
        let d = |a: &Adapter, s: &str| a.desc.to_lowercase().contains(s) || a.name.to_lowercase().contains(s);
        match kind(v).as_str() {
            "wireguard" => ads.iter().find(|a| a.name.eq_ignore_ascii_case(&field(v, "tunnel"))),
            "warp" => ads.iter().find(|a| d(a, "cloudflare")),
            "netbird" => ads.iter().find(|a| a.name.eq_ignore_ascii_case("wt0") || d(a, "netbird")),
            "globalprotect" => ads.iter().find(|a| d(a, "pangp")),
            "openconnect" => ads.iter().find(|a| d(a, "openconnect")).or_else(|| ads.iter().find(|a| d(a, "wintun") && !d(a, "wireguard"))),
            _ => None,
        }
    }

    pub fn status(v: &Value, helper_jobs: &[String], ads: &[Adapter]) -> String {
        let k = kind(v);
        let name = crate::store::template(&k).and_then(|t| t["name"].as_str().map(String::from)).unwrap_or(k.clone());
        if k != "app" && !installed(&k) {
            return format!("{name} not installed");
        }
        match k.as_str() {
            "wireguard" => {
                let t = field(v, "tunnel");
                if !valid_name(&t) {
                    return "Not set up (no tunnel name)".into();
                }
                let s = run("sc.exe", &["query", &format!("WireGuardTunnel${t}")]).unwrap_or_default();
                if s.contains("RUNNING") { "Connected".into() }
                else if s.contains("START_PENDING") { "Connecting…".into() }
                else { "Disconnected".into() }
            }
            "warp" => {
                let w = exe_for("warp").unwrap_or_default();
                let s = run(&w, &["--accept-tos", "status"]).unwrap_or_default();
                if s.contains("Status update: Connected") { "Connected".into() }
                else if s.contains("Status update: Connecting") { "Connecting…".into() }
                else {
                    let team = field(v, "team");
                    if team.is_empty() { return "Disconnected".into(); }
                    let r = run(&w, &["--accept-tos", "registration", "show"]).unwrap_or_default().to_lowercase();
                    if r.contains(&team.to_lowercase()) || r.contains("organization") { "Disconnected".into() }
                    else { format!("Not enrolled (team {team})") }
                }
            }
            "openconnect" => {
                if field(v, "url").is_empty() { "Not set up (no gateway)".into() }
                else if helper_jobs.iter().any(|j| *j == id(v)) { "Connected".into() }
                else { "Disconnected".into() }
            }
            "globalprotect" => {
                if adapter_for(v, ads).map(|a| !a.ip.is_empty()).unwrap_or(false) { "Connected".into() }
                else if run("tasklist.exe", &["/FI", "IMAGENAME eq PanGPA.exe", "/NH"]).unwrap_or_default().contains("PanGPA") {
                    "App open (not connected)".into()
                } else { "Disconnected".into() }
            }
            "netbird" => {
                let nb = exe_for("netbird").unwrap_or_default();
                let s = run(&nb, &["status"]).unwrap_or_default();
                if s.contains("NeedsLogin") { "Disconnected (needs login)".into() }
                else if s.lines().any(|l| l.starts_with("Management: Connected")) { "Connected".into() }
                else if s.to_lowercase().contains("connect to daemon") { "NetBird service not running".into() }
                else { "Disconnected".into() }
            }
            "app" => {
                let p = process_name(v);
                if p.is_empty() { return "Not set up (no app)".into(); }
                let s = run("tasklist.exe", &["/FI", &format!("IMAGENAME eq {p}"), "/NH"]).unwrap_or_default();
                if s.to_lowercase().contains(&p.to_lowercase()) { "App open".into() } else { "App closed".into() }
            }
            other => format!("Unknown type {other}"),
        }
    }

    fn process_name(v: &Value) -> String {
        let p = field(v, "process");
        let p = if p.is_empty() { field(v, "app") } else { p };
        let base = Path::new(&p).file_name().map(|s| s.to_string_lossy().to_string()).unwrap_or(p);
        if base.is_empty() || base.to_lowercase().ends_with(".exe") { base } else { format!("{base}.exe") }
    }

    pub fn up(v: &Value) -> Result<Action, String> {
        let k = kind(v);
        if k != "app" && !installed(&k) {
            return Err("This VPN's client isn't installed yet. Open Set up → Install.".into());
        }
        match k.as_str() {
            "wireguard" => {
                let t = field(v, "tunnel");
                if !valid_name(&t) { return Err("Set a tunnel name (letters, digits, - _ .) in Edit.".into()); }
                Ok(Action::Helper(json!({"op": "wg_up", "tunnel": t, "config": field(v, "config")})))
            }
            "warp" => {
                let w = exe_for("warp").unwrap();
                let team = field(v, "team");
                let mut s = String::new();
                if !team.is_empty() && status(v, &[], &[]).starts_with("Not enrolled") {
                    if !valid_name(&team) { return Err("The team name has odd characters.".into()); }
                    s.push_str(&format!("Write-Output 'First time: enrol in Cloudflare Zero Trust team {team}. Sign in in the browser that opens.'; & {} --accept-tos registration new {}; Read-Host 'Press Enter once the browser says you are enrolled' | Out-Null; ", ps_quote(&w), ps_quote(&team)));
                }
                s.push_str(&format!("& {w} --accept-tos connect; Start-Sleep 3; & {w} --accept-tos status", w = ps_quote(&w)));
                Ok(ps(s))
            }
            "openconnect" => {
                let (url, proto, user) = (field(v, "url"), field(v, "protocol"), field(v, "user"));
                if !valid_url(&url) { return Err("Set the gateway as https://host/path in Edit.".into()); }
                let proto = if proto.is_empty() { "anyconnect".to_string() } else { proto };
                if !PROTOCOLS.contains(&proto.as_str()) { return Err(format!("Unknown protocol {proto}")); }
                if !valid_user(&user) { return Err("The username has odd characters.".into()); }
                Ok(Action::Helper(json!({"op": "openconnect", "job": id(v), "url": url, "protocol": proto, "user": user})))
            }
            "globalprotect" => {
                let portal = field(v, "portal");
                if !valid_host(&portal) { return Err("Set the portal (e.g. vpn.example.com) in Edit.".into()); }
                let gp = exe_for("globalprotect").unwrap();
                Ok(ps(format!(
                    "$k='HKCU:\\Software\\Palo Alto Networks\\GlobalProtect\\Settings'; New-Item -Path $k -Force | Out-Null; Set-ItemProperty -Path $k -Name LastUrl -Value {p}; Start-Process {g}; Write-Output 'Opened GlobalProtect on {portal}. Sign in in its window.'",
                    p = ps_quote(&portal), g = ps_quote(&gp)
                )))
            }
            "netbird" => {
                let nb = exe_for("netbird").unwrap();
                let m = field(v, "management");
                let mut args = vec!["up".to_string()];
                if !m.is_empty() {
                    if !valid_url(&m) { return Err("The management URL should look like https://netbird.example.com:443".into()); }
                    args.push("--management-url".into());
                    args.push(m);
                }
                Ok(Action::Local { exe: nb, args })
            }
            "app" => {
                let a = crate::store::expand(&field(v, "app"));
                if !Path::new(&a).exists() { return Err(format!("Can't find {a}. Set the app's .exe path in Edit.")); }
                Ok(Action::Open { target: a.clone(), note: format!("Opened {}. Sign in there; VPN Hub shows it as on while it runs.", process_name(v)) })
            }
            other => Err(format!("Unknown type {other}")),
        }
    }

    pub fn down(v: &Value) -> Result<Action, String> {
        match kind(v).as_str() {
            "wireguard" => Ok(Action::Helper(json!({"op": "wg_down", "tunnel": field(v, "tunnel")}))),
            "warp" => Ok(Action::Local { exe: exe_for("warp").unwrap_or_default(), args: vec!["--accept-tos".into(), "disconnect".into()] }),
            "openconnect" => Ok(Action::Helper(json!({"op": "stop", "job": id(v)}))),
            "globalprotect" => Ok(Action::Message("GlobalProtect disconnects from its own window: click its globe icon in the taskbar, then Disconnect.".into())),
            "netbird" => Ok(Action::Local { exe: exe_for("netbird").unwrap_or_default(), args: vec!["down".into()] }),
            "app" => {
                let p = process_name(v);
                Ok(Action::Local { exe: "taskkill.exe".into(), args: vec!["/IM".into(), p] })
            }
            other => Err(format!("Unknown type {other}")),
        }
    }

    pub fn install(kind: &str, fields: &Value) -> Result<Action, String> {
        let t = crate::store::template(kind).ok_or("Unknown client type")?;
        let inst = &t["windows"]["install"];
        let note = inst["note"].as_str().unwrap_or("").to_string();
        match inst["kind"].as_str().unwrap_or("") {
            "winget" => {
                let pkg = inst["id"].as_str().unwrap_or("");
                Ok(Action::Local {
                    exe: "winget.exe".into(),
                    args: ["install", "--id", pkg, "-e", "--silent", "--accept-package-agreements", "--accept-source-agreements"]
                        .iter().map(|s| s.to_string()).collect(),
                })
            }
            "page" => Ok(Action::Open { target: inst["url"].as_str().unwrap_or("").into(), note }),
            "portal" => {
                let portal = fields["portal"].as_str().unwrap_or("").trim().trim_start_matches("https://").split('/').next().unwrap_or("").to_string();
                if !valid_host(&portal) { return Err("Enter your GlobalProtect portal first (e.g. vpn.example.com).".into()); }
                let url = format!("https://{portal}{}", inst["path"].as_str().unwrap_or(""));
                let page = format!("https://{portal}{}", inst["page"].as_str().unwrap_or(""));
                Ok(ps(format!(
                    "$f = Join-Path $env:TEMP 'GlobalProtect64.msi'; Write-Output 'Downloading GlobalProtect from {portal}...'; try {{ Invoke-WebRequest -UseBasicParsing -Uri {u} -OutFile $f; Write-Output 'Installing (Windows asks for permission)...'; Start-Process msiexec.exe -ArgumentList '/i', $f, '/passive' -Verb RunAs -Wait; Write-Output 'GlobalProtect installed.' }} catch {{ Write-Output 'That portal does not offer a direct download. Opening its download page.'; Start-Process {pg} }}",
                    u = ps_quote(&url), pg = ps_quote(&page)
                )))
            }
            "file" => {
                let f = fields["file"].as_str().unwrap_or("");
                if f.is_empty() || !Path::new(f).exists() { return Err("Choose the installer file first.".into()); }
                Ok(ps(format!("Write-Output 'Running the installer...'; Start-Process -FilePath {} -Verb RunAs -Wait; Write-Output 'Installer finished.'", ps_quote(f))))
            }
            other => Err(format!("No installer for {other}")),
        }
    }
}

// =====================================================================================
// macOS / Linux: development only. Everything goes through mac/vpnctl so the UI can be
// built and tested on a Mac with real connections.
#[cfg(not(windows))]
mod platform {
    use super::*;
    use std::path::Path;
    use std::process::Command;

    fn vpnctl() -> String {
        std::env::var("VPNHUB_VPNCTL").unwrap_or_else(|_| concat!(env!("CARGO_MANIFEST_DIR"), "/../../mac/vpnctl").to_string())
    }

    pub fn spec(v: &Value) -> String {
        let mut s = format!("{}|{}", id(v), kind(v));
        if let Some(o) = v["connect"].as_object() {
            for (k, x) in o {
                if k != "type" {
                    if let Some(x) = x.as_str() {
                        s.push_str(&format!("|{k}={}", x.replace('|', "")));
                    }
                }
            }
        }
        s
    }

    pub fn installed(kind: &str) -> bool {
        let Some(t) = crate::store::template(kind) else { return false };
        let list = t["mac"]["detect"].as_array().cloned().unwrap_or_default();
        list.is_empty() || list.iter().filter_map(|p| p.as_str()).any(|p| Path::new(p).exists())
    }

    pub fn adapters() -> Vec<Adapter> {
        vec![]
    }
    pub fn adapter_for<'a>(_v: &Value, _ads: &'a [Adapter]) -> Option<&'a Adapter> {
        None
    }

    pub fn status_many(vs: &[Value]) -> Vec<(String, String)> {
        let specs: Vec<String> = vs.iter().filter(|v| !kind(v).is_empty()).map(spec).collect();
        if specs.is_empty() {
            return vec![];
        }
        let out = Command::new("/bin/bash").arg(vpnctl()).arg("status").args(&specs).output();
        let text = out.map(|o| String::from_utf8_lossy(&o.stdout).to_string()).unwrap_or_default();
        text.lines()
            .filter_map(|l| l.split_once(' ').map(|(a, b)| (a.to_string(), b.trim().to_string())))
            .collect()
    }

    pub fn status(v: &Value, _j: &[String], _a: &[Adapter]) -> String {
        status_many(std::slice::from_ref(v)).into_iter().next().map(|x| x.1).unwrap_or_default()
    }

    fn sh(args: Vec<String>) -> Action {
        let mut a = vec![vpnctl()];
        a.extend(args);
        Action::Local { exe: "/bin/bash".into(), args: a }
    }
    pub fn up(v: &Value) -> Result<Action, String> {
        Ok(sh(vec!["up".into(), spec(v)]))
    }
    pub fn down(v: &Value) -> Result<Action, String> {
        Ok(sh(vec!["down".into(), spec(v)]))
    }
    pub fn install(kind: &str, fields: &Value) -> Result<Action, String> {
        let mut a = vec!["install".to_string(), kind.to_string()];
        if let Some(o) = fields.as_object() {
            for (k, x) in o {
                if let Some(x) = x.as_str() {
                    a.push(format!("{k}={x}"));
                }
            }
        }
        Ok(sh(a))
    }
}

pub use platform::*;

/// Status of every VPN that has a connection type.
pub fn status_all(vs: &[Value], helper_jobs: &[String], ads: &[Adapter]) -> Vec<(String, String)> {
    #[cfg(not(windows))]
    {
        let _ = (helper_jobs, ads);
        return platform::status_many(vs);
    }
    #[cfg(windows)]
    {
        vs.iter().filter(|v| !kind(v).is_empty()).map(|v| (id(v), status(v, helper_jobs, ads))).collect()
    }
}
