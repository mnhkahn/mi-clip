//! Optional local diagnostic logging controlled from the status panel.
//! Never log credentials, tokens, device secrets, or clipboard contents.
use std::{
    fs::{self, OpenOptions},
    io::Write,
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::{
        Mutex,
        atomic::{AtomicU8, Ordering},
    },
    time::{SystemTime, UNIX_EPOCH},
};

const MAX_LOG_BYTES: u64 = 512 * 1024;
const UNSET: u8 = 0;
const OFF: u8 = 1;
const ON: u8 = 2;

static FILE_ENABLED: AtomicU8 = AtomicU8::new(UNSET);
static LOG_LOCK: Mutex<()> = Mutex::new(());

fn support_dir() -> Option<PathBuf> {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .map(|home| home.join("Library/Application Support/MiClip"))
}

fn preference_path() -> Option<PathBuf> {
    support_dir().map(|dir| dir.join("diagnostics-log"))
}

pub fn log_path() -> Option<PathBuf> {
    support_dir().map(|dir| dir.join("mi-clip.log"))
}

fn load_enabled_from(path: &Path) -> bool {
    fs::read_to_string(path)
        .map(|value| matches!(value.trim(), "1" | "on" | "true"))
        .unwrap_or(false)
}

pub fn file_enabled() -> bool {
    match FILE_ENABLED.load(Ordering::Acquire) {
        ON => true,
        OFF => false,
        _ => {
            let enabled = preference_path().as_deref().is_some_and(load_enabled_from);
            FILE_ENABLED.store(if enabled { ON } else { OFF }, Ordering::Release);
            enabled
        }
    }
}

pub fn console_enabled() -> bool {
    std::env::var_os("MICLIP_DIAGNOSTICS").is_some()
}

pub fn active() -> bool {
    file_enabled() || console_enabled()
}

pub fn set_file_enabled(enabled: bool) -> anyhow::Result<()> {
    let path = preference_path().ok_or_else(|| anyhow::anyhow!("Home directory unavailable"))?;
    save_preference(&path, enabled)?;
    FILE_ENABLED.store(if enabled { ON } else { OFF }, Ordering::Release);
    if enabled {
        log(&format!(
            "Diagnostic logging enabled (Mi Clip v{})",
            env!("CARGO_PKG_VERSION")
        ));
    }
    Ok(())
}

fn save_preference(path: &Path, enabled: bool) -> anyhow::Result<()> {
    if let Some(parent) = path.parent() {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(parent)?;
    }
    crate::private::save(path, if enabled { b"on\n" } else { b"off\n" })
}

fn append_to(path: &Path, line: &str) {
    let _guard = LOG_LOCK.lock().unwrap();
    if let Some(parent) = path.parent() {
        let _ = fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(parent);
    }
    if fs::metadata(path).is_ok_and(|meta| meta.len() >= MAX_LOG_BYTES) {
        let rotated = path.with_extension("log.1");
        let _ = fs::rename(path, rotated);
    }
    let timestamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    if let Ok(mut file) = OpenOptions::new()
        .create(true)
        .append(true)
        .mode(0o600)
        .open(path)
    {
        let _ = writeln!(file, "[{timestamp}] {line}");
    }
}

pub fn log(message: &str) {
    if console_enabled() {
        println!("{message}");
    }
    if file_enabled() {
        if let Some(path) = log_path() {
            append_to(&path, message);
        }
    }
}

pub fn reveal_log() {
    let Some(path) = log_path() else {
        return;
    };
    let target = if path.exists() {
        path
    } else if let Some(parent) = path.parent() {
        let _ = fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(parent);
        parent.to_path_buf()
    } else {
        return;
    };
    let _ = std::process::Command::new("/usr/bin/open")
        .args(["-R"])
        .arg(target)
        .spawn();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preference_defaults_off_and_round_trips() {
        let root = std::env::temp_dir().join(format!(
            "miclip-diag-pref-{:016x}",
            u64::from_ne_bytes(crate::private::random().unwrap())
        ));
        let pref = root.join("diagnostics-log");
        assert!(!load_enabled_from(&pref));
        save_preference(&pref, true).unwrap();
        assert!(load_enabled_from(&pref));
        save_preference(&pref, false).unwrap();
        assert!(!load_enabled_from(&pref));
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn log_appends_and_rotates_past_limit() {
        let root = std::env::temp_dir().join(format!(
            "miclip-diag-log-{:016x}",
            u64::from_ne_bytes(crate::private::random().unwrap())
        ));
        let log = root.join("mi-clip.log");
        append_to(&log, "first line");
        assert!(fs::read_to_string(&log).unwrap().contains("first line"));
        fs::write(&log, vec![b'x'; MAX_LOG_BYTES as usize]).unwrap();
        append_to(&log, "after rotation");
        assert!(root.join("mi-clip.log.1").exists());
        let content = fs::read_to_string(&log).unwrap();
        assert!(content.contains("after rotation"));
        assert!(content.len() < 1024);
        fs::remove_dir_all(root).unwrap();
    }
}
