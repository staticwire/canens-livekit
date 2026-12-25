# canens-livekit

The call libraries of [Canens](https://github.com/staticwire/canens), a music bot for Matrix: the newest [`livekit`](https://crates.io/crates/livekit) and the newest [`matrix-rust-rtc`](https://github.com/element-hq/matrix-rust-rtc), built together and patched so that listeners hear stereo.

LiveKit servers turn a track into mono unless the client asks for stereo, and the Rust library of LiveKit has no option for that. `patches/livekit-stereo.patch` adds the request for every track with two channels.

## How it works

- `versions.env` names the exact upstream versions.
- `scripts/vendor.sh` writes `livekit/`, `crates/`, `stand/` and `Cargo.toml` from those versions and `patches/`. CI runs it on every change and fails when the tree holds anything else.
- `probe/` sends different tones on the left and the right through a LiveKit server, with and without encryption, and measures what a listener hears.
- The Update workflow and Dependabot propose newer versions of the libraries, of every crate and of the tools every day, each in a pull request that merges itself once CI passes. When a new version breaks something, the last working one stays.
- Each change of the libraries gets a tag named after the version of LiveKit, such as `0.15.0` or `0.15.0-r2`.

## Use

The repository uses SHA-256 object names, which Cargo cannot read as a git dependency, so Canens holds it as a submodule:

```toml
[workspace]
exclude = ["vendor/canens-livekit"]

[workspace.dependencies]
livekit = { path = "vendor/canens-livekit/livekit" }
matrix-rtc-call-sdk = { path = "vendor/canens-livekit/crates/matrix-rtc-call-sdk", features = ["livekit", "matrix-sdk"] }
```

The build needs clang 21 or newer for libwebrtc.

## License

`livekit/` is licensed under Apache-2.0. Everything else is licensed under AGPL-3.0, with the files of `matrix-rust-rtc` under the terms that they name.
