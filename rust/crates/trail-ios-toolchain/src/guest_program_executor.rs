use std::io::{self, Read as _};
use std::os::fd::{AsFd as _, OwnedFd};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use tokio::io::AsyncReadExt as _;
use tokio::net::unix::pipe::Receiver;
use tokio::time::Instant;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_stream::SpawnLedger;

use crate::LOG;
use crate::command::{
    SharedCommandExecutor, SimulatorCommand, SimulatorCommandExecuting, SimulatorCommandResult, SimulatorGuestProgram,
    SimulatorRunningCommand, SimulatorTailLineResult, TailLineBounds,
};
use crate::deadline::with_trail_timeout;
use crate::native::{
    GuestProcess, GuestProcessStreams, IosSimulatorPrivateFrameworks, resolve_simulator_device, start_guest_process,
};
use crate::toolchain::IosSimulatorToolchain;
use crate::toolchain_resolver::IosSimulatorToolchainResolver;

/// The folders of a simulator's `PATH`, inside its runtime.
const PROGRAM_FOLDERS: [&str; 4] = ["usr/bin", "bin", "usr/sbin", "sbin"];

/// A program of a simulator that gave no result.
#[derive(Debug)]
pub enum SimulatorGuestProgramFailure {
    /// It never ran: another way of running it starts from nothing.
    NotStarted(TrailError),
    /// It ran, as far as anyone can tell.
    Lost(TrailError),
}

#[async_trait]
pub trait SimulatorGuestProgramRunning: Send + Sync {
    /// Runs a program to its end. A nonzero termination is data. Dropping the future ends the
    /// program.
    async fn run(
        &self,
        program: &SimulatorGuestProgram,
        output_limit_bytes: usize,
    ) -> Result<SimulatorCommandResult, SimulatorGuestProgramFailure>;
}

/// Runs the programs of a simulator through CoreSimulator in this process, and everything else with
/// `subprocesses`.
///
/// `simctl spawn` asks CoreSimulator for the same program, after starting `xcrun` and `simctl` only
/// to ask: about 130 ms of CPU for each one, against 4. It is still what runs a program this process
/// could not start, so the answer is the same with a CoreSimulator this code does not know.
pub struct SimulatorGuestProgramExecutor {
    guest: Arc<dyn SimulatorGuestProgramRunning>,
    subprocesses: SharedCommandExecutor,
}

impl SimulatorGuestProgramExecutor {
    pub fn new(guest: Arc<dyn SimulatorGuestProgramRunning>, subprocesses: SharedCommandExecutor) -> Self {
        Self { guest, subprocesses }
    }
}

#[async_trait]
impl SimulatorCommandExecuting for SimulatorGuestProgramExecutor {
    async fn run(&self, command: SimulatorCommand, timeout: Duration) -> TrailResult<SimulatorCommandResult> {
        // CoreSimulator gets the program alone, so a command that carries more is run by its line.
        let alone = command.standard_input.is_none() && command.environment.is_empty();
        let Some(program) = command.guest_program.as_ref().filter(|_| alone) else {
            return self.subprocesses.run(command, timeout).await;
        };
        let asked_at = Instant::now();
        let direct = with_trail_timeout(timeout, "simulator-program", command.diagnostic_details(), async {
            Ok(self.guest.run(program, command.output_limit_bytes).await)
        });
        match direct.await? {
            Ok(result) => Ok(result),
            Err(SimulatorGuestProgramFailure::Lost(error)) => Err(error),
            Err(SimulatorGuestProgramFailure::NotStarted(error)) => {
                LOG.debug(
                    "CoreSimulator did not start a program of a Simulator; simctl runs it",
                    &[
                        ("udid", LogValue::id(&program.udid)),
                        ("program", LogValue::private(&program.name)),
                        ("cause", LogValue::error(&error)),
                    ],
                );
                // Both tries share the caller's deadline.
                self.subprocesses.run(command, timeout.saturating_sub(asked_at.elapsed())).await
            }
        }
    }

    async fn run_tail_lines(
        &self,
        command: SimulatorCommand,
        bounds: TailLineBounds,
        timeout: Duration,
    ) -> TrailResult<SimulatorTailLineResult> {
        self.subprocesses.run_tail_lines(command, bounds, timeout).await
    }

    fn start(&self, command: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        self.subprocesses.start(command)
    }
}

/// Starts programs with the CoreSimulator of the active Xcode, loaded on first use.
#[derive(Clone)]
pub struct CoreSimulatorGuestPrograms {
    resolver: IosSimulatorToolchainResolver,
    toolchain: Arc<Mutex<Option<IosSimulatorToolchain>>>,
}

impl CoreSimulatorGuestPrograms {
    pub fn new(resolver: IosSimulatorToolchainResolver) -> Self {
        Self { resolver, toolchain: Arc::default() }
    }

    fn start(&self, program: &SimulatorGuestProgram) -> TrailResult<(GuestProcess, [OwnedFd; 2])> {
        let device =
            resolve_simulator_device(&program.udid, &self.toolchain()?, true, TrailErrorCode::CapabilityUnavailable)?;
        let executable = device
            .value("runtime")
            .and_then(|runtime| runtime.string("root"))
            .and_then(|root| program_path(Path::new(&root), &program.name))
            .ok_or_else(|| {
                TrailError::new(TrailErrorCode::CapabilityUnavailable, "The simulator does not have this program.")
            })?;
        let streams =
            || -> io::Result<_> { Ok((std::fs::File::open("/dev/null")?, std::io::pipe()?, std::io::pipe()?)) };
        let (input, output, error) = streams().map_err(|error| {
            TrailError::new(TrailErrorCode::Internal, "The streams of a program of the simulator could not be opened.")
                .detail("cause", error.to_string())
        })?;
        // The write ends close here: only the program keeps them.
        let process = start_guest_process(
            &device,
            &executable,
            &program.arguments,
            &GuestProcessStreams { input: input.as_fd(), output: output.1.as_fd(), error: error.1.as_fd() },
        )?;
        Ok((process, [output.0.into(), error.0.into()]))
    }

    fn toolchain(&self) -> TrailResult<IosSimulatorToolchain> {
        // One caller at a time loads the framework.
        let mut toolchain = self.toolchain.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(toolchain) = &*toolchain {
            return Ok(toolchain.clone());
        }
        let loaded = IosSimulatorPrivateFrameworks::load_active(false, &self.resolver)
            .map_err(|error| error.trail_error(TrailErrorCode::CapabilityUnavailable))?;
        Ok(toolchain.insert(loaded.toolchain).clone())
    }
}

#[async_trait]
impl SimulatorGuestProgramRunning for CoreSimulatorGuestPrograms {
    async fn run(
        &self,
        program: &SimulatorGuestProgram,
        output_limit_bytes: usize,
    ) -> Result<SimulatorCommandResult, SimulatorGuestProgramFailure> {
        let first_argument = program.arguments.get(..1).unwrap_or_default();
        SpawnLedger::shared()
            .measure(&program.name, first_argument, async {
                let (programs, started) = (self.clone(), program.clone());
                let started = tokio::task::spawn_blocking(move || programs.start(&started)).await;
                let (process, outputs) = started
                    .map_err(|error| TrailError::new(TrailErrorCode::Internal, error.to_string()))
                    .and_then(|started| started)
                    .map_err(SimulatorGuestProgramFailure::NotStarted)?;
                finish(process, outputs, output_limit_bytes).await.map_err(SimulatorGuestProgramFailure::Lost)
            })
            .await
    }
}

/// Reads what the program writes until it ends.
async fn finish(
    mut process: GuestProcess,
    [output, error]: [OwnedFd; 2],
    limit: usize,
) -> TrailResult<SimulatorCommandResult> {
    let mut output = ProgramOutput::new(output, limit).map_err(|error| unreadable(&error))?;
    let mut error = ProgramOutput::new(error, limit).map_err(|error| unreadable(&error))?;
    let termination = loop {
        let read = tokio::select! {
            termination = process.ended() => break termination?,
            read = output.read(), if output.is_open => read,
            read = error.read(), if error.is_open => read,
        };
        read.map_err(|error| unreadable(&error))?;
    };
    Ok(SimulatorCommandResult {
        termination,
        standard_output: output.into_text().map_err(|error| unreadable(&error))?,
        standard_error: error.into_text().map_err(|error| unreadable(&error))?,
    })
}

struct ProgramOutput {
    pipe: Receiver,
    is_open: bool,
    limit: usize,
    bytes: Vec<u8>,
}

impl ProgramOutput {
    fn new(pipe: OwnedFd, limit: usize) -> io::Result<Self> {
        Ok(Self { pipe: Receiver::from_owned_fd(pipe)?, is_open: true, limit, bytes: Vec::new() })
    }

    /// Reads what there is, once there is something.
    async fn read(&mut self) -> io::Result<()> {
        self.is_open = self.pipe.read_buf(&mut self.bytes).await? > 0;
        check_limit(&self.bytes, self.limit)
    }

    /// Everything a program that ended wrote is in the pipe by now. Its end is not waited for:
    /// another process of this Mac may have inherited the write end.
    fn into_text(mut self) -> io::Result<String> {
        if self.is_open {
            let rest = std::fs::File::from(self.pipe.into_nonblocking_fd()?);
            // One byte past the limit is enough to know it was exceeded.
            match rest.take(self.limit as u64 + 1).read_to_end(&mut self.bytes) {
                Ok(_) => {}
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                    LOG.debug("Another process still holds the output of a program of a Simulator that ended", &[]);
                }
                Err(error) => return Err(error),
            }
        }
        check_limit(&self.bytes, self.limit)?;
        Ok(String::from_utf8_lossy(&self.bytes).into_owned())
    }
}

fn check_limit(output: &[u8], limit: usize) -> io::Result<()> {
    if output.len() > limit {
        return Err(io::Error::other(format!("output exceeded {limit} bytes")));
    }
    Ok(())
}

fn program_path(runtime_root: &Path, name: &str) -> Option<PathBuf> {
    PROGRAM_FOLDERS.iter().map(|folder| runtime_root.join(folder).join(name)).find(|path| path.is_file())
}

fn unreadable(error: &io::Error) -> TrailError {
    LOG.debug("The output of a program of a Simulator could not be read", &[("cause", LogValue::error(error))]);
    TrailError::new(TrailErrorCode::Internal, "The output of a program of the simulator could not be read.")
}
