# jktcp as vendored by Trail

- **Upstream:** <https://github.com/jkcoxson/jktcp>, version `0.1.8` as published on crates.io (`Cargo.toml` is its
  `Cargo.toml.orig`). MIT license (`LICENSE`, Jackson Coxson).
- **Trail's own patch:** `src/adapter.rs`: a segment for a connection this side does not have is answered with RST
  (RFC 9293, 3.10.7.1), with its test. Upstream ignores it: `close` forgets the connection as soon as it sends the FIN,
  so the iPhone kept its half open and, for a log stream, the reader behind it. About 250 of those stop the device's log
  service (iOS 27.3).
  Sent upstream: <https://github.com/jkcoxson/jktcp/pull/5>. Once a release has it, drop this folder and both patches.
- `native/TrailIDevice/Cargo.toml` and `rust/Cargo.toml` put this folder in place of the crates.io version.

To update: replace `src`, `Cargo.toml`, `LICENSE` and `README.md`, apply the patch again unless upstream has it, and run
`cargo test --lib adapter`.
