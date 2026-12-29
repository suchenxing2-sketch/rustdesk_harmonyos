// OpenHarmony audio playback for the controller: an OHAudio PCM renderer
// (AUDIOSTREAM_SAMPLE_F32LE) pulling from the same AudioBuffer ring the cpal
// backends feed on other platforms. The decoded remote stream is opus -> f32
// interleaved; the renderer callback drains the ring buffer and plays silence
// on underrun.

use super::{AudioBuffer, AudioFormat};
use crate::ohos_audio::*;
use hbb_common::{anyhow, anyhow::Context, config::Config, log, ResultType};
use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::Arc;
use std::time::Duration;

const DEVICE_RATE: u32 = 48000;
const AUDIO_STATE_PORT: u16 = 21120;
const POLL_OK_MS: u64 = 200;
const POLL_RETRY_MS: u64 = 1500;
const HTTP_TIMEOUT_MS: u64 = 600;

struct PlayerCtx {
    // Owns a clone of the Arc'd ring; sees the same PCM the handler pushes.
    buffer: AudioBuffer,
    // PC master audio gain in [0.0, 1.0] (f32 bits). 0.0 when PC is muted.
    gain_bits: Arc<AtomicU32>,
}

// The renderer callback only touches the Arc'd ring buffer inside
// AudioBuffer; the raw OH_AudioRenderer pointer is never dereferenced.
unsafe impl Send for PlayerCtx {}
unsafe impl Sync for PlayerCtx {}

unsafe extern "C" fn on_write_data(
    _renderer: *mut OH_AudioRenderer,
    userData: *mut std::os::raw::c_void,
    buffer: *mut std::os::raw::c_void,
    length: i32,
) -> i32 {
    if buffer.is_null() || length <= 0 {
        return AUDIO_DATA_CALLBACK_RESULT_VALID;
    }
    let ctx = &*(userData as *const PlayerCtx);
    let dst = std::slice::from_raw_parts_mut(buffer as *mut f32, length as usize / 4);
    let gain = f32::from_bits(ctx.gain_bits.load(Ordering::Relaxed)).clamp(0.0, 1.0);
    use ringbuf::{ring_buffer::RbBase, Rb};
    let mut lock = ctx.buffer.0.lock().unwrap();
    let n = lock.occupied_len().min(dst.len());
    lock.pop_slice(&mut dst[..n]);
    if gain == 0.0 {
        // Keep draining the ring buffer while muted so unmuting stays live
        // instead of replaying stale queued audio.
        dst.fill(0.0);
    } else {
        if gain < 0.9999 {
            for s in &mut dst[..n] {
                *s *= gain;
            }
        }
        dst[n..].fill(0.0);
    }
    AUDIO_DATA_CALLBACK_RESULT_VALID
}

fn parse_pc_host() -> Option<String> {
    let raw = Config::get_option("custom-rendezvous-server");
    let s = raw
        .trim()
        .trim_start_matches("https://")
        .trim_start_matches("http://")
        .trim_start_matches("wss://")
        .trim_start_matches("ws://");
    let host = s.split('/').next().unwrap_or("").trim();
    if host.is_empty() || host.contains("trycloudflare.com") {
        return None;
    }
    let host = if let Some(h) = host.strip_prefix('[') {
        h.split(']').next().unwrap_or("").to_owned()
    } else if host.matches(':').count() == 1 {
        host.split(':').next().unwrap_or("").to_owned()
    } else {
        host.to_owned()
    };
    if host.is_empty() {
        None
    } else {
        Some(host)
    }
}

fn parse_gain(resp: &str) -> Option<f32> {
    let body = resp.split("\r\n\r\n").nth(1).unwrap_or(resp);
    let key = "\"gain\"";
    let idx = body.find(key)?;
    let rest = &body[idx + key.len()..];
    let colon = rest.find(':')?;
    let num_str = rest[colon + 1..]
        .trim_start()
        .split(|c: char| !(c.is_ascii_digit() || c == '.' || c == '-'))
        .next()?;
    if num_str.is_empty() {
        return None;
    }
    let v: f32 = num_str.parse().ok()?;
    if !v.is_finite() {
        return None;
    }
    Some(v.clamp(0.0, 1.0))
}

fn fetch_pc_audio_gain(host: &str) -> Option<f32> {
    let timeout = Duration::from_millis(HTTP_TIMEOUT_MS);
    let addr = (host, AUDIO_STATE_PORT).to_socket_addrs().ok()?.next()?;
    let mut stream = TcpStream::connect_timeout(&addr, timeout).ok()?;
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));
    let req = format!(
        "GET /audio-state HTTP/1.0\r\nHost: {host}:{AUDIO_STATE_PORT}\r\nConnection: close\r\n\r\n"
    );
    stream.write_all(req.as_bytes()).ok()?;
    let mut buf = [0u8; 1024];
    let mut read_total = 0usize;
    while read_total < buf.len() {
        match stream.read(&mut buf[read_total..]) {
            Ok(0) => break,
            Ok(n) => read_total += n,
            Err(_) => break,
        }
    }
    if read_total == 0 {
        return None;
    }
    let text = std::str::from_utf8(&buf[..read_total]).ok()?;
    if !text.starts_with("HTTP/1.0 200") && !text.starts_with("HTTP/1.1 200") {
        return None;
    }
    parse_gain(text)
}

fn sleep_interruptible(stop_flag: &AtomicBool, total_ms: u64) {
    let step = 50u64;
    let mut elapsed = 0u64;
    while elapsed < total_ms {
        if stop_flag.load(Ordering::Relaxed) {
            return;
        }
        let wait = step.min(total_ms - elapsed);
        std::thread::sleep(Duration::from_millis(wait));
        elapsed += wait;
    }
}

fn start_gain_poller(gain_bits: Arc<AtomicU32>, stop_flag: Arc<AtomicBool>) {
    let _ = std::thread::Builder::new()
        .name("ohos-audio-gain".to_owned())
        .spawn(move || {
            let mut last_logged: Option<f32> = None;
            let mut log_changes: u32 = 0;
            let mut consecutive_failures: u32 = 0;
            while !stop_flag.load(Ordering::Relaxed) {
                let wait_ms = if let Some(host) = parse_pc_host() {
                    if let Some(gain) = fetch_pc_audio_gain(&host) {
                        consecutive_failures = 0;
                        gain_bits.store(gain.to_bits(), Ordering::Relaxed);
                        let changed = match last_logged {
                            None => true,
                            Some(prev) => (prev - gain).abs() >= 0.01,
                        };
                        if changed && log_changes < 20 {
                            log::warn!(
                                "[resk-audio] sync host={} gain={:.3}",
                                host,
                                gain
                            );
                            last_logged = Some(gain);
                            log_changes += 1;
                        }
                        POLL_OK_MS
                    } else {
                        consecutive_failures = consecutive_failures.saturating_add(1);
                        if consecutive_failures == 1 {
                            log::warn!(
                                "[resk-audio] sync host={} unreachable on port {}",
                                host,
                                AUDIO_STATE_PORT
                            );
                        }
                        POLL_RETRY_MS
                    }
                } else {
                    // In cloud WSS mode or empty server, default back to full gain.
                    gain_bits.store(1.0f32.to_bits(), Ordering::Relaxed);
                    POLL_RETRY_MS
                };
                sleep_interruptible(&stop_flag, wait_ms);
            }
        });
}

// Focus events land here when the system pauses/ducks this renderer (e.g. a
// capturer taking voice-communication focus); hint 2 = pause, 3 = stop.
unsafe extern "C" fn on_interrupt_event(
    _renderer: *mut OH_AudioRenderer,
    _userData: *mut std::os::raw::c_void,
    force_type: i32,
    hint: i32,
) -> i32 {
    log::warn!("ohos renderer interrupt: force={force_type} hint={hint}");
    AUDIO_DATA_CALLBACK_RESULT_VALID
}

pub struct OhosAudioPlayer {
    _renderer: *mut OH_AudioRenderer,
    // Handle to the ring the renderer callback drains; the handler pushes
    // decoded PCM through it. Field order matters: dropped after `_renderer`.
    buffer: AudioBuffer,
    sample_rate: u32,
    channels: u16,
    started: bool,
    stop_flag: Arc<AtomicBool>,
    // Native callback context; reclaimed in Drop once the renderer (and
    // with it the native callbacks) is gone.
    ctx: *mut PlayerCtx,
}

// The raw renderer handle is only passed back into the OHAudio C API from
// whichever thread drops the player; the ring shared with the callback is
// itself Sync.
unsafe impl Send for OhosAudioPlayer {}
unsafe impl Sync for OhosAudioPlayer {}

impl OhosAudioPlayer {
    pub fn new(format: &AudioFormat) -> ResultType<Self> {
        let channels: i32 = if format.channels > 1 { 2 } else { 1 };
        unsafe {
            let mut builder: *mut OH_AudioStreamBuilder = ptr::null_mut();
            let rc = OH_AudioStreamBuilder_Create(&mut builder, AUDIOSTREAM_TYPE_RENDERER);
            if rc != AUDIOSTREAM_SUCCESS || builder.is_null() {
                anyhow::bail!("OH_AudioStreamBuilder_Create(renderer) failed: {}", rc);
            }
            let result = Self::build(builder, channels);
            let _ = OH_AudioStreamBuilder_Destroy(builder);
            result
        }
    }

    unsafe fn build(builder: *mut OH_AudioStreamBuilder, channels: i32) -> ResultType<Self> {
        if OH_AudioStreamBuilder_SetSamplingRate(builder, DEVICE_RATE as _) != AUDIOSTREAM_SUCCESS
            || OH_AudioStreamBuilder_SetChannelCount(builder, channels) != AUDIOSTREAM_SUCCESS
            || OH_AudioStreamBuilder_SetSampleFormat(builder, AUDIOSTREAM_SAMPLE_F32LE)
                != AUDIOSTREAM_SUCCESS
            || OH_AudioStreamBuilder_SetEncodingType(builder, AUDIOSTREAM_ENCODING_TYPE_RAW)
                != AUDIOSTREAM_SUCCESS
            || OH_AudioStreamBuilder_SetRendererInfo(builder, AUDIOSTREAM_USAGE_GAME)
                != AUDIOSTREAM_SUCCESS
        {
            anyhow::bail!("failed to configure OHAudio renderer");
        }
        // 20 ms callback granularity: low latency without starving under
        // scheduling jitter.
        let _ = OH_AudioStreamBuilder_SetFrameSizeInCallback(
            builder,
            (DEVICE_RATE * channels as u32 / 50) as i32,
        );
        // The handler appends into this ring; the callback drains the same
        // Arc'd ring through a shared clone. Ring sized at the device rate.
        let mut buffer = AudioBuffer::default();
        buffer.resize(DEVICE_RATE as usize, channels as usize);
        let gain_bits = Arc::new(AtomicU32::new(1.0f32.to_bits()));
        let stop_flag = Arc::new(AtomicBool::new(false));
        let ctx = Box::into_raw(Box::new(PlayerCtx {
            buffer: buffer.clone_shared(),
            gain_bits: gain_bits.clone(),
        }));
        let callbacks = OH_AudioRenderer_Callbacks {
            OnWriteData: Some(on_write_data),
            OnInterruptEvent: Some(on_interrupt_event),
            ..Default::default()
        };
        if OH_AudioStreamBuilder_SetRendererCallback(builder, callbacks, ctx as *mut _)
            != AUDIOSTREAM_SUCCESS
        {
            drop(Box::from_raw(ctx));
            anyhow::bail!("SetRendererCallback failed");
        }
        let mut renderer: *mut OH_AudioRenderer = ptr::null_mut();
        if OH_AudioStreamBuilder_GenerateRenderer(builder, &mut renderer) != AUDIOSTREAM_SUCCESS
            || renderer.is_null()
        {
            drop(Box::from_raw(ctx));
            anyhow::bail!("GenerateRenderer failed");
        }
        if OH_AudioRenderer_Start(renderer) != AUDIOSTREAM_SUCCESS {
            let _ = OH_AudioRenderer_Release(renderer);
            drop(Box::from_raw(ctx));
            anyhow::bail!("OH_AudioRenderer_Start failed");
        }
        start_gain_poller(gain_bits, stop_flag.clone());
        log::info!("ohos audio renderer started: {} Hz, {} ch", DEVICE_RATE, channels);
        Ok(Self {
            _renderer: renderer,
            buffer,
            sample_rate: DEVICE_RATE,
            channels: channels as u16,
            started: true,
            stop_flag,
            ctx,
        })
    }

    pub fn sample_rate(&self) -> u32 {
        self.sample_rate
    }

    pub fn channels(&self) -> u16 {
        self.channels
    }

    pub fn buffer_mut(&mut self) -> &mut AudioBuffer {
        &mut self.buffer
    }

    pub fn started(&self) -> bool {
        self.started
    }
}

impl Drop for OhosAudioPlayer {
    fn drop(&mut self) {
        self.stop_flag.store(true, Ordering::Relaxed);
        unsafe {
            if !self._renderer.is_null() {
                let _ = OH_AudioRenderer_Stop(self._renderer);
                let _ = OH_AudioRenderer_Release(self._renderer);
                self._renderer = ptr::null_mut();
            }
            // Release has returned, so no native callback can touch ctx.
            if !self.ctx.is_null() {
                drop(Box::from_raw(self.ctx));
                self.ctx = ptr::null_mut();
            }
        }
    }
}
