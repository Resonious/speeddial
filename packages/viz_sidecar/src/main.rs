//! `speeddial-viz-sidecar` — receives Chromium `SDVZ` frames over a Unix socket,
//! deduplicates and encodes tiles (lossless WebP + dynamic JPEG), and streams
//! SpeedDial `browser.tile` / `browser.scene` JSONL events to connected daemon
//! subscribers with per-subscriber tile tracking and instant late-join replay.

mod compositor;
mod protocol;

use std::collections::{HashMap, HashSet};
use std::env;
use std::fs;
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

const ANIMATION_PACE_INTERVAL: Duration = Duration::from_millis(50);

use compositor::{EncodedTile, SidecarEngine, SpeedDialSceneCommit, SpeedDialTileNotification};
use protocol::{read_message, VizMessage};
use serde_json::{json, Value};

struct Config {
    viz_socket: PathBuf,
    out_socket: Option<PathBuf>,
    dump_dir: Option<PathBuf>,
    target_id: String,
    max_frames: Option<u64>,
}

struct OutSubscriber {
    stream: UnixStream,
    known_tiles: HashSet<String>,
}

struct SharedState {
    subscribers: Vec<OutSubscriber>,
    latest_scene: Option<SpeedDialSceneCommit>,
    latest_tiles: HashMap<String, EncodedTile>,
    latest_dpr: f32,
    /// Active Chromium `viz::Display` connections mapped to their last seen
    /// viewport pixel area (`w * h`). Only the largest active display (the main
    /// browser window) is encoded and broadcast; secondary popup/tooltip
    /// displays are drained concurrently so they never backpressure Chromium's
    /// shared viz compositor thread.
    display_areas: HashMap<u64, u64>,
}

impl SharedState {
    fn new() -> Self {
        Self {
            subscribers: Vec::new(),
            latest_scene: None,
            latest_tiles: HashMap::new(),
            latest_dpr: 1.0,
            display_areas: HashMap::new(),
        }
    }

    fn update_display_area(&mut self, conn_id: u64, area: u64) -> bool {
        self.display_areas.insert(conn_id, area);
        let best = self
            .display_areas
            .iter()
            .max_by(|(id_a, area_a), (id_b, area_b)| {
                area_a.cmp(area_b).then_with(|| id_b.cmp(id_a))
            })
            .map(|(id, _)| *id);
        best == Some(conn_id)
    }

    fn remove_display(&mut self, conn_id: u64) {
        self.display_areas.remove(&conn_id);
    }

    fn format_scene_for_subscriber(
        known_tiles: &mut HashSet<String>,
        commit: &SpeedDialSceneCommit,
        tile_map: &HashMap<String, EncodedTile>,
        dpr: f32,
    ) -> String {
        let mut lines = String::new();
        for quad in &commit.quads {
            if let Some(ref tile_id) = quad.tile_id {
                if !known_tiles.contains(tile_id) {
                    if let Some(encoded) = tile_map.get(tile_id) {
                        known_tiles.insert(tile_id.clone());
                        let note = json!({
                            "jsonrpc": "2.0",
                            "method": "browser.tile",
                            "params": SpeedDialTileNotification {
                                target_id: commit.target_id.clone(),
                                tile_id: encoded.tile_id.clone(),
                                format: encoded.format.clone(),
                                width: encoded.width,
                                height: encoded.height,
                                dpr,
                                data: encoded.base64_data.clone(),
                            },
                        });
                        lines.push_str(&note.to_string());
                        lines.push('\n');
                    }
                }
            }
        }
        let scene_note = json!({
            "jsonrpc": "2.0",
            "method": "browser.scene",
            "params": commit,
        });
        lines.push_str(&scene_note.to_string());
        lines.push('\n');
        lines
    }

    fn broadcast_scene(&mut self, commit: SpeedDialSceneCommit, tile_map: &HashMap<String, EncodedTile>, dpr: f32) {
        self.latest_scene = Some(commit.clone());
        self.latest_tiles = tile_map.clone();
        self.latest_dpr = dpr;

        self.subscribers.retain_mut(|sub| {
            let payload = Self::format_scene_for_subscriber(
                &mut sub.known_tiles,
                &commit,
                &self.latest_tiles,
                dpr,
            );
            sub.stream.write_all(payload.as_bytes()).is_ok()
        });
    }

    fn add_subscriber(&mut self, mut stream: UnixStream) {
        // Bound blocking writes so a stalled/disconnected downstream subscriber
        // can never backpressure viz_socket and freeze Chromium's compositor.
        let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));
        let mut known_tiles = HashSet::new();
        if let Some(ref commit) = self.latest_scene {
            let payload = Self::format_scene_for_subscriber(
                &mut known_tiles,
                commit,
                &self.latest_tiles,
                self.latest_dpr,
            );
            if stream.write_all(payload.as_bytes()).is_err() {
                return;
            }
        }
        self.subscribers.push(OutSubscriber {
            stream,
            known_tiles,
        });
    }

    fn replay_all(&mut self, reset_known: bool) {
        let Some(commit) = self.latest_scene.clone() else {
            return;
        };
        let dpr = self.latest_dpr;
        self.subscribers.retain_mut(|sub| {
            if reset_known {
                sub.known_tiles.clear();
            }
            let payload = Self::format_scene_for_subscriber(
                &mut sub.known_tiles,
                &commit,
                &self.latest_tiles,
                dpr,
            );
            sub.stream.write_all(payload.as_bytes()).is_ok()
        });
    }
}

fn parse_args() -> Result<Config, String> {
    let mut viz_socket = PathBuf::from("/tmp/speeddial-viz.sock");
    let mut out_socket = None;
    let mut dump_dir = None;
    let mut target_id = "viz-0".to_string();
    let mut max_frames = None;

    let mut args = env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--viz-socket" => {
                viz_socket = PathBuf::from(args.next().ok_or("Missing value for --viz-socket")?);
            }
            "--out-socket" => {
                out_socket = Some(PathBuf::from(
                    args.next().ok_or("Missing value for --out-socket")?,
                ));
            }
            "--dump-dir" => {
                dump_dir = Some(PathBuf::from(
                    args.next().ok_or("Missing value for --dump-dir")?,
                ));
            }
            "--target-id" => {
                target_id = args.next().ok_or("Missing value for --target-id")?;
            }
            "--max-frames" => {
                let raw = args.next().ok_or("Missing value for --max-frames")?;
                max_frames = Some(
                    raw.parse::<u64>()
                        .map_err(|_| format!("Invalid --max-frames: {raw}"))?,
                );
            }
            "-h" | "--help" => {
                println!(
                    "Usage: speeddial-viz-sidecar [--viz-socket PATH] [--out-socket PATH] [--dump-dir DIR] [--target-id ID] [--max-frames N]"
                );
                std::process::exit(0);
            }
            other => return Err(format!("Unknown argument: {other}")),
        }
    }

    Ok(Config {
        viz_socket,
        out_socket,
        dump_dir,
        target_id,
        max_frames,
    })
}

fn main() -> io::Result<()> {
    let cfg = match parse_args() {
        Ok(c) => c,
        Err(e) => {
            eprintln!("error: {e}");
            std::process::exit(2);
        }
    };

    if let Some(ref dir) = cfg.dump_dir {
        fs::create_dir_all(dir)?;
    }
    if cfg.viz_socket.exists() {
        let _ = fs::remove_file(&cfg.viz_socket);
    }
    let listener = UnixListener::bind(&cfg.viz_socket)?;
    eprintln!(
        "[viz-sidecar] Listening for Chromium SDVZ on {}",
        cfg.viz_socket.display()
    );

    let shared = Arc::new(Mutex::new(SharedState::new()));
    if let Some(ref out_path) = cfg.out_socket {
        if out_path.exists() {
            let _ = fs::remove_file(out_path);
        }
        let out_listener = UnixListener::bind(out_path)?;
        eprintln!(
            "[viz-sidecar] Serving JSON-RPC tile/scene stream on {}",
            out_path.display()
        );
        let shared_accept = Arc::clone(&shared);
        thread::spawn(move || {
            for stream in out_listener.incoming().flatten() {
                let read_stream = stream.try_clone().ok();
                if let Ok(mut guard) = shared_accept.lock() {
                    guard.add_subscriber(stream);
                }
                if let Some(rs) = read_stream {
                    let shared_ctrl = Arc::clone(&shared_accept);
                    thread::spawn(move || {
                        let reader = BufReader::new(rs);
                        for line in reader.lines().map_while(Result::ok) {
                            let Ok(val) = serde_json::from_str::<Value>(&line) else {
                                continue;
                            };
                            let method = val.get("method").and_then(|v| v.as_str()).unwrap_or("");
                            if method == "viz.sync" {
                                let reset = val
                                    .get("params")
                                    .and_then(|p| p.get("reset"))
                                    .and_then(|b| b.as_bool())
                                    .unwrap_or(false);
                                if let Ok(mut guard) = shared_ctrl.lock() {
                                    guard.replay_all(reset);
                                }
                            }
                        }
                    });
                }
            }
        });
    }

    let total_frames_seen = Arc::new(AtomicU64::new(0));
    let next_conn_id = Arc::new(AtomicU64::new(1));
    let cfg = Arc::new(cfg);

    for incoming in listener.incoming() {
        let stream = match incoming {
            Ok(s) => s,
            Err(e) => {
                eprintln!("[viz-sidecar] accept error: {e}");
                continue;
            }
        };
        let conn_id = next_conn_id.fetch_add(1, Ordering::Relaxed);
        let shared_conn = Arc::clone(&shared);
        let cfg_conn = Arc::clone(&cfg);
        let frames_conn = Arc::clone(&total_frames_seen);

        thread::spawn(move || {
            let mut reader = BufReader::new(stream);
            let mut engine = SidecarEngine::new(cfg_conn.target_id.clone());
            let mut last_broadcast_at: Option<Instant> = None;
            let mut last_layout_sig: Option<(u32, u32, i32, i32, i32, usize)> = None;
            eprintln!("[viz-sidecar] Chromium viz connection #{conn_id} accepted");

            loop {
                let msg = match read_message(&mut reader) {
                    Ok(Some(m)) => m,
                    Ok(None) => {
                        eprintln!("[viz-sidecar] Chromium viz connection #{conn_id} disconnected");
                        break;
                    }
                    Err(e) => {
                        eprintln!("[viz-sidecar] protocol read error on #{conn_id}: {e}");
                        break;
                    }
                };

                match msg {
                    VizMessage::Hello(h) => {
                        let kind = if h.renderer_kind == 1 { "software" } else { "gpu" };
                        eprintln!(
                            "[viz-sidecar] HELLO conn=#{conn_id} pid={} renderer={}",
                            h.pid, kind
                        );
                    }
                    VizMessage::ResourcePixels(res) => {
                        let rid = res.resource_id;
                        let w = res.width;
                        let h = res.height;
                        if let Err(e) = engine.ingest_resource(res) {
                            eprintln!("[viz-sidecar] encode error rid={rid} ({w}x{h}): {e}");
                        }
                    }
                    VizMessage::ResourceRelease(ids) => {
                        engine.release_resources(&ids);
                    }
                    VizMessage::SceneFrame(scene) => {
                        let area = (scene.viewport_width as u64) * (scene.viewport_height as u64);
                        let is_primary = shared_conn
                            .lock()
                            .map(|mut g| g.update_display_area(conn_id, area))
                            .unwrap_or(true);
                        if !is_primary {
                            continue;
                        }

                        let seen = frames_conn.fetch_add(1, Ordering::Relaxed) + 1;
                        // Pace pure background animations (unchanged viewport,
                        // scroll, scale, and quad count) to ~20fps so 60Hz
                        // <canvas> loops never saturate the daemon JSONL pipe,
                        // while scrolls, zooms, and layout updates broadcast at
                        // 0ms latency.
                        let root_quads = scene
                            .render_passes
                            .last()
                            .map(|p| p.quads.len())
                            .unwrap_or(0);
                        let layout_sig = (
                            scene.viewport_width,
                            scene.viewport_height,
                            (scene.root_scroll_x * 2.0).round() as i32,
                            (scene.root_scroll_y * 2.0).round() as i32,
                            (scene.page_scale_factor * 100.0).round() as i32,
                            root_quads,
                        );
                        let now = Instant::now();
                        let layout_changed = last_layout_sig != Some(layout_sig);
                        if !layout_changed
                            && seen > 5
                            && cfg_conn.max_frames.is_none()
                            && last_broadcast_at
                                .map(|t| now.duration_since(t) < ANIMATION_PACE_INTERVAL)
                                .unwrap_or(false)
                        {
                            continue;
                        }
                        last_layout_sig = Some(layout_sig);
                        last_broadcast_at = Some(now);

                        let (_tiles, commit, stats) = engine.process_scene(&scene);
                        if stats.frame_seq <= 5 || stats.new_tiles_sent > 0 || (stats.frame_seq % 120) == 0 {
                            eprintln!(
                                "[viz-sidecar] frame={} conn=#{conn_id} content={}x{}@{}x quads={} (solid={} tile={} tex={} dyn={}) scroll_nodes={} hit_regions={} tiles_sent={} ({:.1} KB) cache_hits={}",
                                stats.frame_seq,
                                stats.content_w,
                                stats.content_h,
                                scene.device_scale_factor,
                                stats.total_quads,
                                stats.solid_quads,
                                stats.tile_quads,
                                stats.texture_quads,
                                stats.dynamic_video_quads,
                                stats.scroll_nodes,
                                stats.hit_regions,
                                stats.new_tiles_sent,
                                (stats.new_tile_bytes as f64) / 1024.0,
                                stats.cache_hit_tiles,
                            );
                        }

                        // Build map of tiles referenced by this scene so every
                        // subscriber (including late joiners) gets missing tiles.
                        let mut referenced_tiles = HashMap::new();
                        for quad in &commit.quads {
                            if let Some(ref tid) = quad.tile_id {
                                if !referenced_tiles.contains_key(tid) {
                                    if let Some(enc) = engine.get_encoded_tile(tid) {
                                        referenced_tiles.insert(tid.clone(), enc.clone());
                                    }
                                }
                            }
                        }

                        if let Ok(mut guard) = shared_conn.lock() {
                            guard.broadcast_scene(
                                commit,
                                &referenced_tiles,
                                scene.device_scale_factor.max(0.1),
                            );
                        }

                        if let Some(ref dir) = cfg_conn.dump_dir {
                            if stats.frame_seq <= 5 || stats.new_tiles_sent > 0 {
                                if let Ok(Some(png_bytes)) = engine.composite_scene_to_png(&scene) {
                                    let path = dir.join(format!("frame_{:04}.png", stats.frame_seq));
                                    let _ = fs::write(&path, png_bytes);
                                }
                            }
                        }

                        if let Some(max) = cfg_conn.max_frames {
                            if seen >= max {
                                eprintln!(
                                    "[viz-sidecar] Reached --max-frames={max} (resource_uploads={}, dedup_hits={}, encoded_cache={}); exiting cleanly.",
                                    engine.total_resource_uploads,
                                    engine.total_dedup_hits,
                                    engine.encoded_cache_count(),
                                );
                                std::process::exit(0);
                            }
                        }
                    }
                }
            }

            if let Ok(mut guard) = shared_conn.lock() {
                guard.remove_display(conn_id);
            }
        });
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn selects_largest_active_display_and_ignores_popups() {
        let mut state = SharedState::new();
        // Main browser window (822x1402) is primary.
        assert!(state.update_display_area(1, 822 * 1402));
        // Secondary autofill/tooltip popup (400x200) is NOT primary.
        assert!(!state.update_display_area(2, 400 * 200));
        assert!(state.update_display_area(1, 822 * 1402));
        // Closing primary promotes remaining display cleanly.
        state.remove_display(1);
        assert!(state.update_display_area(2, 400 * 200));
    }
}
