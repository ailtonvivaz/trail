//! Virtual-machine control reports.

use super::serialized::{self, Value};
use crate::native::XpcType;
use crate::*;

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn text(value: &str) -> Value {
    Value::Text(value.to_owned())
}

#[test]
fn a_hinge_report_is_a_serialized_dictionary_with_the_angle_as_a_64_bit_double() {
    let bytes = IosVirtualMachineControl::Hinge { degrees: 90.5 }.serialized_payload().unwrap();
    let decoded = serialized::decode(&bytes).unwrap();

    assert_eq!(decoded.len(), 4);
    assert_eq!(decoded["provider"], text("com.apple.Virtualization.VirtualMachines"));
    assert_eq!(decoded["source"], text("hinge-slider-control"));
    assert_eq!(decoded["type"], text("range"));
    assert_eq!(decoded["value"], Value::Number { bits: 90.5_f64.to_bits(), width: 0x3F });
}

/// Locked bytes: a regression here changes what the guest's `OSUnserializeBinary` reads.
#[test]
fn reports_serialize_to_the_same_bytes_on_every_call() {
    let hinge = concat!(
        "d3000000040000810600000876616c75650000003f0000040000000000805640",
        "0900000870726f76696465720000000028000009636f6d2e6170706c652e5669727475616c697a6174696f6e",
        "2e5669727475616c4d616368696e657307000008736f7572636500001400000968696e67652d736c69646572",
        "2d636f6e74726f6c0500000874797065000000000500008972616e6765000000",
    );
    let landscape_left = concat!(
        "d3000000040000810600000876616c75650000000e0000096c616e6473636170652d6c656674000009",
        "00000870726f76696465720000000028000009636f6d2e6170706c652e5669727475616c697a6174696f6e2e",
        "5669727475616c4d616368696e657307000008736f7572636500001a0000096f7269656e746174696f6e2d70",
        "69636b65722d636f6e74726f6c000005000008747970650000000004000089656e756d",
    );
    let serialized = |control: IosVirtualMachineControl| hex(&control.serialized_payload().unwrap());
    assert_eq!(serialized(IosVirtualMachineControl::Hinge { degrees: 90.0 }), hinge);
    assert_eq!(
        serialized(IosVirtualMachineControl::Orientation(IosVirtualMachineOrientation::LandscapeLeft)),
        landscape_left
    );
}

#[test]
fn an_orientation_report_names_the_picker_value() {
    for orientation in IosVirtualMachineOrientation::ALL {
        let bytes = IosVirtualMachineControl::Orientation(orientation).serialized_payload().unwrap();
        let decoded = serialized::decode(&bytes).unwrap();
        assert_eq!(decoded["source"], text("orientation-picker-control"));
        assert_eq!(decoded["type"], text("enum"));
        assert_eq!(decoded["value"], text(orientation.as_str()));
        assert!(["portrait", "pud", "landscape-left", "landscape-right"].contains(&orientation.as_str()));
    }
}

#[test]
fn the_report_rides_a_vendor_defined_event_on_page_ff61_usage_5b() {
    let control = IosVirtualMachineControl::Hinge { degrees: 3.0 };
    let message = IosXpcDictionary::new(control.message().unwrap(), "m").unwrap();

    assert_eq!(message.string("messageType").unwrap(), "IndigoVendorDefinedEvent");
    assert_eq!(message.string("featureIdentifier").unwrap(), "com.apple.coredevice.feature.remote.hid.vendordefined");
    assert!(!message.boolean("isBarrier").unwrap());
    let payload = message.dictionary("payload").unwrap();
    for (key, expected) in [("usagePage", 0xFF61), ("usage", 0x5B), ("version", 0)] {
        assert_eq!(payload.value(key).unwrap().as_uint64(), Some(expected), "{key}");
    }
    let data = payload.value("data").unwrap();
    assert_eq!(data.kind(), XpcType::Data);
    assert_eq!(data.as_data().unwrap(), control.serialized_payload().unwrap());
}

#[test]
fn a_hinge_angle_outside_the_range_is_refused_before_anything_is_sent() {
    for degrees in [-1.0, 180.5, f64::NAN, f64::INFINITY] {
        assert!(IosVirtualMachineControl::Hinge { degrees }.message().is_err(), "{degrees}");
    }
}
