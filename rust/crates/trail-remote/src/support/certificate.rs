//! The X.509 certificates of the remote identity: what it writes into them, in the encoding the
//! device's library reads, and what it reads back from one.

use std::time::SystemTime;

use crate::support::dates;
use crate::support::der::{self, Identifier, Reader, oid};

/// `digitalSignature`, the first bit of a KeyUsage.
pub(crate) const DIGITAL_SIGNATURE: u8 = 0x80;
/// `keyCertSign`, the sixth bit.
pub(crate) const KEY_CERT_SIGN: u8 = 0x04;
/// `cRLSign`, the seventh bit.
pub(crate) const CRL_SIGN: u8 = 0x02;

/// What a certificate says before it is signed.
pub(crate) struct CertificateFields<'a> {
    /// The serial number's big-endian magnitude.
    pub(crate) serial_number: &'a [u8],
    pub(crate) not_before: SystemTime,
    pub(crate) not_after: SystemTime,
    /// The issuer's Name, DER.
    pub(crate) issuer: &'a [u8],
    /// The subject's Name, DER.
    pub(crate) subject: &'a [u8],
    pub(crate) subject_public_key_info: &'a [u8],
    /// Each extension, DER.
    pub(crate) extensions: &'a [Vec<u8>],
}

/// A Name of a single common name, as a UTF8String.
pub(crate) fn common_name(name: &str) -> Vec<u8> {
    der::sequence(&[&der::set(&[&der::sequence(&[
        &der::object_identifier_encoding(oid::COMMON_NAME),
        &der::encode(der::UTF8_STRING, name.as_bytes()),
    ])])])
}

fn extension(identifier: &[u8], critical: bool, value: &[u8]) -> Vec<u8> {
    let identifier = der::object_identifier_encoding(identifier);
    let value = der::encode(der::OCTET_STRING, value);
    if critical {
        der::sequence(&[&identifier, &der::boolean_true(), &value])
    } else {
        der::sequence(&[&identifier, &value])
    }
}

/// The critical BasicConstraints of an authority that issues only end-entity certificates.
pub(crate) fn authority_basic_constraints(maximum_path_length: u8) -> Vec<u8> {
    let value = der::sequence(&[&der::boolean_true(), &der::small_integer_encoding(maximum_path_length)]);
    extension(oid::BASIC_CONSTRAINTS, true, &value)
}

/// The critical BasicConstraints of a certificate that is no authority: `cA` left at its default.
pub(crate) fn end_entity_basic_constraints() -> Vec<u8> {
    extension(oid::BASIC_CONSTRAINTS, true, &der::sequence(&[]))
}

/// A critical KeyUsage of the bits in `usage` (the first eight bits only), its unused bits the
/// trailing zeros.
pub(crate) fn key_usage(usage: u8) -> Vec<u8> {
    let unused_bits = u8::try_from(usage.trailing_zeros()).unwrap_or(0);
    extension(oid::KEY_USAGE, true, &der::bit_string_encoding(unused_bits, &[usage]))
}

/// A non-critical ExtendedKeyUsage of `purposes`, in order.
pub(crate) fn extended_key_usage(purposes: &[&[u8]]) -> Vec<u8> {
    let identifiers: Vec<Vec<u8>> = purposes.iter().map(|purpose| der::object_identifier_encoding(purpose)).collect();
    let parts: Vec<&[u8]> = identifiers.iter().map(Vec::as_slice).collect();
    extension(oid::EXTENDED_KEY_USAGE, false, &der::sequence(&parts))
}

/// The TBSCertificate of a version 3 certificate signed with ECDSA over SHA-256; `None` when a
/// date has no certificate time.
pub(crate) fn tbs_certificate(fields: &CertificateFields<'_>) -> Option<Vec<u8>> {
    let time = |date: SystemTime| -> Option<Vec<u8>> {
        let (tag, text) = dates::certificate_time(dates::certificate_seconds(date))?;
        Some(der::encode(tag, text.as_bytes()))
    };
    let validity = der::sequence(&[&time(fields.not_before)?, &time(fields.not_after)?]);
    let extension_parts: Vec<&[u8]> = fields.extensions.iter().map(Vec::as_slice).collect();
    Some(der::sequence(&[
        &der::explicit(0, &der::small_integer_encoding(2)),
        &der::unsigned_integer_encoding(fields.serial_number),
        &ecdsa_with_sha256(),
        fields.issuer,
        &validity,
        fields.subject,
        fields.subject_public_key_info,
        &der::explicit(3, &der::sequence(&extension_parts)),
    ]))
}

/// The certificate of `tbs` and its DER ECDSA signature.
pub(crate) fn signed_certificate(tbs: &[u8], signature: &[u8]) -> Vec<u8> {
    der::sequence(&[tbs, &ecdsa_with_sha256(), &der::bit_string_encoding(0, signature)])
}

fn ecdsa_with_sha256() -> Vec<u8> {
    der::sequence(&[&der::object_identifier_encoding(oid::ECDSA_WITH_SHA256)])
}

/// The parts of a certificate the identity compares and checks.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct CertificateParts {
    /// The subject's Name, DER.
    pub(crate) subject: Vec<u8>,
    /// The issuer's Name, DER.
    pub(crate) issuer: Vec<u8>,
    pub(crate) subject_public_key_info: Vec<u8>,
    pub(crate) not_before: SystemTime,
    pub(crate) not_after: SystemTime,
}

/// The parts of a DER certificate; `None` when the bytes are not exactly one certificate.
pub(crate) fn read_certificate(certificate_der: &[u8]) -> Option<CertificateParts> {
    let (rest, certificate) = x509_parser::parse_x509_certificate(certificate_der).ok()?;
    if !rest.is_empty() {
        return None;
    }
    let validity = certificate.validity();
    Some(CertificateParts {
        subject: certificate.subject().as_raw().to_vec(),
        issuer: certificate.issuer().as_raw().to_vec(),
        subject_public_key_info: certificate.public_key().raw.to_vec(),
        not_before: dates::from_unix_seconds(validity.not_before.timestamp() as f64),
        not_after: dates::from_unix_seconds(validity.not_after.timestamp() as f64),
    })
}

/// The uncompressed point of a P-256 SubjectPublicKeyInfo, checked to lie on the curve; `None` for
/// any other key or encoding.
pub(crate) fn p256_point(subject_public_key_info: &[u8]) -> Option<[u8; 65]> {
    let mut top = Reader::new(subject_public_key_info);
    let info = top.expect(Identifier::short(der::SEQUENCE)).ok()?;
    top.finish().ok()?;
    let mut parts = info.children().ok()?;
    let algorithm = parts.expect(Identifier::short(der::SEQUENCE)).ok()?;
    let key = der::bit_string(&parts.element().ok()?).ok()?;
    parts.finish().ok()?;
    let mut algorithm_parts = algorithm.children().ok()?;
    let algorithm_identifier = der::object_identifier(&algorithm_parts.element().ok()?).ok()?;
    let curve = der::object_identifier(&algorithm_parts.element().ok()?).ok()?;
    algorithm_parts.finish().ok()?;
    if algorithm_identifier != oid::EC_PUBLIC_KEY || curve != oid::PRIME256V1 || key.unused_bits != 0 {
        return None;
    }
    let point: [u8; 65] = key.bytes.try_into().ok()?;
    if point[0] != 0x04 {
        return None;
    }
    p256::ecdsa::VerifyingKey::from_sec1_bytes(&point).ok()?;
    Some(point)
}
