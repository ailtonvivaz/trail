use std::path::Path;

use trail_logging::LogValue;

use crate::LOG;

pub type PropertyList = plist::Dictionary;

/// The dictionary at the root of the property list at `path`, XML or binary. `None` when there is
/// no file; a file that cannot be parsed is logged.
pub fn read_property_list(path: &Path) -> Option<PropertyList> {
    let data = match std::fs::read(path) {
        Ok(data) => data,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return None,
        Err(error) => {
            LOG.debug(
                "Could not read a property list",
                &[("path", LogValue::private(path.display())), ("cause", LogValue::error(&error))],
            );
            return None;
        }
    };
    match plist::from_bytes::<plist::Value>(&data) {
        Ok(value) => value.into_dictionary(),
        Err(error) => {
            LOG.debug(
                "Could not parse a property list",
                &[("path", LogValue::private(path.display())), ("cause", LogValue::error(&error))],
            );
            None
        }
    }
}
