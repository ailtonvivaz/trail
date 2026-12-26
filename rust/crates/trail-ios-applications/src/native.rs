//! Foundation's property list reader, for the old-style (ASCII) lists the `plist` crate reads
//! differently: it types an unquoted number as an integer, where the system reads a string.
#![allow(unsafe_code)]

use objc2_foundation::{NSData, NSPropertyListFormat, NSPropertyListMutabilityOptions, NSPropertyListSerialization};
use trail_ios_toolchain::native::pooled;
use trail_logging::LogValue;

/// `data`, a property list in any format the system reads, written again as XML.
pub(crate) fn property_list_as_xml(data: &[u8]) -> Option<Vec<u8>> {
    pooled(|| {
        let data = NSData::with_bytes(data);
        // SAFETY: a null format pointer is allowed; the format is not read back.
        let list = unsafe {
            NSPropertyListSerialization::propertyListWithData_options_format_error(
                &data,
                NSPropertyListMutabilityOptions::Immutable,
                std::ptr::null_mut(),
            )
        };
        let list = match list {
            Ok(list) => list,
            Err(error) => {
                log_failure("Could not parse a property list", error.code());
                return None;
            }
        };
        // SAFETY: `list` is the property list object the reader just returned, which the writer
        // accepts.
        let xml = unsafe {
            NSPropertyListSerialization::dataWithPropertyList_format_options_error(
                &list,
                NSPropertyListFormat::XMLFormat_v1_0,
                0,
            )
        };
        match xml {
            Ok(xml) => Some(xml.to_vec()),
            Err(error) => {
                log_failure("Could not rewrite a property list", error.code());
                None
            }
        }
    })
}

fn log_failure(message: &'static str, code: isize) {
    trail_ios_toolchain::LOG.debug(message, &[("code", LogValue::public(code as i64))]);
}
