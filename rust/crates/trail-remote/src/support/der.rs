//! Distinguished Encoding Rules, strictly: what the remote identity writes into certificates and
//! reads from a pairing device's signing request.
//!
//! The reader refuses what DER forbids (an indefinite or longer than needed length, a tag number
//! in the long form when the short one fits, an INTEGER in more octets than needed), so a
//! request is read the same way the device's own library reads it.

/// The class bits of an identifier octet.
pub(crate) const CONTEXT_SPECIFIC: u8 = 0x80;
pub(crate) const CONSTRUCTED: u8 = 0x20;

pub(crate) const BOOLEAN: u8 = 0x01;
pub(crate) const INTEGER: u8 = 0x02;
pub(crate) const BIT_STRING: u8 = 0x03;
pub(crate) const OCTET_STRING: u8 = 0x04;
pub(crate) const NULL: u8 = 0x05;
pub(crate) const OBJECT_IDENTIFIER: u8 = 0x06;
pub(crate) const UTF8_STRING: u8 = 0x0C;
pub(crate) const UTC_TIME: u8 = 0x17;
pub(crate) const GENERALIZED_TIME: u8 = 0x18;
pub(crate) const SEQUENCE: u8 = 0x30;
pub(crate) const SET: u8 = 0x31;

/// Object identifiers, as their DER contents.
pub(crate) mod oid {
    pub(crate) const EC_PUBLIC_KEY: &[u8] = &[0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01];
    pub(crate) const PRIME256V1: &[u8] = &[0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07];
    pub(crate) const SECP384R1: &[u8] = &[0x2B, 0x81, 0x04, 0x00, 0x22];
    pub(crate) const SECP521R1: &[u8] = &[0x2B, 0x81, 0x04, 0x00, 0x23];
    pub(crate) const RSA_ENCRYPTION: &[u8] = &[0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01];
    pub(crate) const ED25519: &[u8] = &[0x2B, 0x65, 0x70];
    pub(crate) const ECDSA_WITH_SHA256: &[u8] = &[0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02];
    pub(crate) const ECDSA_WITH_SHA384: &[u8] = &[0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x03];
    pub(crate) const ECDSA_WITH_SHA512: &[u8] = &[0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x04];
    pub(crate) const SHA1_WITH_RSA: &[u8] = &[0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x05];
    pub(crate) const SHA256_WITH_RSA: &[u8] = &[0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B];
    pub(crate) const SHA384_WITH_RSA: &[u8] = &[0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0C];
    pub(crate) const SHA512_WITH_RSA: &[u8] = &[0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0D];
    pub(crate) const COMMON_NAME: &[u8] = &[0x55, 0x04, 0x03];
    pub(crate) const BASIC_CONSTRAINTS: &[u8] = &[0x55, 0x1D, 0x13];
    pub(crate) const KEY_USAGE: &[u8] = &[0x55, 0x1D, 0x0F];
    pub(crate) const EXTENDED_KEY_USAGE: &[u8] = &[0x55, 0x1D, 0x25];
    pub(crate) const SERVER_AUTH: &[u8] = &[0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01];
    pub(crate) const CLIENT_AUTH: &[u8] = &[0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02];
}

/// Why bytes are not the DER they should be. Says nothing of their content.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct DerError;

pub(crate) type DerResult<T> = Result<T, DerError>;

/// An identifier: class and constructed bits, and the tag number.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Identifier {
    /// The class and constructed bits of the first octet (`0xE0` of it).
    pub(crate) flags: u8,
    pub(crate) number: u32,
}

impl Identifier {
    /// The identifier of a one-octet tag (`0x30` for SEQUENCE).
    pub(crate) const fn short(octet: u8) -> Self {
        Self { flags: octet & 0xE0, number: (octet & 0x1F) as u32 }
    }

    pub(crate) fn is_constructed(self) -> bool {
        self.flags & CONSTRUCTED != 0
    }
}

/// One element: its identifier, its contents and its whole encoding.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Element<'a> {
    pub(crate) identifier: Identifier,
    pub(crate) contents: &'a [u8],
    pub(crate) encoded: &'a [u8],
}

impl<'a> Element<'a> {
    /// The elements inside a constructed element.
    pub(crate) fn children(&self) -> DerResult<Reader<'a>> {
        if !self.identifier.is_constructed() {
            return Err(DerError);
        }
        Ok(Reader::new(self.contents))
    }
}

/// Reads consecutive elements.
#[derive(Debug, Clone)]
pub(crate) struct Reader<'a> {
    data: &'a [u8],
}

impl<'a> Reader<'a> {
    pub(crate) fn new(data: &'a [u8]) -> Self {
        Self { data }
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.data.is_empty()
    }

    /// The next element, or `None` at the end.
    pub(crate) fn next_element(&mut self) -> DerResult<Option<Element<'a>>> {
        if self.data.is_empty() {
            return Ok(None);
        }
        let start = self.data;
        let (identifier, after_identifier) = read_identifier(start)?;
        let (length, after_length) = read_length(after_identifier)?;
        if after_length.len() < length {
            return Err(DerError);
        }
        let header = start.len() - after_length.len();
        let element = Element {
            identifier,
            contents: &after_length[..length],
            encoded: &start[..header + length],
        };
        self.data = &after_length[length..];
        Ok(Some(element))
    }

    /// The next element, which must exist.
    pub(crate) fn element(&mut self) -> DerResult<Element<'a>> {
        self.next_element()?.ok_or(DerError)
    }

    /// The next element, which must carry `identifier`.
    pub(crate) fn expect(&mut self, identifier: Identifier) -> DerResult<Element<'a>> {
        let element = self.element()?;
        if element.identifier != identifier {
            return Err(DerError);
        }
        Ok(element)
    }

    /// The next element when it carries `identifier`; nothing is read otherwise.
    pub(crate) fn optional(&mut self, identifier: Identifier) -> DerResult<Option<Element<'a>>> {
        let mut peek = self.clone();
        match peek.next_element()? {
            Some(element) if element.identifier == identifier => {
                *self = peek;
                Ok(Some(element))
            }
            _ => Ok(None),
        }
    }

    /// Fails unless every element was read.
    pub(crate) fn finish(&self) -> DerResult<()> {
        if self.data.is_empty() { Ok(()) } else { Err(DerError) }
    }
}

fn read_identifier(data: &[u8]) -> DerResult<(Identifier, &[u8])> {
    let (&first, mut rest) = data.split_first().ok_or(DerError)?;
    let flags = first & 0xE0;
    if first & 0x1F != 0x1F {
        return Ok((Identifier { flags, number: u32::from(first & 0x1F) }, rest));
    }
    // The long form: base-128 octets, the first of which may not be zero, for numbers of 31 and up.
    let mut number: u32 = 0;
    let mut octets = 0;
    loop {
        let (&octet, after) = rest.split_first().ok_or(DerError)?;
        rest = after;
        if octets == 0 && octet == 0x80 {
            return Err(DerError);
        }
        octets += 1;
        if octets > 4 {
            return Err(DerError);
        }
        number = (number << 7) | u32::from(octet & 0x7F);
        if octet & 0x80 == 0 {
            break;
        }
    }
    if number < 0x1F {
        return Err(DerError);
    }
    Ok((Identifier { flags, number }, rest))
}

fn read_length(data: &[u8]) -> DerResult<(usize, &[u8])> {
    let (&first, rest) = data.split_first().ok_or(DerError)?;
    if first < 0x80 {
        return Ok((usize::from(first), rest));
    }
    let count = usize::from(first & 0x7F);
    // 0x80 alone is the indefinite length, which DER forbids.
    if count == 0 || count > std::mem::size_of::<usize>() || rest.len() < count {
        return Err(DerError);
    }
    let (octets, rest) = rest.split_at(count);
    if octets[0] == 0 {
        return Err(DerError);
    }
    let length = octets.iter().fold(0usize, |value, &octet| (value << 8) | usize::from(octet));
    if length < 0x80 {
        return Err(DerError);
    }
    Ok((length, rest))
}

/// The magnitude of a non-negative INTEGER, without its leading zero: what an unsigned big
/// integer holds. A negative one, or one in more octets than needed, is refused.
pub(crate) fn unsigned_integer<'a>(element: &Element<'a>) -> DerResult<&'a [u8]> {
    if element.identifier != Identifier::short(INTEGER) {
        return Err(DerError);
    }
    let bytes = minimal_integer(element.contents)?;
    match bytes {
        [first, ..] if first & 0x80 != 0 => Err(DerError),
        [0x00, rest @ ..] if !rest.is_empty() => Ok(rest),
        _ => Ok(bytes),
    }
}

/// A signed INTEGER that fits 64 bits.
pub(crate) fn small_integer(element: &Element<'_>) -> DerResult<i64> {
    if element.identifier != Identifier::short(INTEGER) {
        return Err(DerError);
    }
    let bytes = minimal_integer(element.contents)?;
    if bytes.len() > 8 {
        return Err(DerError);
    }
    let negative = bytes[0] & 0x80 != 0;
    let mut value: i64 = if negative { -1 } else { 0 };
    for &octet in bytes {
        value = (value << 8) | i64::from(octet);
    }
    Ok(value)
}

fn minimal_integer(bytes: &[u8]) -> DerResult<&[u8]> {
    match bytes {
        [] => Err(DerError),
        [0x00, second, ..] if second & 0x80 == 0 => Err(DerError),
        [0xFF, second, ..] if second & 0x80 != 0 => Err(DerError),
        _ => Ok(bytes),
    }
}

/// The octets of a BIT STRING, whose unused trailing bits must be zero.
pub(crate) fn bit_string<'a>(element: &Element<'a>) -> DerResult<BitString<'a>> {
    if element.identifier != Identifier::short(BIT_STRING) {
        return Err(DerError);
    }
    let (&unused, bytes) = element.contents.split_first().ok_or(DerError)?;
    if unused > 7 || (bytes.is_empty() && unused != 0) {
        return Err(DerError);
    }
    if let Some(&last) = bytes.last() {
        let mask = (1u16 << unused) as u8;
        if last & mask.wrapping_sub(1) != 0 {
            return Err(DerError);
        }
    }
    Ok(BitString { unused_bits: unused, bytes })
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct BitString<'a> {
    pub(crate) unused_bits: u8,
    pub(crate) bytes: &'a [u8],
}

/// The contents of an OBJECT IDENTIFIER, checked to be a well formed one.
pub(crate) fn object_identifier<'a>(element: &Element<'a>) -> DerResult<&'a [u8]> {
    if element.identifier != Identifier::short(OBJECT_IDENTIFIER) {
        return Err(DerError);
    }
    let contents = element.contents;
    let Some(&last) = contents.last() else { return Err(DerError) };
    if last & 0x80 != 0 {
        return Err(DerError);
    }
    // A subidentifier may not start with a padding octet.
    let mut at_start = true;
    for &octet in contents {
        if at_start && octet == 0x80 {
            return Err(DerError);
        }
        at_start = octet & 0x80 == 0;
    }
    Ok(contents)
}

// MARK: - Writing

/// `tag`, a definite length and `contents`.
pub(crate) fn encode(tag: u8, contents: &[u8]) -> Vec<u8> {
    let mut output = Vec::with_capacity(contents.len() + 6);
    output.push(tag);
    push_length(&mut output, contents.len());
    output.extend_from_slice(contents);
    output
}

fn push_length(output: &mut Vec<u8>, length: usize) {
    if length < 0x80 {
        output.push(length as u8);
        return;
    }
    let octets: Vec<u8> = length.to_be_bytes().into_iter().skip_while(|&octet| octet == 0).collect();
    output.push(0x80 | octets.len() as u8);
    output.extend_from_slice(&octets);
}

/// A constructed element of the parts in order.
pub(crate) fn constructed(tag: u8, parts: &[&[u8]]) -> Vec<u8> {
    encode(tag, &parts.concat())
}

pub(crate) fn sequence(parts: &[&[u8]]) -> Vec<u8> {
    constructed(SEQUENCE, parts)
}

pub(crate) fn set(parts: &[&[u8]]) -> Vec<u8> {
    constructed(SET, parts)
}

/// A non-negative INTEGER of a big-endian magnitude: leading zeros go, and a zero octet leads a
/// magnitude whose top bit is set.
pub(crate) fn unsigned_integer_encoding(magnitude: &[u8]) -> Vec<u8> {
    let trimmed: &[u8] = {
        let start = magnitude.iter().position(|&octet| octet != 0).unwrap_or(magnitude.len());
        &magnitude[start..]
    };
    let mut contents = Vec::with_capacity(trimmed.len() + 1);
    if trimmed.first().is_none_or(|&first| first & 0x80 != 0) {
        contents.push(0);
    }
    contents.extend_from_slice(trimmed);
    encode(INTEGER, &contents)
}

pub(crate) fn small_integer_encoding(value: u8) -> Vec<u8> {
    unsigned_integer_encoding(&[value])
}

pub(crate) fn object_identifier_encoding(contents: &[u8]) -> Vec<u8> {
    encode(OBJECT_IDENTIFIER, contents)
}

pub(crate) fn bit_string_encoding(unused_bits: u8, bytes: &[u8]) -> Vec<u8> {
    let mut contents = Vec::with_capacity(bytes.len() + 1);
    contents.push(unused_bits);
    contents.extend_from_slice(bytes);
    encode(BIT_STRING, &contents)
}

pub(crate) fn boolean_true() -> Vec<u8> {
    encode(BOOLEAN, &[0xFF])
}

/// `[number] EXPLICIT`: a constructed context-specific element around `contents`.
pub(crate) fn explicit(number: u8, contents: &[u8]) -> Vec<u8> {
    encode(CONTEXT_SPECIFIC | CONSTRUCTED | number, contents)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lengths_and_integers_keep_to_the_fewest_octets() {
        assert_eq!(encode(OCTET_STRING, &[1, 2]), vec![0x04, 0x02, 1, 2]);
        let long = encode(OCTET_STRING, &[7; 200]);
        assert_eq!(&long[..3], &[0x04, 0x81, 200]);
        assert_eq!(unsigned_integer_encoding(&[0, 0, 0x7F]), vec![0x02, 0x01, 0x7F]);
        assert_eq!(unsigned_integer_encoding(&[0x80]), vec![0x02, 0x02, 0x00, 0x80]);
        assert_eq!(unsigned_integer_encoding(&[]), vec![0x02, 0x01, 0x00]);
        assert_eq!(small_integer_encoding(2), vec![0x02, 0x01, 0x02]);
    }

    #[test]
    fn the_reader_refuses_what_der_forbids() {
        // Indefinite length.
        assert!(Reader::new(&[0x30, 0x80, 0x00, 0x00]).next_element().is_err());
        // A long length that fits the short form.
        assert!(Reader::new(&[0x04, 0x81, 0x01, 0x00]).next_element().is_err());
        // Contents past the end.
        assert!(Reader::new(&[0x04, 0x05, 0x00]).next_element().is_err());
        // An INTEGER with a padding octet.
        let padded = Reader::new(&[0x02, 0x02, 0x00, 0x01]).element().unwrap();
        assert!(unsigned_integer(&padded).is_err());
        // A negative INTEGER is no magnitude.
        let negative = Reader::new(&[0x02, 0x01, 0x80]).element().unwrap();
        assert!(unsigned_integer(&negative).is_err());
        assert_eq!(small_integer(&negative), Ok(-128));
        let positive = Reader::new(&[0x02, 0x02, 0x00, 0x80]).element().unwrap();
        assert_eq!(unsigned_integer(&positive), Ok(&[0x80][..]));
        // Set bits among the unused ones of a BIT STRING.
        let bits = Reader::new(&[0x03, 0x02, 0x01, 0x01]).element().unwrap();
        assert!(bit_string(&bits).is_err());
    }

    #[test]
    fn a_long_tag_number_reads_and_a_short_one_in_long_form_does_not() {
        let mut reader = Reader::new(&[0x9F, 0x20, 0x00]);
        let element = reader.element().unwrap();
        assert_eq!(element.identifier.number, 0x20);
        assert!(Reader::new(&[0x9F, 0x05, 0x00]).next_element().is_err());
    }
}
