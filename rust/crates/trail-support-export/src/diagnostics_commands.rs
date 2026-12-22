//! The host tools the export runs and the archive it writes.

use std::fs::File;
use std::io;
use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use async_trait::async_trait;
use tokio::io::AsyncReadExt;
use trail_host::process::{RunError, run};
use trail_logging::LogValue;
use zip::write::SimpleFileOptions;

use crate::diagnostics_exporter::LOG;

const OUTPUT_LIMIT: usize = 16 * 1024 * 1024;
const ERROR_LIMIT: u64 = 256 * 1024;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CommandOutcome {
    pub text: String,
    /// `None` when the command ran and exited 0.
    pub failure: Option<String>,
}

impl CommandOutcome {
    pub fn succeeded(text: impl Into<String>) -> Self {
        Self { text: text.into(), failure: None }
    }

    pub fn failed(failure: impl Into<String>) -> Self {
        Self { text: String::new(), failure: Some(failure.into()) }
    }
}

/// Runs the host tools. Neither method fails: a tool that is missing, fails or hangs is a fact for
/// the report.
#[async_trait]
pub trait DiagnosticsCommands: Send + Sync {
    async fn run(&self, executable: &str, arguments: &[&str], timeout: Duration) -> CommandOutcome;

    /// Like `run`, with standard output going straight into `file`: for output with no useful upper
    /// bound (the unified log), so a long hour keeps everything it printed.
    async fn run_to_file(&self, executable: &str, arguments: &[&str], timeout: Duration, file: &Path)
    -> CommandOutcome;
}

/// The tools of this machine.
#[derive(Debug, Clone, Copy, Default)]
pub struct HostCommands;

fn not_on_this_host(executable: &str) -> CommandOutcome {
    CommandOutcome::failed(format!("{executable} is not on this host"))
}

fn could_not_run(executable: &str, error: &io::Error) -> CommandOutcome {
    LOG.debug(
        "Diagnostics host command failed",
        &[("executable", LogValue::private(executable)), ("error", LogValue::error(error))],
    );
    CommandOutcome::failed(format!("could not run: {error}"))
}

fn exit_failure(code: Option<i32>) -> Option<String> {
    match code {
        Some(0) => None,
        Some(code) => Some(format!("exited {code}")),
        None => Some("ended by a signal".to_owned()),
    }
}

#[async_trait]
impl DiagnosticsCommands for HostCommands {
    async fn run(&self, executable: &str, arguments: &[&str], timeout: Duration) -> CommandOutcome {
        match run(executable.as_ref(), arguments, timeout, OUTPUT_LIMIT).await {
            Ok(output) => {
                let mut text = output.stdout_text();
                let errors = output.stderr_text();
                if !errors.is_empty() {
                    if !text.is_empty() && !text.ends_with('\n') {
                        text.push('\n');
                    }
                    text.push_str(&errors);
                }
                CommandOutcome { text, failure: exit_failure(output.status) }
            }
            Err(RunError::Spawn { source, .. }) if source.kind() == io::ErrorKind::NotFound => {
                not_on_this_host(executable)
            }
            Err(RunError::Timeout { .. }) => CommandOutcome::failed(format!("did not finish in {timeout:?}")),
            Err(error) => could_not_run(executable, &io::Error::other(error.to_string())),
        }
    }

    async fn run_to_file(
        &self,
        executable: &str,
        arguments: &[&str],
        timeout: Duration,
        file: &Path,
    ) -> CommandOutcome {
        if !Path::new(executable).is_file() {
            return not_on_this_host(executable);
        }
        let output = match File::create(file) {
            Ok(output) => output,
            Err(error) => return could_not_run(executable, &error),
        };
        let spawned = tokio::process::Command::new(executable)
            .args(arguments)
            .stdin(Stdio::null())
            .stdout(output)
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn();
        let mut child = match spawned {
            Ok(child) => child,
            Err(error) => return could_not_run(executable, &error),
        };
        let pipe = child.stderr.take();
        let work = async {
            let mut errors = Vec::new();
            if let Some(mut pipe) = pipe {
                (&mut pipe).take(ERROR_LIMIT).read_to_end(&mut errors).await?;
                // The rest is drained, so a tool that is still writing is not left blocked.
                tokio::io::copy(&mut pipe, &mut tokio::io::sink()).await?;
            }
            Ok::<_, io::Error>((child.wait().await?, errors))
        };
        match tokio::time::timeout(timeout, work).await {
            Ok(Ok((status, errors))) => CommandOutcome {
                text: String::new(),
                failure: exit_failure(status.code()).map(|failure| match status.code() {
                    Some(_) => format!("{failure}: {}", String::from_utf8_lossy(&errors)),
                    None => failure,
                }),
            },
            Ok(Err(error)) => could_not_run(executable, &error),
            Err(_) => CommandOutcome::failed(format!("did not finish in {timeout:?}; kept what it printed")),
        }
    }
}

/// Writes `folder` as the zip file `archive`, with the folder itself as the archive's root. Only
/// names and contents travel: no attribute of this machine's files.
pub fn write_zip_archive(folder: &Path, archive: &Path) -> io::Result<()> {
    let root = folder.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
    let mut zip = zip::ZipWriter::new(File::create(archive)?);
    add_folder(&mut zip, folder, &root)?;
    zip.finish()?;
    Ok(())
}

fn add_folder(zip: &mut zip::ZipWriter<File>, folder: &Path, name: &str) -> io::Result<()> {
    let options = SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
    zip.add_directory(format!("{name}/"), options.unix_permissions(0o755))?;
    let mut entries = std::fs::read_dir(folder)?.collect::<io::Result<Vec<_>>>()?;
    entries.sort_by_key(std::fs::DirEntry::file_name);
    for entry in entries {
        // Entry names are joined with `/` on every host, as the zip format requires.
        let child = format!("{name}/{}", entry.file_name().to_string_lossy());
        let kind = entry.file_type()?;
        if kind.is_dir() {
            add_folder(zip, &entry.path(), &child)?;
        } else if kind.is_file() {
            let large = entry.metadata()?.len() >= u64::from(u32::MAX);
            zip.start_file(child, options.unix_permissions(0o644).large_file(large))?;
            io::copy(&mut File::open(entry.path())?, zip)?;
        }
    }
    Ok(())
}
