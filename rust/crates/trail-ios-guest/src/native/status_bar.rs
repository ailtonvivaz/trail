//! CoreSimulator's status bar methods on a `SimDevice`, called through their implementations.

use objc2::rc::Retained;
use objc2::runtime::{AnyObject, Bool, Imp, Sel};
use objc2_foundation::{NSError, NSNumber, NSString};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::native::{PlatformObject, pooled};
use trail_logging::LogValue;

use crate::status_bar_clock::LOG;

/// The only bit of `clearStatusBarOverrides:error:`'s mask the guest acts on: all overrides.
const CLEAR_EVERYTHING_MASK: u64 = 1 << 31;

type ErrorOut = *mut *mut NSError;
type Out = *mut *mut AnyObject;
type Fn1<A> = unsafe extern "C-unwind" fn(*const AnyObject, Sel, A, ErrorOut) -> Bool;
type Fn2<A, B> = unsafe extern "C-unwind" fn(*const AnyObject, Sel, A, B, ErrorOut) -> Bool;
type Fn3<A, B, C> = unsafe extern "C-unwind" fn(*const AnyObject, Sel, A, B, C, ErrorOut) -> Bool;
type ReadOverrides = unsafe extern "C-unwind" fn(
    *const AnyObject,
    Sel,
    Out,
    Out,
    Out,
    Out,
    Out,
    Out,
    Out,
    Out,
    Out,
    Out,
    ErrorOut,
) -> Bool;

pub fn override_status_bar_time(device: &PlatformObject, text: &str) -> TrailResult<()> {
    pooled(|| {
        let text = NSString::from_str(text);
        call(device, c"overrideStatusBarTimeString:error:", |implementation, receiver, selector, error| {
            // SAFETY: the method takes a string and an error out-pointer and returns a BOOL.
            unsafe {
                let function: Fn1<*const NSString> = std::mem::transmute::<Imp, _>(implementation);
                function(receiver, selector, &*text, error)
            }
        })
    })
}

/// Clears the time alone: clears everything, then draws the other overrides again.
pub fn clear_status_bar_time(device: &PlatformObject) -> TrailResult<()> {
    pooled(|| {
        let others = current_overrides(device)?;
        call(device, c"clearStatusBarOverrides:error:", |implementation, receiver, selector, error| {
            // SAFETY: the method takes an unsigned mask and an error out-pointer and returns a BOOL.
            unsafe {
                let function: Fn1<u64> = std::mem::transmute::<Imp, _>(implementation);
                function(receiver, selector, CLEAR_EVERYTHING_MASK, error)
            }
        })?;
        restore(&others, device)
    })
}

/// The overrides other than the time, as CoreSimulator reports them (`None` = not overridden).
struct OtherOverrides {
    data_network_type: Option<u64>,
    wifi_mode: Option<u64>,
    wifi_bars: Option<u64>,
    cellular_mode: Option<u64>,
    operator_name: Option<Retained<NSString>>,
    cellular_bars: Option<u64>,
    battery_state: Option<u64>,
    battery_level: Option<u64>,
    show_not_charging: Option<bool>,
}

fn current_overrides(device: &PlatformObject) -> TrailResult<OtherOverrides> {
    let mut values: [*mut AnyObject; 10] = [std::ptr::null_mut(); 10];
    let name = c"currentStatusBarOverridesForTimeString:dataNetworkType:wiFiMode:wiFiBars:cellularMode:operatorName:cellularBars:batteryState:batteryLevel:showNotCharging:error:";
    call(device, name, |implementation, receiver, selector, error| {
        let out: [Out; 10] = {
            let base = values.as_mut_ptr();
            // SAFETY: every index is inside the array.
            std::array::from_fn(|index| unsafe { base.add(index) })
        };
        let [time, data, wifi_mode, wifi_bars, cell_mode, operator, cell_bars, state, level, not_charging] = out;
        // SAFETY: the method takes ten object out-pointers and an error out-pointer and returns a
        // BOOL; each pointer is one slot of an array that outlives the call.
        unsafe {
            let function: ReadOverrides = std::mem::transmute::<Imp, _>(implementation);
            function(
                receiver,
                selector,
                time,
                data,
                wifi_mode,
                wifi_bars,
                cell_mode,
                operator,
                cell_bars,
                state,
                level,
                not_charging,
                error,
            )
        }
    })?;
    let object = |index: usize| {
        // SAFETY: a slot holds nil or an autoreleased object, alive until the caller's pool drains.
        unsafe { Retained::retain(values[index]) }
    };
    let number = |index: usize| object(index)?.downcast::<NSNumber>().ok();
    let unsigned = |index: usize| number(index).map(|number| number.as_u64());
    Ok(OtherOverrides {
        data_network_type: unsigned(1),
        wifi_mode: unsigned(2),
        wifi_bars: unsigned(3),
        cellular_mode: unsigned(4),
        operator_name: object(5).and_then(|name| name.downcast::<NSString>().ok()),
        cellular_bars: unsigned(6),
        battery_state: unsigned(7),
        battery_level: unsigned(8),
        show_not_charging: number(9).map(|number| number.as_bool()),
    })
}

/// Draws `others` again after a clear of everything. A group CoreSimulator reported only in part
/// is left cleared and logged: its setter takes the whole group.
fn restore(others: &OtherOverrides, device: &PlatformObject) -> TrailResult<()> {
    if let Some(kind) = others.data_network_type {
        call(device, c"overrideStatusBarDataNetworkType:error:", |implementation, receiver, selector, error| {
            // SAFETY: the method takes an unsigned value and an error out-pointer and returns a BOOL.
            unsafe {
                let function: Fn1<u64> = std::mem::transmute::<Imp, _>(implementation);
                function(receiver, selector, kind, error)
            }
        })?;
    }
    if let (Some(mode), Some(bars)) = (others.wifi_mode, others.wifi_bars) {
        call(device, c"overrideStatusBarWiFiMode:bars:error:", |implementation, receiver, selector, error| {
            // SAFETY: two unsigned values and an error out-pointer; returns a BOOL.
            unsafe {
                let function: Fn2<u64, u64> = std::mem::transmute::<Imp, _>(implementation);
                function(receiver, selector, mode, bars, error)
            }
        })?;
    } else if others.wifi_mode.is_some() || others.wifi_bars.is_some() {
        log_partial("wifi");
    }
    if let (Some(mode), Some(name), Some(bars)) =
        (others.cellular_mode, others.operator_name.as_deref(), others.cellular_bars)
    {
        call(
            device,
            c"overrideStatusBarCellularMode:operatorName:bars:error:",
            |implementation, receiver, selector, error| {
                // SAFETY: an unsigned value, a string, an unsigned value and an error out-pointer;
                // returns a BOOL.
                unsafe {
                    let function: Fn3<u64, *const NSString, u64> = std::mem::transmute::<Imp, _>(implementation);
                    function(receiver, selector, mode, name, bars, error)
                }
            },
        )?;
    } else if others.cellular_mode.is_some() || others.operator_name.is_some() || others.cellular_bars.is_some() {
        log_partial("cellular");
    }
    if let (Some(state), Some(level), Some(not_charging)) =
        (others.battery_state, others.battery_level, others.show_not_charging)
    {
        call(
            device,
            c"overrideStatusBarBatteryState:batteryLevel:showNotCharging:error:",
            |implementation, receiver, selector, error| {
                // SAFETY: two unsigned values, a BOOL and an error out-pointer; returns a BOOL.
                unsafe {
                    let function: Fn3<u64, u64, Bool> = std::mem::transmute::<Imp, _>(implementation);
                    function(receiver, selector, state, level, Bool::new(not_charging), error)
                }
            },
        )?;
    } else if others.battery_state.is_some() || others.battery_level.is_some() || others.show_not_charging.is_some() {
        log_partial("battery");
    }
    Ok(())
}

fn log_partial(group: &'static str) {
    LOG.notice("Status bar override reported in part; left cleared", &[("group", LogValue::private(group))]);
}

fn call(
    device: &PlatformObject,
    name: &std::ffi::CStr,
    invoke: impl FnOnce(Imp, *const AnyObject, Sel, ErrorOut) -> Bool,
) -> TrailResult<()> {
    let selector = Sel::register(name);
    let object: &AnyObject = device.as_object();
    let method = device.responds_to(selector).then(|| object.class().instance_method(selector)).flatten();
    let Some(method) = method else {
        return Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "CoreSimulator does not expose the status bar override.",
        )
        .detail("selector", name.to_string_lossy().into_owned()));
    };
    let mut error: *mut NSError = std::ptr::null_mut();
    if invoke(method.implementation(), object, selector, &mut error).as_bool() {
        return Ok(());
    }
    // SAFETY: nil or an autoreleased error, alive until the caller's pool drains.
    let cause = unsafe { error.as_ref() }
        .map_or_else(|| "unknown".to_owned(), |error| format!("{}:{}", error.domain(), error.code()));
    Err(TrailError::new(TrailErrorCode::DeviceNotReady, "The iOS Simulator did not take the status bar change.")
        .retryable(true)
        .detail("cause", cause))
}
