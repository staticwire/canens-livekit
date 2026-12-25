// SPDX-License-Identifier: AGPL-3.0-or-later

//! Sends 440 Hz on the left and 1000 Hz on the right through a LiveKit server
//! and measures what a second participant hears. `ci/docker-compose.yml`
//! starts the server.

use std::f64::consts::PI;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use futures_util::StreamExt;
use hmac::{Hmac, KeyInit, Mac};
use livekit::e2ee::key_provider::{KeyProvider, KeyProviderOptions};
use livekit::e2ee::{E2eeOptions, EncryptionType};
use livekit::options::{TrackPublishOptions, audio};
use livekit::prelude::*;
use livekit::webrtc::audio_frame::AudioFrame;
use livekit::webrtc::audio_source::AudioSourceOptions;
use livekit::webrtc::audio_source::native::NativeAudioSource;
use livekit::webrtc::audio_stream::native::NativeAudioStream;
use livekit::webrtc::stats::RtcStats;
use serde_json::json;
use tokio::time::{Instant, sleep, timeout};

/// The server of `ci/docker-compose.yml`, with the key of `ci/livekit.yaml`.
const SERVER: &str = "ws://127.0.0.1:27483";
const KEY: &str = "probe";
const SECRET: &str = "only-for-a-server-on-the-loopback-interface";

const RATE: u32 = 48_000;
/// Tones of the left and the right channel in Hz.
const TONES: [f64; 2] = [440.0, 1000.0];
/// Seconds of tones, and of near silence after them.
const LOUD: u64 = 9;
const QUIET: u64 = 6;
/// Calls at the same time. Libraries without the patch send some calls in
/// stereo and others in mono, depending on the order of two messages.
const CALLS: usize = 4;

fn token(room: &str, identity: &str) -> String {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs();
    let claims = json!({
        "iss": KEY,
        "sub": identity,
        "nbf": now - 5,
        "exp": now + 600,
        "video": { "room": room, "roomJoin": true },
    });
    let body = format!(
        "{}.{}",
        URL_SAFE_NO_PAD.encode(r#"{"alg":"HS256","typ":"JWT"}"#),
        URL_SAFE_NO_PAD.encode(claims.to_string()),
    );
    let mut mac = Hmac::<sha2::Sha256>::new_from_slice(SECRET.as_bytes()).unwrap();
    mac.update(body.as_bytes());
    let signature = URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes());
    format!("{body}.{signature}")
}

async fn join(
    room: &str,
    identity: &str,
    encrypted: bool,
) -> (Room, tokio::sync::mpsc::UnboundedReceiver<RoomEvent>) {
    let mut options = RoomOptions::default();
    if encrypted {
        options.encryption = Some(E2eeOptions {
            encryption_type: EncryptionType::Gcm,
            key_provider: KeyProvider::with_shared_key(
                KeyProviderOptions::default(),
                b"key of the probe".to_vec(),
            ),
        });
    }
    Room::connect(SERVER, &token(room, identity), options)
        .await
        .expect("no LiveKit server, see ci/docker-compose.yml")
}

/// Level of `freq` in `samples` in dB, by the Goertzel algorithm.
fn level(samples: &[f64], freq: f64) -> f64 {
    let coeff = 2.0 * (2.0 * PI * freq / f64::from(RATE)).cos();
    let (mut a, mut b) = (0.0, 0.0);
    for &x in samples {
        (a, b) = (x + coeff * a - b, a);
    }
    let n = samples.len() as f64;
    10.0 * ((a * a + b * b - coeff * a * b) / (n * n))
        .max(1e-12)
        .log10()
}

/// Counters of the sender: time, packets, payload bytes and the codec line.
async fn sent(track: &LocalAudioTrack) -> (Instant, u64, u64, String) {
    let (mut packets, mut bytes, mut codec) = (0, 0, String::new());
    for stats in track.get_stats().await.unwrap() {
        match stats {
            RtcStats::OutboundRtp(s) => {
                packets += s.sent.packets_sent;
                bytes += s.sent.bytes_sent;
            }
            RtcStats::Codec(s) => codec = s.codec.sdp_fmtp_line,
            _ => {}
        }
    }
    (Instant::now(), packets, bytes, codec)
}

/// Sends the tones, then noise far below them.
async fn play(source: NativeAudioSource) {
    let mut seed = 1_u32;
    let mut noise = move || {
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        f64::from(seed) / f64::from(u32::MAX) * 2.0 - 1.0
    };
    for frame in 0..(LOUD + QUIET) * 100 {
        let (tone, hiss) = if frame < LOUD * 100 {
            (9000.0, 2500.0)
        } else {
            (0.0, 12.0)
        };
        let mut data = Vec::with_capacity(960);
        for sample in 0..480 {
            let at = (frame * 480 + sample) as f64 / f64::from(RATE);
            for freq in TONES {
                data.push(((2.0 * PI * freq * at).sin() * tone + noise() * hiss) as i16);
            }
        }
        let frame = AudioFrame {
            data: data.into(),
            sample_rate: RATE,
            num_channels: 2,
            samples_per_channel: 480,
        };
        source.capture_frame(&frame).await.unwrap();
    }
}

async fn stereo_call(room: String, encrypted: bool) {
    let (listener, mut events) = join(&room, "ear", encrypted).await;
    let (publisher, _events) = join(&room, "bot", encrypted).await;

    let source = NativeAudioSource::new(AudioSourceOptions::default(), RATE, 2, 1000);
    let track =
        LocalAudioTrack::create_audio_track("tones", RtcAudioSource::Native(source.clone()));
    // The options of Canens. Encrypted calls have no RED, so the others go without it too.
    let options = TrackPublishOptions {
        source: TrackSource::Microphone,
        audio_encoding: Some(audio::MUSIC_HIGH_QUALITY_STEREO.encoding),
        dtx: false,
        red: false,
        ..Default::default()
    };
    publisher
        .local_participant()
        .publish_track(LocalTrack::Audio(track.clone()), options)
        .await
        .unwrap();
    let remote = timeout(Duration::from_secs(20), async {
        loop {
            if let RoomEvent::TrackSubscribed {
                track: RemoteTrack::Audio(track),
                ..
            } = events.recv().await.expect("the listener left")
            {
                return track;
            }
        }
    })
    .await
    .expect("the listener got no track");

    let player = tokio::spawn(play(source));
    let mut frames = NativeAudioStream::new(remote.rtc_track(), RATE as i32, 2);
    let hearing = tokio::spawn(async move {
        let mut heard = [Vec::new(), Vec::new()];
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(8) {
            let frame = frames.next().await.expect("the track ended");
            // The bitrate and the buffers settle first.
            if start.elapsed() > Duration::from_secs(4) {
                for pair in frame.data.chunks(2) {
                    heard[0].push(f64::from(pair[0]) / 32768.0);
                    heard[1].push(f64::from(pair[1]) / 32768.0);
                }
            }
        }
        heard
    });

    sleep(Duration::from_secs(4)).await;
    let loud = [sent(&track).await, {
        sleep(Duration::from_secs(4)).await;
        sent(&track).await
    }];
    // The queue of the source holds one second of the tones.
    sleep(Duration::from_secs(3)).await;
    let quiet = [sent(&track).await, {
        sleep(Duration::from_secs(3)).await;
        sent(&track).await
    }];
    let heard = timeout(Duration::from_secs(20), hearing)
        .await
        .expect("the listener hears nothing")
        .unwrap();
    player.await.unwrap();

    let per_second =
        |a: u64, b: u64, from: Instant, to: Instant| (b - a) as f64 / (to - from).as_secs_f64();
    let bitrate = per_second(loud[0].2, loud[1].2, loud[0].0, loud[1].0) * 8.0 / 1000.0;
    let packets = per_second(quiet[0].1, quiet[1].1, quiet[0].0, quiet[1].0);
    let levels = heard.map(|samples| TONES.map(|freq| level(&samples, freq)));
    println!(
        "{room}: {bitrate:.0} kbit/s, {packets:.0} packets/s in the quiet part, \
         left {:.0} and {:.0} dB, right {:.0} and {:.0} dB, {}",
        levels[0][0], levels[0][1], levels[1][0], levels[1][1], loud[1].3
    );
    assert!(
        levels[0][0] > -30.0 && levels[1][1] > -30.0,
        "{room}: a tone is missing"
    );
    assert!(
        levels[0][0] - levels[0][1] > 40.0 && levels[1][1] - levels[1][0] > 40.0,
        "{room}: the channels are mixed"
    );
    assert!(
        bitrate > 110.0,
        "{room}: {bitrate:.0} kbit/s instead of 128"
    );
    assert!(packets > 45.0, "{room}: gaps in the quiet part");
    publisher.close().await.unwrap();
    listener.close().await.unwrap();
}

async fn stereo_calls(name: &str, encrypted: bool) {
    let calls: Vec<_> = (0..CALLS)
        .map(|n| tokio::spawn(stereo_call(format!("{name}-{n}"), encrypted)))
        .collect();
    for call in calls {
        call.await.unwrap();
    }
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the server of ci/docker-compose.yml"]
async fn listeners_hear_stereo() {
    stereo_calls("plain", false).await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the server of ci/docker-compose.yml"]
async fn listeners_of_encrypted_calls_hear_stereo() {
    stereo_calls("encrypted", true).await;
}
