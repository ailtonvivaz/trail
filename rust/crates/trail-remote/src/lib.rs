//! Remote access: pairing, the TLS listener's identity and policy inputs, and the local network.

#![forbid(unsafe_code)]

mod random;
pub mod remote_access;
mod support;
#[cfg(any(test, feature = "testing"))]
pub mod testing;
pub mod trail_remote_pairing;

/// The certificate encoding Trail's own authorities share: this one and the network proxy's.
pub mod x509 {
    pub use crate::support::certificate::{
        CRL_SIGN, CertificateFields, CertificateParts, DIGITAL_SIGNATURE, KEY_CERT_SIGN, authority_basic_constraints,
        common_name, end_entity_basic_constraints, extended_key_usage, key_usage, read_certificate, signed_certificate,
        tbs_certificate,
    };
    pub use crate::support::der::{CONTEXT_SPECIFIC, OCTET_STRING, encode, object_identifier_encoding, oid, sequence};
    pub use crate::support::signing_request::p256_subject_public_key_info;
}

pub use remote_access::daemon_remote_identity::{
    DaemonRemoteIdentity, DaemonRemoteIdentityError, DaemonRemoteIdentityResult, IssuedCertificate,
};
pub use remote_access::daemon_remote_request::{DaemonRemoteRequest, DaemonRemoteRequestCaller};
pub use remote_access::local_network_device_name::LocalNetworkDeviceName;
pub use remote_access::remote_access_service::{
    REMOTE_LISTENER_PORT_IN_USE_REASON, RemoteAccessService, RemoteAccessServiceOptions, RemoteAccessSettings,
    RemoteAccessSnapshot, RemoteDeviceNameResolver, RemoteListenerControlling, RemoteNearbyPairingSubmission,
    RemotePairingWindow, RenewedRemoteClientCertificate,
};
pub use remote_access::remote_bonjour_advertiser::{
    RemoteBonjourAdvertiser, RemoteBonjourAnnouncement, RemoteBonjourRegistrationOutcome, RemoteBonjourReplies,
};
pub use remote_access::remote_client_store::{RemoteClientRecord, RemoteClientStore};
pub use remote_access::remote_connection_registry::{RemoteConnectionRegistration, RemoteConnectionRegistry};
pub use remote_access::remote_listen_addresses::{
    RemoteListenAddress, RemoteListenAddresses, RemoteListenPathSignature, RemoteNetworkChanges,
};
pub use remote_access::remote_pairing_coordinator::{
    RemoteNearbyPairingState, RemotePairingAvailabilityObserver, RemotePairingCoordinator, RemotePairingKind,
    RemotePairingRequest, RemotePairingSecretKind, RemotePairingSession, RemotePairingState,
};
pub use support::dates::{WallClock, system_wall_clock};
pub use support::tls::crypto_provider;
pub use trail_remote_pairing::trail_pairing_link_format::{PairingLinkItem, TrailPairingLinkFormat};
pub use trail_remote_pairing::trail_remote_local_network::{InterfaceAddress, Subnet, TrailRemoteLocalNetwork};
pub use trail_remote_pairing::trail_remote_pairing_sas::{TrailRemotePairingSAS, TrailRemotePairingSASInputError};
