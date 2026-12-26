//! The crypto provider of the daemon's TLS: remote access and the network proxy.

/// Ring, the workspace's one crypto provider. It has no post-quantum key exchange: TLS 1.3 settles
/// with the device on X25519.
#[allow(deprecated)]
pub fn crypto_provider() -> rustls::crypto::CryptoProvider {
    rustls::crypto::ring::default_provider()
}
