//! The algorithms of the proof against the published vectors of OPAQUE-3DH with ristretto255 and SHA-512
//! (RFC 9807, appendix C.1.1 and C.1.2), as the computer and as the device.

use std::collections::VecDeque;

use opaque_ke::{
    ClientLogin, ClientLoginFinishParameters, CredentialFinalization, CredentialRequest, CredentialResponse,
    Identifiers, ServerLogin, ServerLoginParameters, ServerRegistration, ServerSetup,
};
use rand::{CryptoRng, RngCore};
use serde::Deserialize;
use trail_pairing_proof::Suite;

#[derive(Deserialize)]
struct Vector {
    name: String,
    context: Hex,
    oprf_seed: Hex,
    credential_identifier: Hex,
    password: Hex,
    client_identity: Option<Hex>,
    server_identity: Option<Hex>,
    masking_nonce: Hex,
    server_private_key: Hex,
    server_public_key: Hex,
    server_nonce: Hex,
    client_nonce: Hex,
    client_keyshare_seed: Hex,
    server_keyshare_seed: Hex,
    blind_login: Hex,
    registration_upload: Hex,
    ke1: Hex,
    ke2: Hex,
    ke3: Hex,
    session_key: Hex,
}

#[derive(Deserialize)]
#[serde(try_from = "String")]
struct Hex(Vec<u8>);

impl TryFrom<String> for Hex {
    type Error = std::num::ParseIntError;

    fn try_from(text: String) -> Result<Self, Self::Error> {
        (0..text.len())
            .step_by(2)
            .map(|index| u8::from_str_radix(&text[index..index + 2], 16))
            .collect::<Result<_, _>>()
            .map(Self)
    }
}

impl Vector {
    fn all() -> Vec<Self> {
        let vectors: Vec<Self> = serde_json::from_str(include_str!("fixtures/rfc9807.json")).unwrap();
        assert_eq!(vectors.len(), 2);
        vectors
    }

    fn identifiers(&self) -> Identifiers<'_> {
        Identifiers {
            client: self.client_identity.as_ref().map(|identity| identity.0.as_slice()),
            server: self.server_identity.as_ref().map(|identity| identity.0.as_slice()),
        }
    }
}

/// Answers each request for random bytes with the next of the given values.
struct Script(VecDeque<Vec<u8>>);

impl Script {
    fn new(values: &[&[u8]]) -> Self {
        Self(values.iter().map(|value| value.to_vec()).collect())
    }
}

impl RngCore for Script {
    fn next_u32(&mut self) -> u32 {
        unreachable!("only bytes are drawn")
    }

    fn next_u64(&mut self) -> u64 {
        unreachable!("only bytes are drawn")
    }

    fn fill_bytes(&mut self, destination: &mut [u8]) {
        let value = self.0.pop_front().expect("one more draw than the vector has");
        destination.fill(0);
        let count = value.len().min(destination.len());
        destination[..count].copy_from_slice(&value[..count]);
    }

    fn try_fill_bytes(&mut self, destination: &mut [u8]) -> Result<(), rand::Error> {
        self.fill_bytes(destination);
        Ok(())
    }
}

impl CryptoRng for Script {}

#[test]
fn the_computer_answers_and_confirms_as_published() {
    for vector in Vector::all() {
        // The last part is only used to answer for an unknown client: any valid key does.
        let setup = [&vector.oprf_seed.0[..], &vector.server_private_key.0, &vector.server_public_key.0].concat();
        let setup = ServerSetup::<Suite>::deserialize(&setup).unwrap();
        let parameters =
            || ServerLoginParameters { context: Some(&vector.context.0), identifiers: vector.identifiers() };
        // The first draw is also for an unknown client.
        let draws: [&[u8]; 4] =
            [&[0; 64], &vector.masking_nonce.0, &vector.server_keyshare_seed.0, &vector.server_nonce.0];
        let started = ServerLogin::<Suite>::start(
            &mut Script::new(&draws),
            &setup,
            Some(ServerRegistration::deserialize(&vector.registration_upload.0).unwrap()),
            CredentialRequest::deserialize(&vector.ke1.0).unwrap(),
            &vector.credential_identifier.0,
            parameters(),
        )
        .unwrap();
        assert_eq!(started.message.serialize().to_vec(), vector.ke2.0, "{}", vector.name);
        let proof = CredentialFinalization::deserialize(&vector.ke3.0).unwrap();
        let finished = started.state.finish(proof, parameters()).unwrap();
        assert_eq!(finished.session_key.to_vec(), vector.session_key.0, "{}", vector.name);
    }
}

#[test]
fn the_device_checks_and_proves_as_published() {
    for vector in Vector::all() {
        let draws: [&[u8]; 3] = [&[1], &vector.client_keyshare_seed.0, &vector.client_nonce.0];
        let started = ClientLogin::<Suite>::start(&mut Script::new(&draws), &vector.password.0).unwrap();
        assert_eq!(started.message.serialize()[32..], vector.ke1.0[32..], "{}", vector.name);
        // The vectors give the blinding scalar itself, which is not what the library draws: it goes into the
        // state, with the message it makes.
        let mut state = started.state.serialize().to_vec();
        state[..32].copy_from_slice(&vector.blind_login.0);
        state[32..32 + vector.ke1.0.len()].copy_from_slice(&vector.ke1.0);
        let finished = ClientLogin::<Suite>::deserialize(&state)
            .unwrap()
            .finish(
                &mut Script::new(&[]),
                &vector.password.0,
                CredentialResponse::deserialize(&vector.ke2.0).unwrap(),
                ClientLoginFinishParameters::new(Some(&vector.context.0), vector.identifiers(), None),
            )
            .unwrap();
        assert_eq!(finished.message.serialize().to_vec(), vector.ke3.0, "{}", vector.name);
        assert_eq!(finished.session_key.to_vec(), vector.session_key.0, "{}", vector.name);
    }
}
