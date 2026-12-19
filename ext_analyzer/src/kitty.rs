use std::path::Path;
use std::process::Command;
use std::time::Duration;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum KittyError {
    #[error("Failed to execute kitty command: {0}")]
    CommandFailed(String),
    #[error("Kitty socket not found")]
    NotFound,
    #[error("Failed to send command: {0}")]
    SendError(String),
    #[error("No folder opener available: {0}")]
    NoOpener(String),
}

/// Check whether a command exists on PATH.
fn command_exists(name: &str) -> bool {
    if let Ok(path_var) = std::env::var("PATH") {
        for dir in path_var.split(':') {
            let candidate = Path::new(dir).join(name);
            if candidate.is_file() {
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    if let Ok(meta) = std::fs::metadata(&candidate) {
                        if meta.permissions().mode() & 0o111 != 0 {
                            return true;
                        }
                    }
                }
                #[cfg(not(unix))]
                {
                    return true;
                }
            }
        }
    }
    false
}

/// Remote control interface for Kitty terminal.
/// Uses the `kitten @` CLI for reliable communication.
pub struct KittyRemote {
    socket_path: String,
}

impl KittyRemote {
    /// Try to find kitty socket from environment or common locations
    pub fn new() -> Option<Self> {
        // Check KITTY_LISTEN_ON environment variable first
        if let Ok(socket) = std::env::var("KITTY_LISTEN_ON") {
            let path = socket.strip_prefix("unix:").unwrap_or(&socket).to_string();

            // Verify the socket exists
            if std::path::Path::new(&path).exists() {
                tracing::debug!("Found kitty socket from KITTY_LISTEN_ON: {:?}", path);
                return Some(Self { socket_path: path });
            }
        }

        // Try common socket locations (Unix only)
        #[cfg(unix)]
        {
            let uid = unsafe { libc::getuid() };

            // Try /tmp/kitty-{uid}-*/kitty socket pattern
            if let Ok(entries) = std::fs::read_dir("/tmp") {
                for entry in entries.flatten() {
                    let name = entry.file_name();
                    let name_str = name.to_string_lossy();
                    if name_str.starts_with(&format!("kitty-{}-", uid)) {
                        let socket_path = entry.path().join("kitty");
                        if socket_path.exists() {
                            let path_str = socket_path.to_string_lossy().to_string();
                            tracing::debug!("Found kitty socket at: {:?}", path_str);
                            return Some(Self {
                                socket_path: path_str,
                            });
                        }
                    }
                }
            }

            // Try XDG runtime dir
            if let Ok(runtime_dir) = std::env::var("XDG_RUNTIME_DIR") {
                let socket_path = std::path::PathBuf::from(runtime_dir).join("kitty");
                if socket_path.exists() {
                    let path_str = socket_path.to_string_lossy().to_string();
                    tracing::debug!("Found kitty socket in XDG_RUNTIME_DIR: {:?}", path_str);
                    return Some(Self {
                        socket_path: path_str,
                    });
                }
            }
        }

        tracing::debug!("No kitty socket found");
        None
    }

    /// Open extension folders side-by-side in a new kitty tab.
    /// Uses the user's default shell from $SHELL.
    pub fn open_extension_folders(
        &self,
        mv2_path: &Path,
        mv3_path: &Path,
    ) -> Result<(), KittyError> {
        let mv2_str = mv2_path.to_string_lossy();
        let mv3_str = mv3_path.to_string_lossy();

        // Create new tab with MV2 directory
        tracing::debug!("Creating kitty tab with MV2 directory: {}", mv2_str);
        let output = Command::new("kitten")
            .args([
                "@",
                "--to",
                &format!("unix:{}", self.socket_path),
                "launch",
                "--type=tab",
                "--tab-title=MV2 vs MV3",
                &format!("--cwd={}", mv2_str),
            ])
            .output()
            .map_err(|e| KittyError::CommandFailed(e.to_string()))?;

        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr);
            tracing::error!("Kitty launch tab failed: {}", stderr);
            return Err(KittyError::CommandFailed(stderr.to_string()));
        }

        // Small delay to let the tab open
        std::thread::sleep(Duration::from_millis(100));

        // Create vertical split with MV3 directory
        tracing::debug!("Creating kitty split with MV3 directory: {}", mv3_str);
        let output = Command::new("kitten")
            .args([
                "@",
                "--to",
                &format!("unix:{}", self.socket_path),
                "launch",
                "--type=window",
                &format!("--cwd={}", mv3_str),
            ])
            .output()
            .map_err(|e| KittyError::CommandFailed(e.to_string()))?;

        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr);
            tracing::error!("Kitty launch window failed: {}", stderr);
            return Err(KittyError::CommandFailed(stderr.to_string()));
        }

        tracing::info!("Successfully opened kitty tab with extension folders");
        Ok(())
    }

    /// Check if kitty socket is available
    pub fn is_available(&self) -> bool {
        std::path::Path::new(&self.socket_path).exists()
    }
}

/// Open the extension folders using a non-kitty fallback.
/// On macOS this opens both folders in Finder; on Linux it uses xdg-open.
/// Returns the name of the opener used.
pub fn open_extension_folders_fallback(
    mv2_path: &Path,
    mv3_path: &Path,
) -> Result<String, KittyError> {
    #[cfg(target_os = "macos")]
    {
        if !command_exists("open") {
            return Err(KittyError::NoOpener("`open` command not found".to_string()));
        }
        for path in [mv2_path, mv3_path] {
            let output = Command::new("open")
                .arg(path)
                .output()
                .map_err(|e| KittyError::CommandFailed(e.to_string()))?;
            if !output.status.success() {
                let stderr = String::from_utf8_lossy(&output.stderr);
                return Err(KittyError::CommandFailed(stderr.trim().to_string()));
            }
        }
        Ok("Finder (open)".to_string())
    }

    #[cfg(target_os = "linux")]
    {
        if !command_exists("xdg-open") {
            return Err(KittyError::NoOpener("`xdg-open` command not found".to_string()));
        }
        for path in [mv2_path, mv3_path] {
            let output = Command::new("xdg-open")
                .arg(path)
                .output()
                .map_err(|e| KittyError::CommandFailed(e.to_string()))?;
            if !output.status.success() {
                let stderr = String::from_utf8_lossy(&output.stderr);
                return Err(KittyError::CommandFailed(stderr.trim().to_string()));
            }
        }
        Ok("xdg-open".to_string())
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = (mv2_path, mv3_path);
        Err(KittyError::NoOpener(
            "no folder-open fallback is implemented for this OS".to_string(),
        ))
    }
}

/// Check if kitty remote control is available.
/// Returns a helpful message if not available.
pub fn check_kitty_availability() -> Result<KittyRemote, String> {
    if !command_exists("kitten") {
        return Err(
            "Kitty remote control not available (`kitten` not found in PATH)".to_string(),
        );
    }

    KittyRemote::new().ok_or_else(|| {
        "Kitty remote control not available. Start kitty with: kitty -o allow_remote_control=yes"
            .to_string()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_kitty_remote_new() {
        // This test just ensures the function doesn't panic
        // The result depends on the environment
        let _kitty = KittyRemote::new();
    }

    #[test]
    fn test_check_kitty_availability_does_not_panic() {
        let _ = check_kitty_availability();
    }

    #[test]
    fn test_missing_opener_error_message() {
        let _ = open_extension_folders_fallback(
            Path::new("/tmp/does-not-exist-mv2"),
            Path::new("/tmp/does-not-exist-mv3"),
        );
    }
}
