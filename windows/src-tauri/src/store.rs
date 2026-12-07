//! Files VPN Hub keeps, same names and format as the macOS app:
//! vpns.json (your connections), history.json, logs/<id>.json, status.json.
//! Windows: %APPDATA%\VPN Hub   macOS (dev runs): ~/Library/Application Support/VPN Hub (scratch copy)

use serde_json::Value;
use std::fs;
use std::path::PathBuf;

pub const TEMPLATES: &str = include_str!("../../../shared/templates.json");
pub const LANDMASK: &str = include_str!("../../../shared/landmask.txt");

pub fn dir() -> PathBuf {
    let d = std::env::var("VPNHUB_DATA_DIR")
        .ok()
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            let base = dirs::config_dir().unwrap_or_else(std::env::temp_dir);
            if cfg!(windows) { base.join("VPN Hub") } else { base.join("VPN Hub (Windows dev)") }
        });
    let _ = fs::create_dir_all(d.join("logs"));
    d
}

fn file(name: &str) -> Result<PathBuf, String> {
    // only plain names inside the data folder (no paths from the UI)
    let ok = !name.is_empty()
        && name.len() < 80
        && name.chars().all(|c| c.is_ascii_alphanumeric() || "._-".contains(c))
        && !name.starts_with('.');
    if !ok {
        return Err(format!("Bad file name {name}"));
    }
    Ok(dir().join(name))
}

pub fn read(name: &str) -> Option<String> {
    fs::read_to_string(file(name).ok()?).ok()
}

pub fn write(name: &str, text: &str) -> Result<(), String> {
    let p = file(name)?;
    let tmp = p.with_extension("tmp");
    fs::write(&tmp, text).map_err(|e| e.to_string())?;
    fs::rename(&tmp, &p).map_err(|e| e.to_string())
}

pub fn read_log(id: &str) -> Option<String> {
    let safe: String = id.chars().filter(|c| c.is_ascii_alphanumeric() || "_-".contains(*c)).collect();
    fs::read_to_string(dir().join("logs").join(format!("{safe}.json"))).ok()
}

pub fn write_log(id: &str, text: &str) -> Result<(), String> {
    let safe: String = id.chars().filter(|c| c.is_ascii_alphanumeric() || "_-".contains(*c)).collect();
    if safe.is_empty() {
        return Err("Bad id".into());
    }
    fs::write(dir().join("logs").join(format!("{safe}.json")), text).map_err(|e| e.to_string())
}

pub fn vpns() -> Value {
    read("vpns.json")
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .filter(|v| v.is_array())
        .unwrap_or_else(|| Value::Array(vec![]))
}

pub fn save_vpns(v: &Value) -> Result<(), String> {
    if !v.is_array() {
        return Err("Expected a list of VPNs".into());
    }
    if let Some(old) = read("vpns.json") {
        let _ = write("vpns.backup.json", &old);
    }
    write("vpns.json", &serde_json::to_string_pretty(v).map_err(|e| e.to_string())?)
}

pub fn templates() -> Value {
    serde_json::from_str(TEMPLATES).unwrap_or(Value::Null)
}

pub fn template(kind: &str) -> Option<Value> {
    templates()["types"].as_array()?.iter().find(|t| t["id"] == kind).cloned()
}

/// Expands %VAR% in a Windows path.
pub fn expand(p: &str) -> String {
    let re = regex::Regex::new(r"%([A-Za-z0-9_()]+)%").unwrap();
    re.replace_all(p, |c: &regex::Captures| std::env::var(&c[1]).unwrap_or_default()).to_string()
}
