//! Typed values: how a field declares its argument and reads what was parsed.

use crate::error::Failure;
use crate::parse::Matches;
use crate::spec::{Arg, ArgKind, Name};

/// A type an option or positional argument can hold.
pub trait ArgValue: Sized {
    /// Every accepted spelling of a closed set; empty otherwise.
    const VALUES: &'static [&'static str] = &[];

    fn from_arg(text: &str) -> Option<Self>;
}

impl ArgValue for String {
    fn from_arg(text: &str) -> Option<Self> {
        Some(text.to_owned())
    }
}

macro_rules! integer_values {
    ($($type:ty),*) => {$(
        impl ArgValue for $type {
            fn from_arg(text: &str) -> Option<Self> {
                text.parse().ok()
            }
        }
    )*};
}
integer_values!(i32, i64, u16, u32, u64, usize);

impl ArgValue for f64 {
    fn from_arg(text: &str) -> Option<Self> {
        // Decimal and hexadecimal literals, infinities and NaN, with no surrounding space.
        let lower = text.to_ascii_lowercase();
        let unsigned = lower.strip_prefix(['+', '-']).unwrap_or(&lower);
        if let Some(hex) = unsigned.strip_prefix("0x") {
            let value = u64::from_str_radix(hex, 16).ok()? as f64;
            return Some(if lower.starts_with('-') { -value } else { value });
        }
        text.parse().ok()
    }
}

/// A field of a parsed command: it declares arguments and reads them back.
pub trait Field: Sized {
    fn declare(arg: Arg, field: &'static str) -> Vec<Arg>;
    fn read(matches: &Matches<'_>, field: &'static str) -> Result<Self, Failure>;
}

/// `shutdown_devices` is `--shutdown-devices`.
fn kebab(field: &str) -> String {
    field.trim_start_matches("r#").replace('_', "-")
}

fn named(mut arg: Arg, field: &'static str) -> Arg {
    arg.key = field;
    if arg.kind != ArgKind::Positional && !arg.names.iter().any(|n| !matches!(n, Name::Short(_))) {
        arg.names.push(Name::Long(kebab(field)));
    }
    let aliases = std::mem::take(&mut arg.aliases);
    arg.names.extend(aliases.into_iter().map(Name::Long));
    if arg.value_name.is_empty() {
        arg.value_name = match arg.kind {
            ArgKind::Positional => kebab(field),
            _ => arg.preferred_name().map(Name::value).unwrap_or_default(),
        };
    }
    arg
}

fn typed<T: ArgValue>(mut arg: Arg) -> Arg {
    arg.accepts = |text| T::from_arg(text).is_some();
    arg.values = T::VALUES;
    arg
}

fn converted<T: ArgValue>(matches: &Matches<'_>, key: &str, text: &str) -> Result<T, Failure> {
    // Every value was checked as it was parsed; a default that does not convert is reported alike.
    T::from_arg(text).ok_or_else(|| matches.invalid_value(key, text))
}

impl<T: ArgValue> Field for T {
    fn declare(arg: Arg, field: &'static str) -> Vec<Arg> {
        let mut arg = typed::<T>(named(arg, field));
        arg.optional = arg.default.is_some();
        vec![arg]
    }

    fn read(matches: &Matches<'_>, field: &'static str) -> Result<Self, Failure> {
        match matches.last(field) {
            Some(text) => converted(matches, field, text),
            None => Err(matches.missing(field)),
        }
    }
}

impl<T: ArgValue> Field for Option<T> {
    fn declare(arg: Arg, field: &'static str) -> Vec<Arg> {
        let mut arg = typed::<T>(named(arg, field));
        arg.optional = true;
        vec![arg]
    }

    fn read(matches: &Matches<'_>, field: &'static str) -> Result<Self, Failure> {
        matches.last(field).map(|text| converted(matches, field, text)).transpose()
    }
}

impl<T: ArgValue> Field for Vec<T> {
    fn declare(arg: Arg, field: &'static str) -> Vec<Arg> {
        let mut arg = typed::<T>(named(arg, field));
        arg.optional = !arg.required;
        arg.repeating = true;
        vec![arg]
    }

    fn read(matches: &Matches<'_>, field: &'static str) -> Result<Self, Failure> {
        let values = matches.all(field);
        if values.is_empty() && matches.is_required(field) {
            return Err(matches.missing(field));
        }
        values.iter().map(|text| converted(matches, field, text)).collect()
    }
}

impl Field for bool {
    fn declare(arg: Arg, field: &'static str) -> Vec<Arg> {
        let mut enable = named(arg, field);
        enable.optional = true;
        if !enable.inversion {
            // A plain flag is off until given and shows no default.
            enable.default = None;
            return vec![enable];
        }
        // Without a declared default neither side is shown as one.
        let initial = enable.default.take().map(|v| v == "true");
        let base = enable.preferred_name().map(Name::value).unwrap_or_default();
        let inverted = format!("no-{base}");
        enable.switch = Some(true);
        enable.composite = true;
        enable.default = initial.map(|on| format!("--{}", if on { &base } else { &inverted }));
        let mut disable = enable.clone();
        disable.switch = Some(false);
        disable.composite = false;
        disable.default = None;
        disable.names = vec![Name::Long(inverted.clone())];
        disable.value_name = inverted;
        vec![enable, disable]
    }

    fn read(matches: &Matches<'_>, field: &'static str) -> Result<Self, Failure> {
        Ok(matches.flag(field))
    }
}

/// A struct of parsed values, as [`arguments!`] declares one.
pub trait Arguments: Sized {
    fn declarations() -> Vec<Arg>;
    fn from_matches(matches: &Matches<'_>) -> Result<Self, Failure>;
}

impl Field for Option<bool> {
    fn declare(arg: Arg, field: &'static str) -> Vec<Arg> {
        bool::declare(arg, field)
    }

    fn read(matches: &Matches<'_>, field: &'static str) -> Result<Self, Failure> {
        Ok(matches.given_flag(field))
    }
}

/// The values of the command above, for a subcommand that reads them. A name both levels declare
/// is consumed by the one above wherever it appears on the line, so the subcommand declares only
/// its own arguments and lists this field for the rest.
#[derive(Clone, Debug, PartialEq)]
pub struct Parent<T>(pub T);

impl<T: Arguments> Field for Parent<T> {
    fn declare(_arg: Arg, _field: &'static str) -> Vec<Arg> {
        Vec::new()
    }

    fn read(matches: &Matches<'_>, field: &'static str) -> Result<Self, Failure> {
        let above = matches.parent().ok_or_else(|| matches.missing(field))?;
        T::from_matches(above).map(Parent)
    }
}

/// An enum whose cases are the accepted values of an argument.
#[macro_export]
macro_rules! arg_enum {
    ($(#[$meta:meta])* $vis:vis enum $name:ident { $($(#[$case_meta:meta])* $case:ident = $value:literal),+ $(,)? }) => {
        $(#[$meta])*
        #[derive(Clone, Copy, Debug, PartialEq, Eq)]
        $vis enum $name { $($(#[$case_meta])* $case),+ }

        impl $name {
            pub const ALL: &'static [$name] = &[$($name::$case),+];

            pub const fn as_str(self) -> &'static str {
                match self { $($name::$case => $value),+ }
            }
        }

        impl $crate::ArgValue for $name {
            const VALUES: &'static [&'static str] = &[$($value),+];

            fn from_arg(text: &str) -> Option<Self> {
                match text { $($value => Some($name::$case),)+ _ => None }
            }
        }
    };
}

/// A struct of parsed values. Each field is `name: Type = Arg::…`, or `name: Group` for another
/// such struct whose arguments are listed at that position. A trailing
/// `validate = method;` runs once the values are read.
#[macro_export]
macro_rules! arguments {
    (
        $(#[$meta:meta])*
        $vis:vis struct $name:ident {
            $($(#[$field_meta:meta])* $field:ident : $type:ty $(= $spec:expr)?,)*
        }
        $(validate = $validate:path;)?
    ) => {
        $(#[$meta])*
        #[derive(Clone, Debug, PartialEq)]
        $vis struct $name {
            $($(#[$field_meta])* pub $field: $type,)*
        }

        impl $crate::Arguments for $name {
            fn declarations() -> Vec<$crate::Arg> {
                #[allow(unused_mut)]
                let mut declared = Vec::new();
                $(declared.extend(<$type as $crate::Field>::declare(
                    $crate::arguments!(@spec $($spec)?),
                    stringify!($field),
                ));)*
                declared
            }

            fn from_matches(matches: &$crate::Matches<'_>) -> Result<Self, $crate::Failure> {
                #[allow(unused_variables)]
                let matches = matches;
                let value = $name {
                    $($field: <$type as $crate::Field>::read(matches, stringify!($field))?,)*
                };
                $($validate(&value).map_err($crate::Failure::from)?;)?
                Ok(value)
            }
        }

        impl $crate::Field for $name {
            fn declare(_arg: $crate::Arg, _field: &'static str) -> Vec<$crate::Arg> {
                <$name as $crate::Arguments>::declarations()
            }

            fn read(
                matches: &$crate::Matches<'_>,
                _field: &'static str,
            ) -> Result<Self, $crate::Failure> {
                <$name as $crate::Arguments>::from_matches(matches)
            }
        }
    };
    (@spec) => {
        $crate::Arg::flag()
    };
    (@spec $spec:expr) => {
        $spec
    };
}
