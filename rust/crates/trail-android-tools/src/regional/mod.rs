//! Language, region, time zone and time of the device.

mod android_regional_tool_provider;

pub use android_regional_tool_provider::RegionalShellEnvironment;
#[cfg(test)]
pub(crate) use android_regional_tool_provider::{
    REGIONAL_READ_SEPARATOR, languages_and_region, parse_regional_environment, regional_read_script,
    regional_write_script, validated_regional_script,
};
