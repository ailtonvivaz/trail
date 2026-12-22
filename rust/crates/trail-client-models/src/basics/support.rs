//! What the model files share: closed string enums, numbers and dates as they are written.

use std::collections::BTreeMap;

use serde::{Deserialize, Deserializer, Serialize, Serializer};
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;

/// What every set [`wire_enum!`] declares has, for code that works with any of them.
pub trait WireEnum: Copy + 'static {
    /// The words, in declaration order.
    fn words() -> Vec<&'static str>;
    fn from_word(word: &str) -> Option<Self>;
}

/// A type with `ALL` and `as_str` as a closed set of words.
#[macro_export]
macro_rules! wire_words {
    ($($name:ty),+ $(,)?) => {
        $(impl $crate::WireEnum for $name {
            fn words() -> Vec<&'static str> {
                <$name>::ALL.iter().map(|value| value.as_str()).collect()
            }

            fn from_word(word: &str) -> Option<Self> {
                <$name>::ALL.iter().copied().find(|value| value.as_str() == word)
            }
        })+
    };
}

wire_words!(trail_base::DevicePlatform, crate::PermissionKind);

/// A closed set of wire values: `ALL`, `as_str`, `from_raw`, `Display` and serde by the value.
#[macro_export]
macro_rules! wire_enum {
    (
        $(#[$meta:meta])*
        $name:ident { $($(#[$vmeta:meta])* $variant:ident => $raw:literal),+ $(,)? }
    ) => {
        $(#[$meta])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, ::serde::Serialize, ::serde::Deserialize)]
        pub enum $name {
            $($(#[$vmeta])* #[serde(rename = $raw)] $variant),+
        }

        impl $name {
            pub const ALL: &'static [Self] = &[$(Self::$variant),+];

            pub fn as_str(&self) -> &'static str {
                match self {
                    $(Self::$variant => $raw),+
                }
            }

            pub fn from_raw(raw: &str) -> ::std::option::Option<Self> {
                match raw {
                    $($raw => ::std::option::Option::Some(Self::$variant),)+
                    _ => ::std::option::Option::None,
                }
            }
        }

        impl $crate::WireEnum for $name {
            fn words() -> ::std::vec::Vec<&'static str> {
                Self::ALL.iter().map(|value| value.as_str()).collect()
            }

            fn from_word(word: &str) -> ::std::option::Option<Self> {
                Self::from_raw(word)
            }
        }

        impl ::std::fmt::Display for $name {
            fn fmt(&self, formatter: &mut ::std::fmt::Formatter<'_>) -> ::std::fmt::Result {
                formatter.write_str(self.as_str())
            }
        }
    };
}

/// Largest magnitude at which every integer is exactly representable as an `f64`.
const EXACT_INTEGER: f64 = 9_007_199_254_740_992.0;

/// A value holding doubles, written with no fraction when integral (`3`, not `3.0`).
pub trait Numbers {
    fn write<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error>;
}

struct Number<'a, T>(&'a T);

impl<T: Numbers> Serialize for Number<'_, T> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        self.0.write(serializer)
    }
}

impl Numbers for f64 {
    fn write<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        if self.fract() == 0.0 && self.abs() <= EXACT_INTEGER {
            serializer.serialize_i64(*self as i64)
        } else {
            serializer.serialize_f64(*self)
        }
    }
}

impl<T: Numbers> Numbers for Option<T> {
    fn write<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Some(value) => serializer.serialize_some(&Number(value)),
            None => serializer.serialize_none(),
        }
    }
}

impl<T: Numbers> Numbers for Vec<T> {
    fn write<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_seq(self.iter().map(Number))
    }
}

impl<T: Numbers> Numbers for BTreeMap<String, T> {
    fn write<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_map(self.iter().map(|(key, value)| (key, Number(value))))
    }
}

/// `#[serde(serialize_with = "...")]` for doubles, optional or in lists.
pub fn numbers<T: Numbers, S: Serializer>(value: &T, serializer: S) -> Result<S::Ok, S::Error> {
    value.write(serializer)
}

/// An instant, written as ISO 8601 in UTC with whole seconds (`2026-01-02T03:04:05Z`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Timestamp(pub OffsetDateTime);

impl Timestamp {
    /// Reads RFC 3339, with or without a fraction of a second.
    pub fn parse(text: &str) -> Option<Self> {
        OffsetDateTime::parse(text, &Rfc3339).ok().map(Self)
    }

    pub fn from_unix_milliseconds(milliseconds: i64) -> Option<Self> {
        OffsetDateTime::from_unix_timestamp_nanos(i128::from(milliseconds) * 1_000_000).ok().map(Self)
    }

    pub fn from_unix_seconds(seconds: i64) -> Option<Self> {
        OffsetDateTime::from_unix_timestamp(seconds).ok().map(Self)
    }
}

impl std::fmt::Display for Timestamp {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let at = self.0.to_offset(time::UtcOffset::UTC);
        write!(
            formatter,
            "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
            at.year(),
            u8::from(at.month()),
            at.day(),
            at.hour(),
            at.minute(),
            at.second()
        )
    }
}

impl Serialize for Timestamp {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_str(self)
    }
}

impl<'de> Deserialize<'de> for Timestamp {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let text = String::deserialize(deserializer)?;
        Self::parse(&text).ok_or_else(|| serde::de::Error::custom("expected an ISO 8601 date"))
    }
}

/// Whitespace and newlines as the protocol counts them, U+200B included.
pub fn is_blank_scalar(c: char) -> bool {
    c.is_whitespace() || c == '\u{200B}'
}

/// `text` without leading and trailing blanks.
pub fn trimmed(text: &str) -> &str {
    text.trim_matches(is_blank_scalar)
}

/// Control and format characters (general categories `Cc` and `Cf`).
pub fn is_control_scalar(c: char) -> bool {
    matches!(u32::from(c),
        0x00..=0x1F | 0x7F..=0x9F | 0xAD | 0x600..=0x605 | 0x61C | 0x6DD | 0x70F
        | 0x890..=0x891 | 0x8E2 | 0x180E | 0x200B..=0x200F | 0x202A..=0x202E
        | 0x2060..=0x2064 | 0x2066..=0x206F | 0xFEFF | 0xFFF9..=0xFFFB | 0x110BD | 0x110CD
        | 0x13430..=0x1343F | 0x1BCA0..=0x1BCA3 | 0x1D173..=0x1D17A | 0xE0001
        | 0xE0020..=0xE007F)
}
