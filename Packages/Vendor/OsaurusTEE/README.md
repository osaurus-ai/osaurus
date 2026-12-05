# OsaurusTEE

Intel TDX quote verification for confidential models, as a Swift package over a small Rust
dynamic framework (`OsaurusTEEFFI.xcframework`, macOS arm64 and iOS device/simulator arm64). It is
dynamic because a second Rust static library beside OsaurusSync's would give the app one more
unwind personality routine than compact unwind can encode.

`TDXQuoteVerifier.verify(quote:)` downloads the quote's DCAP collateral (PCK CRL, TCB info, QE
identity, root CA CRL) from Intel's PCS through `URLSession`, checks the whole chain against
Intel's production root with [dcap-qvl](https://github.com/Phala-Network/dcap-qvl), rejects debug
TDs, and returns the TD report fields with Intel's TCB status. Everything else about an
attestation (what the report data binds, the measured configuration, the event log) is the
caller's to check; OsaurusCore does it in `Services/TEE`.

The Rust side does no networking of its own: collateral requests go through the
`TDXHTTPGet` closure, so tests can replay recorded responses.

## Layout

- `rust/`: the `osaurus-tee-ffi` crate and its C header (`rust/include`).
- `OsaurusTEEFFI.xcframework`: built from `rust/`, binaries tracked with Git LFS.
- `Sources/OsaurusTEE`: the Swift wrapper.
- `Tests/OsaurusTEETests`: a real NEAR AI enclave quote and its collateral, replayed at the
  recording time.

## Building

```sh
scripts/build-osaurus-tee.sh      # rebuilds the xcframework, notices and OsaurusTEE.version
cd Packages/Vendor/OsaurusTEE && swift test
OSAURUS_TEE_RECORD=1 swift test   # re-records the collateral fixture from Intel's PCS
```

Updating dcap-qvl: bump the exact pin in `rust/Cargo.toml`, run `cargo update -p dcap-qvl` in
`rust/`, and check `src/collateral.rs` against upstream's `CollateralClient::fetch`, which it
follows for quotes that embed their PCK chain.
