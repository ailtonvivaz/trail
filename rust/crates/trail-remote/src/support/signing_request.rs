//! A pairing device's certificate signing request (PKCS #10), read as the device's own X.509
//! library reads one: the same structure is required, the same key and signature algorithms are
//! known, and a P-256 key must be a point on the curve. Only what the daemon uses is kept.

use p256::ecdsa::signature::hazmat::PrehashVerifier;
use sha2::{Digest, Sha256, Sha384, Sha512};

use crate::support::der::{self, DerError, DerResult, Element, Identifier, Reader, oid};

/// The bytes are not a signing request the device's library would read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct MalformedSigningRequest;

impl From<DerError> for MalformedSigningRequest {
    fn from(_: DerError) -> Self {
        Self
    }
}

/// The public key a request carries.
#[derive(Debug, Clone)]
pub(crate) enum RequestPublicKey {
    /// An uncompressed P-256 point (`04 ‖ X ‖ Y`), on the curve.
    P256 { point: [u8; 65], key: p256::ecdsa::VerifyingKey },
    /// A key of another kind the library knows (P-384, P-521, RSA, Ed25519).
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SignatureAlgorithm {
    EcdsaWithSha256,
    EcdsaWithSha384,
    EcdsaWithSha512,
    Rsa,
    Ed25519,
}

#[derive(Debug, Clone)]
enum RequestSignature {
    /// `r` and `s` without leading zeros.
    Ecdsa { r: Vec<u8>, s: Vec<u8> },
    Other,
}

/// A parsed signing request.
#[derive(Debug, Clone)]
pub(crate) struct SigningRequest {
    info: Vec<u8>,
    algorithm: SignatureAlgorithm,
    signature: RequestSignature,
    pub(crate) public_key: RequestPublicKey,
}

impl SigningRequest {
    pub(crate) fn parse(der_bytes: &[u8]) -> Result<Self, MalformedSigningRequest> {
        let mut top = Reader::new(der_bytes);
        let root = top.expect(Identifier::short(der::SEQUENCE))?;
        top.finish()?;
        let mut nodes = root.children()?;
        let info = nodes.expect(Identifier::short(der::SEQUENCE))?;
        let algorithm_node = nodes.expect(Identifier::short(der::SEQUENCE))?;
        let signature_node = nodes.element()?;
        nodes.finish()?;

        let public_key = parse_info(&info)?;
        let algorithm = signature_algorithm(&algorithm_node)?;
        let bits = der::bit_string(&signature_node)?;
        let signature = match algorithm {
            SignatureAlgorithm::EcdsaWithSha256 | SignatureAlgorithm::EcdsaWithSha384 | SignatureAlgorithm::EcdsaWithSha512 => {
                let (r, s) = ecdsa_signature(bits.bytes)?;
                RequestSignature::Ecdsa { r, s }
            }
            SignatureAlgorithm::Rsa => RequestSignature::Other,
            SignatureAlgorithm::Ed25519 => {
                if bits.unused_bits != 0 {
                    return Err(MalformedSigningRequest);
                }
                RequestSignature::Other
            }
        };
        Ok(Self { info: info.encoded.to_vec(), algorithm, signature, public_key })
    }

    /// The P-256 key, when the request has one.
    pub(crate) fn p256_point(&self) -> Option<&[u8; 65]> {
        match &self.public_key {
            RequestPublicKey::P256 { point, .. } => Some(point),
            RequestPublicKey::Other => None,
        }
    }

    /// Whether the request's own key signed it. Only a P-256 key with an ECDSA signature over
    /// SHA-256, SHA-384 or SHA-512 can say yes.
    pub(crate) fn is_valid_signature(&self) -> bool {
        let RequestPublicKey::P256 { key, .. } = &self.public_key else { return false };
        let RequestSignature::Ecdsa { r, s } = &self.signature else { return false };
        let (Some(r), Some(s)) = (field_bytes(r), field_bytes(s)) else { return false };
        let Ok(signature) = p256::ecdsa::Signature::from_scalars(r, s) else { return false };
        let digest: Vec<u8> = match self.algorithm {
            SignatureAlgorithm::EcdsaWithSha256 => Sha256::digest(&self.info).to_vec(),
            SignatureAlgorithm::EcdsaWithSha384 => Sha384::digest(&self.info).to_vec(),
            SignatureAlgorithm::EcdsaWithSha512 => Sha512::digest(&self.info).to_vec(),
            SignatureAlgorithm::Rsa | SignatureAlgorithm::Ed25519 => return false,
        };
        key.verify_prehash(&digest, &signature).is_ok()
    }
}

/// The SubjectPublicKeyInfo DER of an uncompressed P-256 point: the form a certificate carries and
/// the TLS layer reads back from the device's certificate.
pub(crate) fn p256_subject_public_key_info(point: &[u8; 65]) -> Vec<u8> {
    let algorithm = der::sequence(&[
        &der::object_identifier_encoding(oid::EC_PUBLIC_KEY),
        &der::object_identifier_encoding(oid::PRIME256V1),
    ]);
    der::sequence(&[&algorithm, &der::bit_string_encoding(0, point)])
}

/// A 32-byte scalar from a magnitude, or `None` when it does not fit.
fn field_bytes(magnitude: &[u8]) -> Option<p256::FieldBytes> {
    if magnitude.len() > 32 {
        return None;
    }
    let mut bytes = [0u8; 32];
    bytes[32 - magnitude.len()..].copy_from_slice(magnitude);
    Some(p256::FieldBytes::from(bytes))
}

fn parse_info(info: &Element<'_>) -> Result<RequestPublicKey, MalformedSigningRequest> {
    let mut nodes = info.children()?;
    // Any version reads; only its encoding is checked.
    der::small_integer(&nodes.element()?)?;
    parse_name(&nodes.expect(Identifier::short(der::SEQUENCE))?)?;
    let public_key = parse_subject_public_key_info(&nodes.expect(Identifier::short(der::SEQUENCE))?)?;
    let attributes = nodes.expect(Identifier { flags: der::CONTEXT_SPECIFIC | der::CONSTRUCTED, number: 0 })?;
    let mut attribute_nodes = attributes.children()?;
    while let Some(attribute) = attribute_nodes.next_element()? {
        if attribute.identifier != Identifier::short(der::SEQUENCE) {
            return Err(MalformedSigningRequest);
        }
        let mut parts = attribute.children()?;
        der::object_identifier(&parts.element()?)?;
        let values = parts.expect(Identifier::short(der::SET))?;
        let mut value_nodes = values.children()?;
        while value_nodes.next_element()?.is_some() {}
        parts.finish()?;
    }
    nodes.finish()?;
    Ok(public_key)
}

/// A Name: a sequence of sets of `{ type, value }` pairs, whatever the values hold.
fn parse_name(name: &Element<'_>) -> DerResult<()> {
    let mut relative_names = name.children()?;
    while let Some(relative) = relative_names.next_element()? {
        if relative.identifier != Identifier::short(der::SET) {
            return Err(DerError);
        }
        let mut attributes = relative.children()?;
        while let Some(attribute) = attributes.next_element()? {
            if attribute.identifier != Identifier::short(der::SEQUENCE) {
                return Err(DerError);
            }
            let mut parts = attribute.children()?;
            der::object_identifier(&parts.element()?)?;
            parts.element()?;
            parts.finish()?;
        }
    }
    Ok(())
}

/// An AlgorithmIdentifier: its OID and the encoding of its parameters, if any.
fn algorithm_identifier<'a>(node: &Element<'a>) -> DerResult<(&'a [u8], Option<&'a [u8]>)> {
    let mut parts = node.children()?;
    let algorithm = der::object_identifier(&parts.element()?)?;
    let parameters = parts.next_element()?.map(|element| element.encoded);
    parts.finish()?;
    Ok((algorithm, parameters))
}

fn parse_subject_public_key_info(node: &Element<'_>) -> Result<RequestPublicKey, MalformedSigningRequest> {
    let mut parts = node.children()?;
    let (algorithm, parameters) = algorithm_identifier(&parts.expect(Identifier::short(der::SEQUENCE))?)?;
    let key = der::bit_string(&parts.element()?)?;
    parts.finish()?;
    let named_curve = |curve: &[u8]| parameters == Some(der::object_identifier_encoding(curve).as_slice());
    let null = der::encode(der::NULL, &[]);
    if algorithm == oid::EC_PUBLIC_KEY && named_curve(oid::PRIME256V1) {
        let point: [u8; 65] = key.bytes.try_into().map_err(|_| MalformedSigningRequest)?;
        if point[0] != 0x04 {
            return Err(MalformedSigningRequest);
        }
        let verifying = p256::ecdsa::VerifyingKey::from_sec1_bytes(&point).map_err(|_| MalformedSigningRequest)?;
        return Ok(RequestPublicKey::P256 { point, key: verifying });
    }
    let well_formed = if algorithm == oid::EC_PUBLIC_KEY && named_curve(oid::SECP384R1) {
        key.bytes.len() == 97 && key.bytes[0] == 0x04
    } else if algorithm == oid::EC_PUBLIC_KEY && named_curve(oid::SECP521R1) {
        key.bytes.len() == 133 && key.bytes[0] == 0x04
    } else if algorithm == oid::RSA_ENCRYPTION && parameters == Some(null.as_slice()) {
        rsa_public_key_is_usable(key.bytes)
    } else if algorithm == oid::ED25519 && parameters.is_none() {
        key.bytes.len() == 32
    } else {
        false
    };
    if well_formed { Ok(RequestPublicKey::Other) } else { Err(MalformedSigningRequest) }
}

/// A PKCS #1 RSA public key of at least 2048 bits: smaller ones are not read at all.
fn rsa_public_key_is_usable(bytes: &[u8]) -> bool {
    let read = || -> DerResult<bool> {
        let mut top = Reader::new(bytes);
        let sequence = top.expect(Identifier::short(der::SEQUENCE))?;
        top.finish()?;
        let mut parts = sequence.children()?;
        let modulus = der::unsigned_integer(&parts.element()?)?;
        der::unsigned_integer(&parts.element()?)?;
        parts.finish()?;
        let bits = modulus.len() * 8 - modulus.first().map_or(8, |first| first.leading_zeros() as usize);
        Ok(bits >= 2048)
    };
    read().unwrap_or(false)
}

fn signature_algorithm(node: &Element<'_>) -> Result<SignatureAlgorithm, MalformedSigningRequest> {
    let (algorithm, parameters) = algorithm_identifier(node)?;
    let null = der::encode(der::NULL, &[]);
    let rsa_parameters = parameters.is_none() || parameters == Some(null.as_slice());
    let found = match algorithm {
        oid::ECDSA_WITH_SHA256 if parameters.is_none() => SignatureAlgorithm::EcdsaWithSha256,
        oid::ECDSA_WITH_SHA384 if parameters.is_none() => SignatureAlgorithm::EcdsaWithSha384,
        oid::ECDSA_WITH_SHA512 if parameters.is_none() => SignatureAlgorithm::EcdsaWithSha512,
        oid::SHA1_WITH_RSA | oid::SHA256_WITH_RSA | oid::SHA384_WITH_RSA | oid::SHA512_WITH_RSA if rsa_parameters => {
            SignatureAlgorithm::Rsa
        }
        oid::ED25519 if parameters.is_none() => SignatureAlgorithm::Ed25519,
        _ => return Err(MalformedSigningRequest),
    };
    Ok(found)
}

/// `SEQUENCE { r INTEGER, s INTEGER }`, both non-negative.
fn ecdsa_signature(bytes: &[u8]) -> DerResult<(Vec<u8>, Vec<u8>)> {
    let mut top = Reader::new(bytes);
    let sequence = top.expect(Identifier::short(der::SEQUENCE))?;
    top.finish()?;
    let mut parts = sequence.children()?;
    let r = der::unsigned_integer(&parts.element()?)?;
    let s = der::unsigned_integer(&parts.element()?)?;
    parts.finish()?;
    let trim = |value: &[u8]| -> Vec<u8> { value.iter().copied().skip_while(|&octet| octet == 0).collect() };
    Ok((trim(r), trim(s)))
}

#[cfg(test)]
pub(crate) mod test_support {
    use super::*;
    use ring::rand::SystemRandom;
    use ring::signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair, KeyPair};

    /// A P-256 key for tests, as a device would hold it.
    pub(crate) struct TestKey {
        pub(crate) pair: EcdsaKeyPair,
        pub(crate) pkcs8: Vec<u8>,
    }

    impl TestKey {
        pub(crate) fn generate() -> Self {
            let random = SystemRandom::new();
            let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &random).expect("key generation");
            let pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, pkcs8.as_ref(), &random)
                .expect("generated key reads back");
            Self { pair, pkcs8: pkcs8.as_ref().to_vec() }
        }

        pub(crate) fn point(&self) -> [u8; 65] {
            self.pair.public_key().as_ref().try_into().expect("P-256 points are 65 bytes")
        }

        pub(crate) fn subject_public_key_info(&self) -> Vec<u8> {
            p256_subject_public_key_info(&self.point())
        }

        /// A signing request for this key with the subject `CN=<common_name>`.
        pub(crate) fn signing_request(&self, common_name: &str) -> Vec<u8> {
            let subject = der::sequence(&[&der::set(&[&der::sequence(&[
                &der::object_identifier_encoding(oid::COMMON_NAME),
                &der::encode(der::UTF8_STRING, common_name.as_bytes()),
            ])])]);
            let info = der::sequence(&[
                &der::small_integer_encoding(0),
                &subject,
                &self.subject_public_key_info(),
                &der::encode(der::CONTEXT_SPECIFIC | der::CONSTRUCTED, &[]),
            ]);
            let signature = self.pair.sign(&SystemRandom::new(), &info).expect("signing");
            der::sequence(&[
                &info,
                &der::sequence(&[&der::object_identifier_encoding(oid::ECDSA_WITH_SHA256)]),
                &der::bit_string_encoding(0, signature.as_ref()),
            ])
        }
    }
}

#[cfg(test)]
mod tests {
    use super::test_support::TestKey;
    use super::*;

    #[test]
    fn a_request_signed_by_its_own_key_is_valid_and_keeps_its_point() {
        let key = TestKey::generate();
        let request = SigningRequest::parse(&key.signing_request("iPhone")).unwrap();
        assert!(request.is_valid_signature());
        assert_eq!(request.p256_point(), Some(&key.point()));
        assert_eq!(p256_subject_public_key_info(&key.point()).len(), 91);
    }

    #[test]
    fn a_flipped_signature_byte_is_invalid_not_malformed() {
        let mut bytes = TestKey::generate().signing_request("iPhone");
        let index = bytes.len() - 2;
        bytes[index] ^= 0x01;
        let request = SigningRequest::parse(&bytes).unwrap();
        assert!(!request.is_valid_signature());
    }

    #[test]
    fn garbage_and_trailing_bytes_are_malformed() {
        assert!(SigningRequest::parse(&[1, 2, 3]).is_err());
        let mut bytes = TestKey::generate().signing_request("iPhone");
        bytes.push(0);
        assert!(SigningRequest::parse(&bytes).is_err());
    }
}
