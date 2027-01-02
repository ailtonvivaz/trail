//! Nearby pairing: the computer draws six digits, the person enters them on the device, and each side
//! proves to the other that it knows them. The digits never travel, and a message gives whoever
//! receives it one guess at most.
//!
//! The protocol is OPAQUE-3DH (RFC 9807) over ristretto255 and SHA-512, from `opaque-ke`; nothing here
//! computes on the curve. The computer is the server and the device the client:
//!
//! 1. `DeviceAttempt::start` commits to the digits the person entered.
//! 2. `ComputerAttempt::answer` registers the computer's digits in memory, for this attempt alone, and answers
//!    with the computer's proof.
//! 3. `DeviceAttempt::check` checks that proof and only then makes the device's.
//! 4. `ComputerAttempt::confirm` checks the device's proof.
//!
//! Both sides feed in what they see of the connection (`ProofContext`). A computer in between shows the
//! device another authority and the real one another key, so no proof it carries across is accepted.
//!
//! The registration uses no password stretching (`Identity`). Stretching slows whoever steals a stored
//! registration; this one never leaves the memory where the digits themselves are, and goes with them.
//!
//! The same crate serves every system: no platform API, no I/O beyond the system's random source.

#![forbid(unsafe_code)]

use opaque_ke::ksf::Identity;
use opaque_ke::{
    CipherSuite, ClientLogin, ClientLoginFinishParameters, ClientRegistration, ClientRegistrationFinishParameters,
    CredentialFinalization, CredentialRequest, CredentialResponse, Identifiers, Ristretto255, ServerLogin,
    ServerLoginParameters, ServerRegistration, ServerSetup, TripleDh,
};
use rand::RngCore as _;
use rand::rngs::OsRng;
use zeroize::Zeroizing;

/// What both sides name this proof before they use it: a side that names another one, or none, is refused.
pub const NAME: &str = "opaque-ristretto255-sha512-v1";

/// The digits of a code.
pub const CODE_LENGTH: usize = 6;
/// The bytes of the device's first message, of the computer's answer and of the device's proof.
pub const START_LENGTH: usize = 96;
pub const ANSWER_LENGTH: usize = 320;
pub const PROOF_LENGTH: usize = 64;

const LABEL: &[u8] = b"trail.pair.nearby.v1";

/// The algorithms of the proof. Public for the tests that run the published vectors on them.
#[doc(hidden)]
pub struct Suite;

impl CipherSuite for Suite {
    type OprfCs = Ristretto255;
    type KeyExchange = TripleDh<Ristretto255, sha2::Sha512>;
    type Ksf = Identity;
}

/// What a proof is good for. Each side fills it with what it knows first hand, never with what the other says
/// it saw: the device, the authority its TLS connection met; the computer, its own.
#[derive(Debug, Clone, Copy)]
pub struct ProofContext<'a> {
    /// SHA-256 of the computer's TLS authority certificate.
    pub authority_fingerprint: &'a [u8; 32],
    /// SHA-256 of the device key's SubjectPublicKeyInfo.
    pub device_key_hash: &'a [u8; 32],
    pub request_id: &'a str,
    pub attempt: usize,
}

impl ProofContext<'_> {
    /// Every field with its length before it, so no two contexts share their bytes.
    fn bytes(&self) -> Vec<u8> {
        let attempt = (self.attempt as u64).to_be_bytes();
        let mut bytes = Vec::new();
        for field in
            [LABEL, self.authority_fingerprint, self.device_key_hash, self.request_id.as_bytes(), attempt.as_slice()]
        {
            bytes.extend_from_slice(&(field.len() as u32).to_be_bytes());
            bytes.extend_from_slice(field);
        }
        bytes
    }

    fn identifiers(&self) -> Identifiers<'_> {
        Identifiers { client: Some(self.device_key_hash), server: Some(self.authority_fingerprint) }
    }
}

/// Why an attempt ended. It says nothing about the digits.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProofError {
    /// Not a message of this protocol, or not six digits.
    Malformed,
    /// The other side does not know the digits, or sees another connection, key, request or attempt.
    Mismatch,
    /// The system gave no random bytes.
    Randomness,
}

/// The computer's half of one attempt. `confirm` consumes it: a proof is checked once.
pub struct ComputerAttempt {
    login: ServerLogin<Suite>,
    device_key_hash: [u8; 32],
    authority_fingerprint: [u8; 32],
    context: Vec<u8>,
}

impl ComputerAttempt {
    /// Answers the device's first message. The answer already tells its receiver whether the one guess behind
    /// `message` was right: the caller counts the attempt before it sends this.
    pub fn answer(code: &str, context: &ProofContext<'_>, message: &[u8]) -> Result<(Self, Vec<u8>), ProofError> {
        let code = digits(code)?;
        let request = exactly(message, START_LENGTH)
            .and_then(|message| CredentialRequest::<Suite>::deserialize(message).map_err(|_| ProofError::Malformed))?;
        let mut random = random()?;
        let setup = ServerSetup::<Suite>::new(&mut random);
        let registration = register(&mut random, &setup, code, context)?;
        let bound = context.bytes();
        let started = ServerLogin::<Suite>::start(
            &mut random,
            &setup,
            Some(registration),
            request,
            context.request_id.as_bytes(),
            ServerLoginParameters { context: Some(&bound), identifiers: context.identifiers() },
        )
        .map_err(|_| ProofError::Malformed)?;
        let attempt = Self {
            login: started.state,
            device_key_hash: *context.device_key_hash,
            authority_fingerprint: *context.authority_fingerprint,
            context: bound,
        };
        Ok((attempt, started.message.serialize().to_vec()))
    }

    /// Whether `message` proves that the device entered the digits this attempt was started with.
    pub fn confirm(self, message: &[u8]) -> Result<(), ProofError> {
        let proof = exactly(message, PROOF_LENGTH).and_then(|message| {
            CredentialFinalization::<Suite>::deserialize(message).map_err(|_| ProofError::Malformed)
        })?;
        let identifiers =
            Identifiers { client: Some(&self.device_key_hash), server: Some(&self.authority_fingerprint) };
        self.login
            .finish(proof, ServerLoginParameters { context: Some(&self.context), identifiers })
            .map(|_| ())
            .map_err(|_| ProofError::Mismatch)
    }
}

/// The device's half of one attempt. `check` consumes it: another entry starts another attempt.
pub struct DeviceAttempt {
    login: ClientLogin<Suite>,
    code: Zeroizing<[u8; CODE_LENGTH]>,
}

impl DeviceAttempt {
    /// The first message, for the digits the person entered. It tells nothing about them.
    pub fn start(code: &str) -> Result<(Self, Vec<u8>), ProofError> {
        let code = digits(code)?;
        let started = ClientLogin::<Suite>::start(&mut random()?, code).map_err(|_| ProofError::Malformed)?;
        Ok((Self { login: started.state, code: Zeroizing::new(*code) }, started.message.serialize().to_vec()))
    }

    /// The device's proof, once the computer's `answer` proves that it knows the same digits.
    pub fn check(self, context: &ProofContext<'_>, answer: &[u8]) -> Result<Vec<u8>, ProofError> {
        let answer = exactly(answer, ANSWER_LENGTH)
            .and_then(|answer| CredentialResponse::<Suite>::deserialize(answer).map_err(|_| ProofError::Malformed))?;
        let bound = context.bytes();
        self.login
            .finish(
                &mut random()?,
                self.code.as_slice(),
                answer,
                ClientLoginFinishParameters::new(Some(&bound), context.identifiers(), None),
            )
            .map(|finished| finished.message.serialize().to_vec())
            .map_err(|_| ProofError::Mismatch)
    }
}

/// Both halves of a registration, here at once: the computer knows the digits it drew.
fn register(
    random: &mut OsRng,
    setup: &ServerSetup<Suite>,
    code: &[u8; CODE_LENGTH],
    context: &ProofContext<'_>,
) -> Result<ServerRegistration<Suite>, ProofError> {
    let failed = |_| ProofError::Malformed;
    let client = ClientRegistration::<Suite>::start(random, code).map_err(failed)?;
    let server =
        ServerRegistration::<Suite>::start(setup, client.message, context.request_id.as_bytes()).map_err(failed)?;
    let finished = client
        .state
        .finish(random, code, server.message, ClientRegistrationFinishParameters::new(context.identifiers(), None))
        .map_err(failed)?;
    Ok(ServerRegistration::finish(finished.message))
}

/// The system's generator, tried once: `opaque-ke` has no way to report that it failed.
fn random() -> Result<OsRng, ProofError> {
    OsRng.try_fill_bytes(&mut [0u8; 32]).map_err(|_| ProofError::Randomness)?;
    Ok(OsRng)
}

fn digits(code: &str) -> Result<&[u8; CODE_LENGTH], ProofError> {
    code.as_bytes()
        .try_into()
        .ok()
        .filter(|code: &&[u8; CODE_LENGTH]| code.iter().all(u8::is_ascii_digit))
        .ok_or(ProofError::Malformed)
}

/// `opaque-ke` ignores what follows a message.
fn exactly(message: &[u8], length: usize) -> Result<&[u8], ProofError> {
    if message.len() == length { Ok(message) } else { Err(ProofError::Malformed) }
}
