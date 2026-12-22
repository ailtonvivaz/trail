use std::ffi::{CStr, CString, c_void};
use std::os::unix::ffi::OsStrExt as _;
use std::path::Path;
use std::ptr::NonNull;

use trail_logging::LogValue;

use crate::LOG;
use crate::toolchain::IosSimulatorToolchain;
use crate::toolchain_error::IosSimulatorToolchainError;
use crate::toolchain_resolver::IosSimulatorToolchainResolver;

/// A library mapped with `dlopen`, for the life of the process.
///
/// It is never closed: an Objective-C class it registered can still have live instances, and the
/// loader counts references, so opening it again is cheap.
#[derive(Debug, Clone, Copy)]
pub struct DynamicLibrary(NonNull<c_void>);

// SAFETY: the handle is an opaque token the loader accepts from any thread, and it is never closed.
unsafe impl Send for DynamicLibrary {}
// SAFETY: as above.
unsafe impl Sync for DynamicLibrary {}

impl DynamicLibrary {
    /// `None` when the loader refuses it; the reason is logged.
    pub fn open(path: &Path) -> Option<Self> {
        let name = CString::new(path.as_os_str().as_bytes()).ok()?;
        // SAFETY: `name` is a valid C string. Callers load Apple's frameworks, whose initializers
        // are safe to run on any thread.
        let handle = NonNull::new(unsafe { libc::dlopen(name.as_ptr(), libc::RTLD_NOW | libc::RTLD_GLOBAL) });
        if handle.is_none() {
            // SAFETY: `dlerror` returns null or a C string valid until the next loader call on this
            // thread; it is copied at once.
            let reason = unsafe {
                let reason = libc::dlerror();
                if reason.is_null() { "unknown".into() } else { CStr::from_ptr(reason).to_string_lossy().into_owned() }
            };
            LOG.debug(
                "A framework could not be loaded",
                &[("path", LogValue::private(path.display())), ("cause", LogValue::private(reason))],
            );
        }
        handle.map(Self)
    }

    /// The address of an exported symbol.
    pub fn symbol(self, name: &CStr) -> Option<NonNull<c_void>> {
        // SAFETY: the handle is open for the life of the process and `name` is a C string.
        NonNull::new(unsafe { libc::dlsym(self.0.as_ptr(), name.as_ptr()) })
    }
}

/// The private Simulator frameworks of one resolved toolchain, loaded in this process.
#[derive(Debug, Clone)]
pub struct IosSimulatorPrivateFrameworks {
    pub toolchain: IosSimulatorToolchain,
    pub core_simulator: DynamicLibrary,
    pub simulator_kit: Option<DynamicLibrary>,
}

impl IosSimulatorPrivateFrameworks {
    /// Loads CoreSimulator and, when requested, the toolchain's SimulatorKit.
    pub fn load(
        toolchain: IosSimulatorToolchain,
        including_simulator_kit: bool,
    ) -> Result<Self, IosSimulatorToolchainError> {
        let open = |framework: &'static str, path: &Path| {
            DynamicLibrary::open(path)
                .ok_or_else(|| IosSimulatorToolchainError::FrameworkLoadFailed { framework, path: path.to_owned() })
        };
        let core_simulator = open("CoreSimulator", Path::new(IosSimulatorToolchain::CORE_SIMULATOR_PATH))?;
        let simulator_kit =
            if including_simulator_kit { Some(open("SimulatorKit", &toolchain.simulator_kit_path)?) } else { None };
        Ok(Self { toolchain, core_simulator, simulator_kit })
    }

    /// Resolves the active toolchain and loads its frameworks in one step. It blocks: the first
    /// load runs `xcode-select` and maps the frameworks.
    pub fn load_active(
        including_simulator_kit: bool,
        resolver: &IosSimulatorToolchainResolver,
    ) -> Result<Self, IosSimulatorToolchainError> {
        Self::load(resolver.resolve()?, including_simulator_kit)
    }
}
