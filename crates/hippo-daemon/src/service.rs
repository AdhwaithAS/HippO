use anyhow::{Context, Result};
use directories::BaseDirs;
use std::{fs, path::PathBuf, process::Command};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TargetOs {
    Linux,
    MacOs,
    Windows,
}

impl TargetOs {
    pub fn current() -> Result<Self> {
        if cfg!(target_os = "linux") {
            Ok(Self::Linux)
        } else if cfg!(target_os = "macos") {
            Ok(Self::MacOs)
        } else if cfg!(target_os = "windows") {
            Ok(Self::Windows)
        } else {
            anyhow::bail!("unsupported OS for service installation")
        }
    }
}

pub fn render_service_definition(os: TargetOs, exe_path: &str, state_dir: &str) -> String {
    match os {
        TargetOs::Linux => format!(
            "[Unit]\n\
             Description=Hippo AI Coding Host Daemon\n\
             After=network-online.target\n\n\
             [Service]\n\
             ExecStart=\"{exe_path}\" --state-dir \"{state_dir}\" daemon run\n\
             Restart=on-failure\n\
             RestartSec=5\n\n\
             [Install]\n\
             WantedBy=default.target\n"
        ),
        TargetOs::MacOs => format!(
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
             <!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n\
             <plist version=\"1.0\">\n\
             <dict>\n\
               <key>Label</key><string>dev.hippo.daemon</string>\n\
               <key>ProgramArguments</key>\n\
               <array>\n\
                 <string>{exe_path}</string>\n\
                 <string>--state-dir</string>\n\
                 <string>{state_dir}</string>\n\
                 <string>daemon</string>\n\
                 <string>run</string>\n\
               </array>\n\
               <key>RunAtLoad</key><true/>\n\
               <key>KeepAlive</key><true/>\n\
             </dict>\n\
             </plist>\n"
        ),
        TargetOs::Windows => format!(
            "$Action = New-ScheduledTaskAction -Execute '\"{exe_path}\"' -Argument '--state-dir \"{state_dir}\" daemon run'\n\
             $Trigger = New-ScheduledTaskTrigger -AtLogOn\n\
             Register-ScheduledTask -TaskName 'HippoDaemon' -Action $Action -Trigger $Trigger -Force\n\
             Start-ScheduledTask -TaskName 'HippoDaemon'\n"
        ),
    }
}

pub fn service_file_path(os: TargetOs) -> Result<PathBuf> {
    let base = BaseDirs::new().context("cannot resolve home/config directory")?;
    Ok(match os {
        TargetOs::Linux => base
            .config_dir()
            .join("systemd")
            .join("user")
            .join("hippo.service"),
        TargetOs::MacOs => base
            .home_dir()
            .join("Library")
            .join("LaunchAgents")
            .join("dev.hippo.daemon.plist"),
        TargetOs::Windows => base
            .config_dir()
            .join("Hippo")
            .join("install-hippo-task.ps1"),
    })
}

pub fn install_user_service(state_dir: &str) -> Result<PathBuf> {
    let os = TargetOs::current()?;
    let exe = std::env::current_exe()?.to_string_lossy().into_owned();
    let path = service_file_path(os)?;
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let content = render_service_definition(os, &exe, state_dir);
    fs::write(&path, content)?;

    match os {
        TargetOs::Linux => {
            let _ = Command::new("systemctl")
                .args(["--user", "daemon-reload"])
                .status();
            let enabled = Command::new("systemctl")
                .args(["--user", "enable", "--now", "hippo.service"])
                .status()
                .map(|s| s.success())
                .unwrap_or(false);
            if enabled {
                println!("Enabled and started systemd user service: hippo.service");
            } else {
                println!("Service file written. Activate with: systemctl --user enable --now hippo.service");
            }
        }
        TargetOs::MacOs => {
            let loaded = Command::new("launchctl")
                .args(["load", "-w"])
                .arg(&path)
                .status()
                .map(|s| s.success())
                .unwrap_or(false);
            if loaded {
                println!("Loaded launchd agent: dev.hippo.daemon");
            } else {
                println!("Plist written. Activate with: launchctl load -w {}", path.display());
            }
        }
        TargetOs::Windows => {
            let ok = Command::new("powershell")
                .args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"])
                .arg(&path)
                .status()
                .map(|s| s.success())
                .unwrap_or(false);
            if ok {
                println!("Registered and started Windows Scheduled Task: HippoDaemon");
            } else {
                println!("Script written. Run in PowerShell: {}", path.display());
            }
        }
    }

    Ok(path)
}

pub fn uninstall_user_service() -> Result<bool> {
    let os = TargetOs::current()?;
    let path = service_file_path(os)?;
    match os {
        TargetOs::Linux => {
            let _ = Command::new("systemctl")
                .args(["--user", "disable", "--now", "hippo.service"])
                .status();
        }
        TargetOs::MacOs => {
            if path.exists() {
                let _ = Command::new("launchctl")
                    .args(["unload", "-w"])
                    .arg(&path)
                    .status();
            }
        }
        TargetOs::Windows => {
            let _ = Command::new("powershell")
                .args([
                    "-NoProfile",
                    "-Command",
                    "Unregister-ScheduledTask -TaskName 'HippoDaemon' -Confirm:$false",
                ])
                .status();
        }
    }
    if path.exists() {
        fs::remove_file(&path)?;
        return Ok(true);
    }
    Ok(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn renders_valid_service_specs_for_all_desktop_os() {
        let linux = render_service_definition(TargetOs::Linux, "/usr/bin/hippo", "/home/u/.hippo");
        assert!(linux.contains("ExecStart=\"/usr/bin/hippo\""));

        let mac = render_service_definition(TargetOs::MacOs, "/usr/local/bin/hippo", "/Users/u/.hippo");
        assert!(mac.contains("<string>dev.hippo.daemon</string>"));

        let win = render_service_definition(TargetOs::Windows, "C:\\hippo.exe", "C:\\.hippo");
        assert!(win.contains("HippoDaemon"));
    }
}
