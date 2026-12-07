//! Runs a command inside a pseudo-terminal so its questions ("Username:", "Password:")
//! can be shown and answered in the app, the same way the macOS app does.
//! Used by the app for normal commands and by the helper service for admin ones.

use portable_pty::{native_pty_system, Child, CommandBuilder, MasterPty, PtySize};
use serde::Serialize;
use std::collections::HashMap;
use std::io::{Read, Write};
use std::sync::{Arc, Mutex};

#[derive(Clone, Serialize, Debug)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum JobEvent {
    Out { job: String, data: String },
    Exit { job: String, code: i32 },
}

pub type Sink = Arc<dyn Fn(JobEvent) + Send + Sync>;

struct Running {
    writer: Box<dyn Write + Send>,
    child: Box<dyn Child + Send + Sync>,
    _master: Box<dyn MasterPty + Send>,
}

#[derive(Clone, Default)]
pub struct Jobs {
    inner: Arc<Mutex<HashMap<String, Running>>>,
    /// Last output of each job, so a reconnecting window can catch up.
    tail: Arc<Mutex<HashMap<String, String>>>,
}

impl Jobs {
    pub fn running(&self) -> Vec<String> {
        let mut m = self.inner.lock().unwrap();
        let mut done = vec![];
        for (k, r) in m.iter_mut() {
            if let Ok(Some(_)) = r.child.try_wait() {
                done.push(k.clone());
            }
        }
        for k in done {
            m.remove(&k);
        }
        m.keys().cloned().collect()
    }

    pub fn is_running(&self, id: &str) -> bool {
        self.running().iter().any(|k| k == id)
    }

    pub fn tail(&self, id: &str) -> String {
        self.tail.lock().unwrap().get(id).cloned().unwrap_or_default()
    }

    /// Starts `exe args` as job `id`. Output and exit go to `sink`.
    pub fn spawn(&self, id: &str, exe: &str, args: &[String], env: &[(String, String)], sink: Sink) -> Result<(), String> {
        if self.is_running(id) {
            return Err("Already running".into());
        }
        let pty = native_pty_system();
        let pair = pty
            .openpty(PtySize { rows: 40, cols: 160, pixel_width: 0, pixel_height: 0 })
            .map_err(|e| format!("Couldn't open a terminal: {e}"))?;
        let mut cmd = CommandBuilder::new(exe);
        for a in args {
            cmd.arg(a);
        }
        for (k, v) in env {
            cmd.env(k, v);
        }
        if let Some(home) = dirs::home_dir() {
            cmd.cwd(home);
        }
        let child = pair.slave.spawn_command(cmd).map_err(|e| format!("Couldn't start {exe}: {e}"))?;
        drop(pair.slave);
        let mut reader = pair.master.try_clone_reader().map_err(|e| e.to_string())?;
        let writer = pair.master.take_writer().map_err(|e| e.to_string())?;
        self.tail.lock().unwrap().insert(id.to_string(), String::new());
        self.inner.lock().unwrap().insert(
            id.to_string(),
            Running { writer, child, _master: pair.master },
        );

        let jobs = self.clone();
        let job = id.to_string();
        std::thread::spawn(move || {
            let mut buf = [0u8; 4096];
            let mut pending: Vec<u8> = vec![];
            loop {
                match reader.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        pending.extend_from_slice(&buf[..n]);
                        // keep incomplete UTF-8 sequences for the next read
                        let cut = match std::str::from_utf8(&pending) {
                            Ok(_) => pending.len(),
                            Err(e) => e.valid_up_to(),
                        };
                        if cut == 0 {
                            continue;
                        }
                        let text = clean(&String::from_utf8_lossy(&pending[..cut]));
                        pending.drain(..cut);
                        if text.is_empty() {
                            continue;
                        }
                        {
                            let mut t = jobs.tail.lock().unwrap();
                            let e = t.entry(job.clone()).or_default();
                            e.push_str(&text);
                            if e.len() > 20_000 {
                                let start = e.len() - 20_000;
                                let start = (start..e.len()).find(|i| e.is_char_boundary(*i)).unwrap_or(e.len());
                                *e = e[start..].to_string();
                            }
                        }
                        sink(JobEvent::Out { job: job.clone(), data: text });
                    }
                }
            }
            // wait for the process to finish and report its exit code
            let code = loop {
                let r = {
                    let mut m = jobs.inner.lock().unwrap();
                    match m.get_mut(&job) {
                        Some(r) => r.child.try_wait().ok().flatten().map(|s| s.exit_code() as i32),
                        None => Some(0),
                    }
                };
                if let Some(c) = r {
                    break c;
                }
                std::thread::sleep(std::time::Duration::from_millis(150));
            };
            jobs.inner.lock().unwrap().remove(&job);
            sink(JobEvent::Exit { job, code });
        });
        Ok(())
    }

    pub fn input(&self, id: &str, data: &str) -> Result<(), String> {
        let mut m = self.inner.lock().unwrap();
        let r = m.get_mut(id).ok_or("Not running")?;
        r.writer.write_all(data.as_bytes()).map_err(|e| e.to_string())?;
        r.writer.flush().map_err(|e| e.to_string())
    }

    /// Ctrl-C first (lets VPN clients clean up routes), then a hard stop after 4 s.
    pub fn stop(&self, id: &str) {
        let _ = self.input(id, "\u{3}");
        let jobs = self.clone();
        let id = id.to_string();
        std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_secs(4));
            if let Some(r) = jobs.inner.lock().unwrap().get_mut(&id) {
                let _ = r.child.kill();
            }
        });
    }
}

/// Drops terminal colour/cursor codes so log lines stay readable.
pub fn clean(s: &str) -> String {
    static RE: once_cell::sync::Lazy<regex::Regex> = once_cell::sync::Lazy::new(|| {
        regex::Regex::new(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(\x07|\x1b\\)|\x1b[()][A-Za-z0-9]|\x1b[=>]").unwrap()
    });
    RE.replace_all(s, "").replace('\u{8}', "")
}
