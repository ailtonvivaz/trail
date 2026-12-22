//! The crypto provider of remote access's TLS.

/// Ring, the workspace's one crypto provider. It has no post-quantum key exchange: TLS 1.3 settles
/// with the device on X25519.
#[allow(deprecated)]
pub(crate) fn crypto_provider() -> rustls::crypto::CryptoProvider {
    rustls::crypto::ring::default_provider()
}
