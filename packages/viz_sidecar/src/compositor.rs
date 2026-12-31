//! Content-addressed tile store, lossless WebP + dynamic JPEG encoder,
//! SpeedDial protocol translator (with content-surface cropping), and
//! reference software compositor.
#![allow(dead_code)]

use std::collections::{HashMap, HashSet, VecDeque};
use std::io;
use std::time::Instant;

use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine;
use image_webp::{ColorType as WebpColorType, WebPEncoder};
use jpeg_encoder::{ColorType as JpegColorType, Encoder as JpegEncoder};
use serde::Serialize;

use crate::protocol::{
    DrawQuadMsg, QuadPayload, RectF, RectI, RenderPassMsg, ResourcePixelsMsg, SceneFrameMsg,
};

const MAX_ENCODED_CACHE_TILES: usize = 512;
const MAX_RENDER_PASS_DEPTH: usize = 16;
const MAT4_IDENTITY: [f32; 16] = [
    1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0,
];
// Lossless WebP on text/UI 256x256 tiles is typically 1-12 KB. Only dense
// photographs and smooth gradients exceed this threshold and benefit from
// high-quality (q=85) JPEG for 8-15x smaller mobile cellular payloads.
const PHOTO_JPEG_WEBP_THRESHOLD_BYTES: usize = 16 * 1024;
// Resources larger than this (e.g. full-screen 2x DPR animated <canvas> like
// hero-fire at 1000x2621 = 2.6M px) skip full-res lossless WebP upfront to
// avoid burning 80ms CPU and emitting 1.4 MB/frame over mobile relay links.
const LARGE_RESOURCE_PIXELS: u64 = 300_000;
const LARGE_OPAQUE_TARGET_PIXELS: u64 = 600_000;
const LARGE_ALPHA_TARGET_PIXELS: u64 = 160_000;
const ALPHA_QUANT_WEBP_THRESHOLD_BYTES: usize = 40 * 1024;

#[derive(Debug, Clone)]
pub struct StoredResource {
    pub resource_id: u32,
    pub tile_id: String,
    pub width: u32,
    pub height: u32,
    pub is_video: bool,
    pub pixels: Vec<u8>,
    pub update_times: VecDeque<Instant>,
}

impl StoredResource {
    /// Returns approximate update frequency in Hz over the last 1 second.
    pub fn recent_hz(&self, now: Instant) -> usize {
        self.update_times
            .iter()
            .filter(|t| now.duration_since(**t).as_millis() <= 1000)
            .count()
    }
}

#[derive(Debug, Clone)]
pub struct EncodedTile {
    pub tile_id: String,
    pub format: String,
    pub width: u32,
    pub height: u32,
    pub bytes: Vec<u8>,
    pub base64_data: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SpeedDialTileNotification {
    pub target_id: String,
    pub tile_id: String,
    pub format: String,
    pub width: u32,
    pub height: u32,
    pub dpr: f32,
    pub data: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SpeedDialScrollNode {
    pub id: i32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_id: Option<i32>,
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
    pub scroll_x: f32,
    pub scroll_y: f32,
    pub max_scroll_x: f32,
    pub max_scroll_y: f32,
    pub content_width: f32,
    pub content_height: f32,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SpeedDialHitRegion {
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
    pub scroll_node_id: i32,
    pub pass_through: bool,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SpeedDialSceneQuad {
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tile_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub color: Option<u32>,
    pub scroll_node_id: i32,
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub src_x: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub src_y: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub src_w: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub src_h: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clip_x: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clip_y: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clip_w: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clip_h: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub opacity: Option<f32>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SpeedDialSceneCommit {
    pub target_id: String,
    pub seq: u64,
    pub viewport_width: u32,
    pub viewport_height: u32,
    pub device_scale_factor: f32,
    pub page_scale: f32,
    pub background_color: u32,
    pub scroll_nodes: Vec<SpeedDialScrollNode>,
    pub hit_regions: Vec<SpeedDialHitRegion>,
    pub quads: Vec<SpeedDialSceneQuad>,
}

#[derive(Debug, Default, Clone)]
pub struct FrameStats {
    pub frame_seq: u64,
    pub content_w: i32,
    pub content_h: i32,
    pub total_quads: usize,
    pub solid_quads: usize,
    pub tile_quads: usize,
    pub texture_quads: usize,
    pub render_pass_quads: usize,
    pub dynamic_video_quads: usize,
    pub scroll_nodes: usize,
    pub hit_regions: usize,
    pub new_tiles_sent: usize,
    pub cache_hit_tiles: usize,
    pub new_tile_bytes: usize,
}

pub struct SidecarEngine {
    target_id: String,
    resources: HashMap<u32, StoredResource>,
    encoded_cache: HashMap<String, EncodedTile>,
    encoded_lru: VecDeque<String>,
    pub client_known_tiles: HashSet<String>,
    pub total_resource_uploads: u64,
    pub total_dedup_hits: u64,
}

impl SidecarEngine {
    pub fn new(target_id: impl Into<String>) -> Self {
        Self {
            target_id: target_id.into(),
            resources: HashMap::new(),
            encoded_cache: HashMap::new(),
            encoded_lru: VecDeque::new(),
            client_known_tiles: HashSet::new(),
            total_resource_uploads: 0,
            total_dedup_hits: 0,
        }
    }

    pub fn ingest_resource(&mut self, msg: ResourcePixelsMsg) -> io::Result<(String, bool)> {
        self.total_resource_uploads += 1;
        let now = Instant::now();
        let mut update_times = self
            .resources
            .remove(&msg.resource_id)
            .map(|r| r.update_times)
            .unwrap_or_default();
        update_times.push_back(now);
        while update_times.len() > 30 {
            update_times.pop_front();
        }
        // Only true video frames use lossy JPEG; scrolling/text TileDrawQuads
        // recycle ResourceIds rapidly and must always stay crisp lossless WebP.
        let is_dynamic = msg.is_video;

        let tile_id = content_tile_id(msg.width, msg.height, is_dynamic, &msg.pixels);
        let cache_hit = self.encoded_cache.contains_key(&tile_id);
        if cache_hit {
            self.total_dedup_hits += 1;
        }

        self.resources.insert(
            msg.resource_id,
            StoredResource {
                resource_id: msg.resource_id,
                tile_id: tile_id.clone(),
                width: msg.width,
                height: msg.height,
                is_video: msg.is_video,
                pixels: msg.pixels,
                update_times,
            },
        );

        Ok((tile_id, cache_hit))
    }

    fn encode_missing_tiles(&mut self, resource_ids: &[u32]) {
        let mut to_encode: Vec<(&StoredResource, String)> = Vec::new();
        let mut seen_tile_ids: HashSet<String> = HashSet::new();
        for &rid in resource_ids {
            if let Some(res) = self.resources.get(&rid) {
                if !self.encoded_cache.contains_key(&res.tile_id)
                    && seen_tile_ids.insert(res.tile_id.clone())
                {
                    to_encode.push((res, res.tile_id.clone()));
                }
            }
        }
        if to_encode.is_empty() {
            return;
        }

        // Encode all newly visible tiles for this frame in parallel across CPU
        // cores using std::thread::scope (no extra dependencies).
        let encoded_results: Vec<Option<EncodedTile>> = if to_encode.len() == 1 {
            let (res, tile_id) = &to_encode[0];
            vec![encode_stored_resource(res, tile_id.clone()).ok()]
        } else {
            std::thread::scope(|s| {
                let handles: Vec<_> = to_encode
                    .iter()
                    .map(|(res, tile_id)| {
                        let tid = tile_id.clone();
                        s.spawn(move || encode_stored_resource(res, tid).ok())
                    })
                    .collect();
                handles
                    .into_iter()
                    .map(|h| h.join().ok().flatten())
                    .collect()
            })
        };

        if !encoded_results.is_empty() {
            let live_tile_ids: HashSet<String> = self
                .resources
                .values()
                .map(|r| r.tile_id.clone())
                .collect();
            for tile in encoded_results.into_iter().flatten() {
                let tid = tile.tile_id.clone();
                self.encoded_cache.insert(tid.clone(), tile);
                self.encoded_lru.push_back(tid);
            }
            // Evict only non-live tiles so animated backgrounds never churn
            // static foreground tiles out of the sidecar cache.
            let mut scanned = 0usize;
            while self.encoded_cache.len() > MAX_ENCODED_CACHE_TILES
                && scanned < self.encoded_lru.len()
            {
                if let Some(oldest) = self.encoded_lru.pop_front() {
                    if live_tile_ids.contains(&oldest) {
                        self.encoded_lru.push_back(oldest);
                        scanned += 1;
                    } else {
                        self.encoded_cache.remove(&oldest);
                    }
                } else {
                    break;
                }
            }
        }
    }

    pub fn release_resources(&mut self, ids: &[u32]) {
        for id in ids {
            self.resources.remove(id);
        }
    }

    pub fn ack_evicted_tiles(&mut self, evicted: &[String]) {
        for id in evicted {
            self.client_known_tiles.remove(id);
        }
    }

    pub fn resource_count(&self) -> usize {
        self.resources.len()
    }

    pub fn encoded_cache_count(&self) -> usize {
        self.encoded_cache.len()
    }

    pub fn get_encoded_tile(&self, tile_id: &str) -> Option<&EncodedTile> {
        self.encoded_cache.get(tile_id)
    }

    pub fn set_target_id(&mut self, target_id: String) {
        self.target_id = target_id;
    }

    pub fn target_id(&self) -> &str {
        &self.target_id
    }

    fn effective_content_rect(scene: &SceneFrameMsg) -> RectI {
        if scene.content_rect.w > 0 && scene.content_rect.h > 0 {
            scene.content_rect
        } else {
            RectI {
                x: 0,
                y: 0,
                w: scene.viewport_width as i32,
                h: scene.viewport_height as i32,
            }
        }
    }

    /// Translates an `SDVZ` `SceneFrameMsg` into SpeedDial's `BrowserTile`s
    /// (deduplicated against `client_known_tiles`) + `BrowserSceneCommit`,
    /// cropped to the web content surface (`content_rect`) and ordered
    /// back-to-front for direct Flutter Impeller painting.
    pub fn process_scene(
        &mut self,
        scene: &SceneFrameMsg,
    ) -> (Vec<SpeedDialTileNotification>, SpeedDialSceneCommit, FrameStats) {
        let crop = Self::effective_content_rect(scene);
        let mut stats = FrameStats {
            frame_seq: scene.frame_seq,
            content_w: crop.w,
            content_h: crop.h,
            ..Default::default()
        };
        let now = Instant::now();
        let dpr = if scene.device_scale_factor > 0.0 {
            scene.device_scale_factor
        } else {
            1.0
        };
        let crop_x_css = (crop.x as f32) / dpr;
        let crop_y_css = (crop.y as f32) / dpr;
        let crop_w_css = (crop.w as f32) / dpr;
        let crop_h_css = (crop.h as f32) / dpr;

        let mut uploads = Vec::new();
        let mut out_quads = Vec::new();

        let (flat_quads, total_quads, render_pass_quads) = flatten_render_passes(scene, crop);
        stats.total_quads = total_quads;
        stats.render_pass_quads = render_pass_quads;

        // Pass 1: collect resource IDs for all visible leaf quads (including
        // tiles inside flattened child RenderPasses such as backdrop-filter or
        // rounded-corner cards) and encode uncached tiles in parallel.
        let mut visible_rids: Vec<u32> = Vec::new();
        for fq in &flat_quads {
            match fq.quad.payload {
                QuadPayload::Tile { resource_id, .. }
                | QuadPayload::Texture { resource_id, .. } => {
                    visible_rids.push(resource_id);
                }
                _ => {}
            }
        }
        self.encode_missing_tiles(&visible_rids);

        // Pass 2: emit back-to-front quads in cropped CSS coordinates.
        for fq in flat_quads {
            let quad = fq.quad;
            let dst_x = fq.dst_x / dpr - crop_x_css;
            let dst_y = fq.dst_y / dpr - crop_y_css;
            let dst_w = fq.dst_w / dpr;
            let dst_h = fq.dst_h / dpr;
            if dst_w <= 0.0 || dst_h <= 0.0 {
                continue;
            }

            let cx0 = (fq.clip.x / dpr - crop_x_css).max(0.0);
            let cy0 = (fq.clip.y / dpr - crop_y_css).max(0.0);
            let cx1 = ((fq.clip.x + fq.clip.w) / dpr - crop_x_css).min(crop_w_css);
            let cy1 = ((fq.clip.y + fq.clip.h) / dpr - crop_y_css).min(crop_h_css);
            if cx1 <= cx0 || cy1 <= cy0 {
                continue;
            }

            let (clip_x, clip_y, clip_w, clip_h) = if cx0 <= dst_x + 0.01
                && cy0 <= dst_y + 0.01
                && cx1 >= dst_x + dst_w - 0.01
                && cy1 >= dst_y + dst_h - 0.01
            {
                (None, None, None, None)
            } else {
                (Some(cx0), Some(cy0), Some(cx1 - cx0), Some(cy1 - cy0))
            };

            let opacity = if fq.opacity < 0.999 {
                Some(fq.opacity.clamp(0.0, 1.0))
            } else {
                None
            };

            match quad.payload {
                QuadPayload::Solid { argb } => {
                    stats.solid_quads += 1;
                    out_quads.push(SpeedDialSceneQuad {
                        kind: "solid".to_string(),
                        tile_id: None,
                        color: Some(argb),
                        scroll_node_id: 0,
                        x: dst_x,
                        y: dst_y,
                        width: dst_w,
                        height: dst_h,
                        src_x: None,
                        src_y: None,
                        src_w: None,
                        src_h: None,
                        clip_x,
                        clip_y,
                        clip_w,
                        clip_h,
                        opacity,
                    });
                }
                QuadPayload::Tile {
                    resource_id,
                    tex_coord_rect,
                }
                | QuadPayload::Texture {
                    resource_id,
                    uv_rect: tex_coord_rect,
                    ..
                } => {
                    if matches!(quad.payload, QuadPayload::Tile { .. }) {
                        stats.tile_quads += 1;
                    } else {
                        stats.texture_quads += 1;
                    }
                    if let Some(res) = self.resources.get(&resource_id) {
                        if res.is_video || quad.is_video() || res.recent_hz(now) >= 6 {
                            stats.dynamic_video_quads += 1;
                        }
                        let tile_id = res.tile_id.clone();
                        if self.client_known_tiles.contains(&tile_id) {
                            stats.cache_hit_tiles += 1;
                        } else if let Some(encoded) = self.encoded_cache.get(&tile_id) {
                            stats.new_tiles_sent += 1;
                            stats.new_tile_bytes += encoded.bytes.len();
                            self.client_known_tiles.insert(tile_id.clone());
                            uploads.push(SpeedDialTileNotification {
                                target_id: self.target_id.clone(),
                                tile_id: tile_id.clone(),
                                format: encoded.format.clone(),
                                width: encoded.width,
                                height: encoded.height,
                                dpr,
                                data: encoded.base64_data.clone(),
                            });
                        }

                        let (enc_w, enc_h) = self
                            .encoded_cache
                            .get(&tile_id)
                            .map(|e| (e.width as f32, e.height as f32))
                            .unwrap_or((res.width as f32, res.height as f32));
                        let rx = enc_w / (res.width as f32).max(1.0);
                        let ry = enc_h / (res.height as f32).max(1.0);
                        let qw = (quad.rect.w as f32).max(1.0);
                        let qh = (quad.rect.h as f32).max(1.0);
                        let vx_off = (quad.visible_rect.x - quad.rect.x) as f32;
                        let vy_off = (quad.visible_rect.y - quad.rect.y) as f32;
                        let sx = ((tex_coord_rect.x + (vx_off / qw) * tex_coord_rect.w) * rx)
                            .clamp(0.0, enc_w);
                        let sy = ((tex_coord_rect.y + (vy_off / qh) * tex_coord_rect.h) * ry)
                            .clamp(0.0, enc_h);
                        let sw = ((((quad.visible_rect.w as f32) / qw) * tex_coord_rect.w) * rx)
                            .clamp(0.0, enc_w - sx);
                        let sh = ((((quad.visible_rect.h as f32) / qh) * tex_coord_rect.h) * ry)
                            .clamp(0.0, enc_h - sy);
                        let full_tile = sx <= 0.01
                            && sy <= 0.01
                            && (sw - enc_w).abs() <= 0.5
                            && (sh - enc_h).abs() <= 0.5;

                        out_quads.push(SpeedDialSceneQuad {
                            kind: "tile".to_string(),
                            tile_id: Some(tile_id),
                            color: None,
                            scroll_node_id: 0,
                            x: dst_x,
                            y: dst_y,
                            width: dst_w,
                            height: dst_h,
                            src_x: if full_tile { None } else { Some(sx) },
                            src_y: if full_tile { None } else { Some(sy) },
                            src_w: if full_tile { None } else { Some(sw) },
                            src_h: if full_tile { None } else { Some(sh) },
                            clip_x,
                            clip_y,
                            clip_w,
                            clip_h,
                            opacity,
                        });
                    }
                }
                QuadPayload::RenderPass { .. } => {}
            }
        }

        let vp_w_css = crop_w_css.round().max(1.0) as u32;
        let vp_h_css = crop_h_css.round().max(1.0) as u32;

        let scroll_nodes: Vec<SpeedDialScrollNode> = if scene.scroll_nodes.is_empty() {
            vec![SpeedDialScrollNode {
                id: 0,
                parent_id: None,
                x: 0.0,
                y: 0.0,
                width: vp_w_css as f32,
                height: vp_h_css as f32,
                scroll_x: scene.root_scroll_x,
                scroll_y: scene.root_scroll_y,
                max_scroll_x: 0.0,
                max_scroll_y: 0.0,
                content_width: vp_w_css as f32,
                content_height: vp_h_css as f32,
            }]
        } else {
            scene
                .scroll_nodes
                .iter()
                .map(|sn| {
                    // cc::LayerTreeImpl's ScrollableViewportSize/TotalScrollOffset
                    // are in device pixels when --force-device-scale-factor > 1.
                    // Normalize root scroll metrics back into logical CSS pixels
                    // so they match viewportWidth/Height and window.scrollTo().
                    let scale = if sn.id == 0 && dpr > 1.01 && sn.width > (vp_w_css as f32) * 1.4 {
                        dpr
                    } else {
                        1.0
                    };
                    SpeedDialScrollNode {
                        id: sn.id,
                        parent_id: if sn.parent_id >= 0 {
                            Some(sn.parent_id)
                        } else {
                            None
                        },
                        x: sn.x / scale,
                        y: sn.y / scale,
                        width: sn.width / scale,
                        height: sn.height / scale,
                        scroll_x: sn.scroll_x / scale,
                        scroll_y: sn.scroll_y / scale,
                        max_scroll_x: sn.max_scroll_x / scale,
                        max_scroll_y: sn.max_scroll_y / scale,
                        content_width: sn.content_width / scale,
                        content_height: sn.content_height / scale,
                    }
                })
                .collect()
        };

        let hit_regions: Vec<SpeedDialHitRegion> = scene
            .hit_regions
            .iter()
            .map(|hr| SpeedDialHitRegion {
                x: hr.x,
                y: hr.y,
                width: hr.width,
                height: hr.height,
                scroll_node_id: hr.scroll_node_id,
                pass_through: hr.pass_through,
            })
            .collect();

        stats.scroll_nodes = scroll_nodes.len();
        stats.hit_regions = hit_regions.len();

        let commit = SpeedDialSceneCommit {
            target_id: self.target_id.clone(),
            seq: scene.frame_seq,
            viewport_width: vp_w_css,
            viewport_height: vp_h_css,
            device_scale_factor: dpr,
            page_scale: scene.page_scale_factor.max(0.1),
            background_color: scene.root_bg_argb,
            scroll_nodes,
            hit_regions,
            quads: out_quads,
        };

        (uploads, commit, stats)
    }

    /// Reference software compositor: renders the cropped web content area of
    /// `scene` (including flattened child RenderPasses) into a PNG for visual
    /// verification.
    pub fn composite_scene_to_png(&self, scene: &SceneFrameMsg) -> io::Result<Option<Vec<u8>>> {
        if scene.render_passes.is_empty() {
            return Ok(None);
        }
        let crop = Self::effective_content_rect(scene);
        let out_w = crop.w.max(0) as u32;
        let out_h = crop.h.max(0) as u32;
        if out_w == 0 || out_h == 0 || out_w > 4096 || out_h > 4096 {
            return Ok(None);
        }

        let mut canvas = vec![0u8; (out_w as usize) * (out_h as usize) * 4];
        fill_argb(&mut canvas, scene.root_bg_argb);

        let (flat_quads, _, _) = flatten_render_passes(scene, crop);
        for fq in flat_quads {
            let quad = fq.quad;
            let dx = fq.dst_x - (crop.x as f32);
            let dy = fq.dst_y - (crop.y as f32);
            let dw = fq.dst_w;
            let dh = fq.dst_h;
            let cx0 = (fq.clip.x - (crop.x as f32)).floor() as i32;
            let cy0 = (fq.clip.y - (crop.y as f32)).floor() as i32;
            let cx1 = (fq.clip.x + fq.clip.w - (crop.x as f32)).ceil() as i32;
            let cy1 = (fq.clip.y + fq.clip.h - (crop.y as f32)).ceil() as i32;
            let x0 = (dx.floor() as i32).max(cx0).clamp(0, out_w as i32);
            let y0 = (dy.floor() as i32).max(cy0).clamp(0, out_h as i32);
            let x1 = ((dx + dw).ceil() as i32).min(cx1).clamp(0, out_w as i32);
            let y1 = ((dy + dh).ceil() as i32).min(cy1).clamp(0, out_h as i32);
            if x0 >= x1 || y0 >= y1 {
                continue;
            }

            match quad.payload {
                QuadPayload::Solid { argb } => {
                    let a = (((argb >> 24) & 0xFF) as f32 * fq.opacity).round() as u8;
                    let r = ((argb >> 16) & 0xFF) as u8;
                    let g = ((argb >> 8) & 0xFF) as u8;
                    let b = (argb & 0xFF) as u8;
                    for y in y0..y1 {
                        for x in x0..x1 {
                            blend_pixel(&mut canvas, out_w, x as u32, y as u32, r, g, b, a, false);
                        }
                    }
                }
                QuadPayload::Tile {
                    resource_id,
                    tex_coord_rect,
                }
                | QuadPayload::Texture {
                    resource_id,
                    uv_rect: tex_coord_rect,
                    ..
                } => {
                    let Some(res) = self.resources.get(&resource_id) else {
                        continue;
                    };
                    if res.width == 0 || res.height == 0 {
                        continue;
                    }
                    let qx = quad.rect.x as f32;
                    let qy = quad.rect.y as f32;
                    let qw = (quad.rect.w as f32).max(1.0);
                    let qh = (quad.rect.h as f32).max(1.0);
                    let vx_off = (quad.visible_rect.x as f32) - qx;
                    let vy_off = (quad.visible_rect.y as f32) - qy;

                    for y in y0..y1 {
                        let ty = ((y as f32) - dy) / dh.max(1.0);
                        let sy_f = tex_coord_rect.y
                            + ((vy_off + ty * (quad.visible_rect.h as f32)) / qh)
                                * tex_coord_rect.h;
                        let sy = (sy_f.floor() as i32).clamp(0, (res.height as i32) - 1) as u32;
                        for x in x0..x1 {
                            let tx = ((x as f32) - dx) / dw.max(1.0);
                            let sx_f = tex_coord_rect.x
                                + ((vx_off + tx * (quad.visible_rect.w as f32)) / qw)
                                    * tex_coord_rect.w;
                            let sx =
                                (sx_f.floor() as i32).clamp(0, (res.width as i32) - 1) as u32;
                            let si = ((sy as usize) * (res.width as usize) + (sx as usize)) * 4;
                            let r = res.pixels[si];
                            let g = res.pixels[si + 1];
                            let b = res.pixels[si + 2];
                            let a = ((res.pixels[si + 3] as f32) * fq.opacity).round() as u8;
                            blend_pixel(&mut canvas, out_w, x as u32, y as u32, r, g, b, a, true);
                        }
                    }
                }
                QuadPayload::RenderPass { .. } => {}
            }
        }

        let png_bytes = encode_rgba_png(out_w, out_h, &canvas)?;
        Ok(Some(png_bytes))
    }
}

#[derive(Debug, Clone, Copy)]
struct FlattenedQuad<'a> {
    quad: &'a DrawQuadMsg,
    dst_x: f32,
    dst_y: f32,
    dst_w: f32,
    dst_h: f32,
    clip: RectF,
    opacity: f32,
}

fn flatten_render_passes(
    scene: &SceneFrameMsg,
    crop: RectI,
) -> (Vec<FlattenedQuad<'_>>, usize, usize) {
    let Some(root_pass) = scene.render_passes.last() else {
        return (Vec::new(), 0, 0);
    };
    let mut pass_map: HashMap<u64, &RenderPassMsg> =
        HashMap::with_capacity(scene.render_passes.len());
    for pass in &scene.render_passes {
        pass_map.insert(pass.pass_id, pass);
    }
    let root_clip = RectF {
        x: crop.x as f32,
        y: crop.y as f32,
        w: crop.w as f32,
        h: crop.h as f32,
    };
    let mut out = Vec::new();
    let mut visited = vec![root_pass.pass_id];
    let mut total_quads = 0usize;
    let mut render_pass_quads = 0usize;
    flatten_pass_recursive(
        root_pass,
        &pass_map,
        &MAT4_IDENTITY,
        root_clip,
        1.0,
        0,
        &mut visited,
        &mut out,
        &mut total_quads,
        &mut render_pass_quads,
    );
    (out, total_quads, render_pass_quads)
}

#[allow(clippy::too_many_arguments)]
fn flatten_pass_recursive<'a>(
    pass: &'a RenderPassMsg,
    pass_map: &HashMap<u64, &'a RenderPassMsg>,
    pass_to_root: &[f32; 16],
    accum_clip: RectF,
    accum_opacity: f32,
    depth: usize,
    visited: &mut Vec<u64>,
    out: &mut Vec<FlattenedQuad<'a>>,
    total_quads: &mut usize,
    render_pass_quads: &mut usize,
) {
    // Chromium viz quad_list is front-to-back; reverse to paint back-to-front.
    for quad in pass.quads.iter().rev() {
        *total_quads += 1;
        let quad_to_root = mat4_mul(pass_to_root, &quad.transform);
        let (dst_x, dst_y, dst_w, dst_h) = map_rect_with_mat4(quad.visible_rect, &quad_to_root);
        if dst_w <= 0.0 || dst_h <= 0.0 {
            continue;
        }
        let mut effective_clip = accum_clip;
        if let Some(c) = quad.clip_rect {
            let (cx, cy, cw, ch) = map_rect_with_mat4(c, pass_to_root);
            effective_clip = intersect_rect_f(
                effective_clip,
                RectF {
                    x: cx,
                    y: cy,
                    w: cw,
                    h: ch,
                },
            );
        }
        let dst_rect = RectF {
            x: dst_x,
            y: dst_y,
            w: dst_w,
            h: dst_h,
        };
        let visible_overlap = intersect_rect_f(effective_clip, dst_rect);
        if visible_overlap.w <= 0.0 || visible_overlap.h <= 0.0 {
            continue;
        }
        let eff_opacity = (accum_opacity * quad.opacity).clamp(0.0, 1.0);
        if eff_opacity <= 0.001 {
            continue;
        }

        match quad.payload {
            QuadPayload::RenderPass { child_pass_id } => {
                *render_pass_quads += 1;
                if depth < MAX_RENDER_PASS_DEPTH && !visited.contains(&child_pass_id) {
                    if let Some(child_pass) = pass_map.get(&child_pass_id) {
                        visited.push(child_pass_id);
                        flatten_pass_recursive(
                            child_pass,
                            pass_map,
                            &quad_to_root,
                            visible_overlap,
                            eff_opacity,
                            depth + 1,
                            visited,
                            out,
                            total_quads,
                            render_pass_quads,
                        );
                        visited.pop();
                    }
                }
            }
            QuadPayload::Solid { .. } | QuadPayload::Tile { .. } | QuadPayload::Texture { .. } => {
                out.push(FlattenedQuad {
                    quad,
                    dst_x,
                    dst_y,
                    dst_w,
                    dst_h,
                    clip: effective_clip,
                    opacity: eff_opacity,
                });
            }
        }
    }
}

fn intersect_rect_f(a: RectF, b: RectF) -> RectF {
    let x0 = a.x.max(b.x);
    let y0 = a.y.max(b.y);
    let x1 = (a.x + a.w).min(b.x + b.w);
    let y1 = (a.y + a.h).min(b.y + b.h);
    RectF {
        x: x0,
        y: y0,
        w: (x1 - x0).max(0.0),
        h: (y1 - y0).max(0.0),
    }
}

fn mat4_mul(a: &[f32; 16], b: &[f32; 16]) -> [f32; 16] {
    let mut out = [0.0f32; 16];
    for col in 0..4 {
        for row in 0..4 {
            out[col * 4 + row] = a[row] * b[col * 4]
                + a[4 + row] * b[col * 4 + 1]
                + a[8 + row] * b[col * 4 + 2]
                + a[12 + row] * b[col * 4 + 3];
        }
    }
    out
}

fn map_rect_with_mat4(r: RectI, m: &[f32; 16]) -> (f32, f32, f32, f32) {
    let pts = [
        transform_pt(m, r.x as f32, r.y as f32),
        transform_pt(m, (r.x + r.w) as f32, r.y as f32),
        transform_pt(m, r.x as f32, (r.y + r.h) as f32),
        transform_pt(m, (r.x + r.w) as f32, (r.y + r.h) as f32),
    ];
    let min_x = pts.iter().map(|p| p.0).fold(f32::INFINITY, f32::min);
    let min_y = pts.iter().map(|p| p.1).fold(f32::INFINITY, f32::min);
    let max_x = pts.iter().map(|p| p.0).fold(f32::NEG_INFINITY, f32::max);
    let max_y = pts.iter().map(|p| p.1).fold(f32::NEG_INFINITY, f32::max);
    (min_x, min_y, (max_x - min_x).max(0.0), (max_y - min_y).max(0.0))
}

fn transform_pt(m: &[f32; 16], x: f32, y: f32) -> (f32, f32) {
    let nx = m[0] * x + m[4] * y + m[12];
    let ny = m[1] * x + m[5] * y + m[13];
    let nw = m[3] * x + m[7] * y + m[15];
    if nw.abs() > 1e-6 && (nw - 1.0).abs() > 1e-6 {
        (nx / nw, ny / nw)
    } else {
        (nx, ny)
    }
}

fn fill_argb(canvas: &mut [u8], argb: u32) {
    let a = ((argb >> 24) & 0xFF) as u8;
    let r = ((argb >> 16) & 0xFF) as u8;
    let g = ((argb >> 8) & 0xFF) as u8;
    let b = (argb & 0xFF) as u8;
    for px in canvas.chunks_exact_mut(4) {
        px[0] = r;
        px[1] = g;
        px[2] = b;
        px[3] = a;
    }
}

#[allow(clippy::too_many_arguments)]
fn blend_pixel(
    canvas: &mut [u8],
    width: u32,
    x: u32,
    y: u32,
    sr: u8,
    sg: u8,
    sb: u8,
    sa: u8,
    premul: bool,
) {
    let idx = ((y as usize) * (width as usize) + (x as usize)) * 4;
    if sa == 255 {
        canvas[idx] = sr;
        canvas[idx + 1] = sg;
        canvas[idx + 2] = sb;
        canvas[idx + 3] = 255;
        return;
    }
    if sa == 0 {
        return;
    }
    let inv_a = 255 - sa as u32;
    let dr = canvas[idx] as u32;
    let dg = canvas[idx + 1] as u32;
    let db = canvas[idx + 2] as u32;
    let da = canvas[idx + 3] as u32;
    let (r, g, b) = if premul {
        (
            (sr as u32 + (dr * inv_a) / 255).min(255) as u8,
            (sg as u32 + (dg * inv_a) / 255).min(255) as u8,
            (sb as u32 + (db * inv_a) / 255).min(255) as u8,
        )
    } else {
        let a = sa as u32;
        (
            ((sr as u32 * a + dr * inv_a) / 255).min(255) as u8,
            ((sg as u32 * a + dg * inv_a) / 255).min(255) as u8,
            ((sb as u32 * a + db * inv_a) / 255).min(255) as u8,
        )
    };
    canvas[idx] = r;
    canvas[idx + 1] = g;
    canvas[idx + 2] = b;
    canvas[idx + 3] = (sa as u32 + (da * inv_a) / 255).min(255) as u8;
}

fn is_fully_opaque(rgba: &[u8]) -> bool {
    rgba.chunks_exact(4).all(|px| px[3] == 255)
}

fn box_downscale_rgba(pixels: &[u8], width: u32, height: u32, factor: u32) -> (u32, u32, Vec<u8>) {
    if factor <= 1 || width <= 1 || height <= 1 {
        return (width, height, pixels.to_vec());
    }
    let out_w = width.div_ceil(factor).max(1);
    let out_h = height.div_ceil(factor).max(1);
    let mut out = vec![0u8; (out_w as usize) * (out_h as usize) * 4];
    let w = width as usize;
    let h = height as usize;
    let f = factor as usize;

    for oy in 0..(out_h as usize) {
        let sy0 = oy * f;
        let sy1 = (sy0 + f).min(h);
        for ox in 0..(out_w as usize) {
            let sx0 = ox * f;
            let sx1 = (sx0 + f).min(w);
            let mut sr: u32 = 0;
            let mut sg: u32 = 0;
            let mut sb: u32 = 0;
            let mut sa: u32 = 0;
            let mut count: u32 = 0;
            for sy in sy0..sy1 {
                let row = sy * w;
                for sx in sx0..sx1 {
                    let idx = (row + sx) * 4;
                    sr += pixels[idx] as u32;
                    sg += pixels[idx + 1] as u32;
                    sb += pixels[idx + 2] as u32;
                    sa += pixels[idx + 3] as u32;
                    count += 1;
                }
            }
            let di = (oy * (out_w as usize) + ox) * 4;
            out[di] = (sr / count) as u8;
            out[di + 1] = (sg / count) as u8;
            out[di + 2] = (sb / count) as u8;
            out[di + 3] = (sa / count) as u8;
        }
    }
    (out_w, out_h, out)
}

/// Gentle 4-bit channel quantization for oversized smooth-gradient transparent
/// canvases (preserves exact 0 and 255 and maintains premultiplied rgb <= a)
/// so lossless WebP shrinks multi-megabyte animated glow layers by 30-80x.
fn quantize_rgba_premul_4bit(pixels: &[u8]) -> Vec<u8> {
    #[inline]
    fn q4(v: u8) -> u8 {
        if v == 0 || v == 255 {
            v
        } else {
            let step = ((v as u16 + 8) / 16).min(15) as u8;
            step * 17
        }
    }
    let mut out = Vec::with_capacity(pixels.len());
    for px in pixels.chunks_exact(4) {
        let a = q4(px[3]);
        if a == 0 {
            out.extend_from_slice(&[0, 0, 0, 0]);
        } else {
            out.push(q4(px[0]).min(a));
            out.push(q4(px[1]).min(a));
            out.push(q4(px[2]).min(a));
            out.push(a);
        }
    }
    out
}

fn downscale_factor_for_budget(width: u32, height: u32, max_pixels: u64) -> u32 {
    let total = (width as u64) * (height as u64);
    if total <= max_pixels {
        return 1;
    }
    let ratio = (total as f64) / (max_pixels as f64);
    (ratio.sqrt().ceil() as u32).clamp(2, 8)
}

fn encode_stored_resource(res: &StoredResource, tile_id: String) -> io::Result<EncodedTile> {
    let total_pixels = (res.width as u64) * (res.height as u64);
    let mut out_w = res.width;
    let mut out_h = res.height;

    let (format, bytes) = if res.is_video {
        let factor = downscale_factor_for_budget(res.width, res.height, LARGE_OPAQUE_TARGET_PIXELS);
        if factor > 1 {
            let (dw, dh, scaled) = box_downscale_rgba(&res.pixels, res.width, res.height, factor);
            out_w = dw;
            out_h = dh;
            ("jpeg".to_string(), encode_rgba_jpeg(dw, dh, &scaled, 80)?)
        } else {
            (
                "jpeg".to_string(),
                encode_rgba_jpeg(res.width, res.height, &res.pixels, 84)?,
            )
        }
    } else if total_pixels > LARGE_RESOURCE_PIXELS {
        if is_fully_opaque(&res.pixels) {
            let factor =
                downscale_factor_for_budget(res.width, res.height, LARGE_OPAQUE_TARGET_PIXELS);
            let (dw, dh, buf) = if factor > 1 {
                box_downscale_rgba(&res.pixels, res.width, res.height, factor)
            } else {
                (res.width, res.height, res.pixels.clone())
            };
            out_w = dw;
            out_h = dh;
            ("jpeg".to_string(), encode_rgba_jpeg(dw, dh, &buf, 82)?)
        } else {
            let factor =
                downscale_factor_for_budget(res.width, res.height, LARGE_ALPHA_TARGET_PIXELS);
            let (dw, dh, scaled) = box_downscale_rgba(&res.pixels, res.width, res.height, factor);
            out_w = dw;
            out_h = dh;
            let webp = encode_rgba_webp(dw, dh, &scaled)?;
            if webp.len() > ALPHA_QUANT_WEBP_THRESHOLD_BYTES {
                let quantized = quantize_rgba_premul_4bit(&scaled);
                let qwebp = encode_rgba_webp(dw, dh, &quantized)?;
                if qwebp.len() < webp.len() {
                    ("webp".to_string(), qwebp)
                } else {
                    ("webp".to_string(), webp)
                }
            } else {
                ("webp".to_string(), webp)
            }
        }
    } else {
        match encode_rgba_webp(res.width, res.height, &res.pixels) {
            Ok(webp) => {
                if webp.len() > PHOTO_JPEG_WEBP_THRESHOLD_BYTES
                    && is_fully_opaque(&res.pixels)
                {
                    if let Ok(jpeg) = encode_rgba_jpeg(res.width, res.height, &res.pixels, 85) {
                        if jpeg.len() * 2 < webp.len() {
                            ("jpeg".to_string(), jpeg)
                        } else {
                            ("webp".to_string(), webp)
                        }
                    } else {
                        ("webp".to_string(), webp)
                    }
                } else if webp.len() > ALPHA_QUANT_WEBP_THRESHOLD_BYTES * 2 {
                    let (dw, dh, scaled) = box_downscale_rgba(&res.pixels, res.width, res.height, 2);
                    let quantized = quantize_rgba_premul_4bit(&scaled);
                    if let Ok(qwebp) = encode_rgba_webp(dw, dh, &quantized) {
                        if qwebp.len() * 2 < webp.len() {
                            out_w = dw;
                            out_h = dh;
                            ("webp".to_string(), qwebp)
                        } else {
                            ("webp".to_string(), webp)
                        }
                    } else {
                        ("webp".to_string(), webp)
                    }
                } else {
                    ("webp".to_string(), webp)
                }
            }
            Err(_) => (
                "png".to_string(),
                encode_rgba_png(res.width, res.height, &res.pixels)?,
            ),
        }
    };
    let base64_data = BASE64.encode(&bytes);
    Ok(EncodedTile {
        tile_id,
        format,
        width: out_w,
        height: out_h,
        bytes,
        base64_data,
    })
}

pub fn encode_rgba_webp(width: u32, height: u32, rgba: &[u8]) -> io::Result<Vec<u8>> {
    let mut out = Vec::new();
    let encoder = WebPEncoder::new(&mut out);
    encoder
        .encode(rgba, width, height, WebpColorType::Rgba8)
        .map_err(|e| io::Error::other(format!("{e:?}")))?;
    Ok(out)
}

pub fn encode_rgba_jpeg(width: u32, height: u32, rgba: &[u8], quality: u8) -> io::Result<Vec<u8>> {
    let mut out = Vec::new();
    let encoder = JpegEncoder::new(&mut out, quality);
    encoder
        .encode(rgba, width as u16, height as u16, JpegColorType::Rgba)
        .map_err(|e| io::Error::other(e.to_string()))?;
    Ok(out)
}

pub fn encode_rgba_png(width: u32, height: u32, rgba: &[u8]) -> io::Result<Vec<u8>> {
    let mut out = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut out, width, height);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        encoder.set_compression(png::Compression::Fast);
        let mut writer = encoder
            .write_header()
            .map_err(|e| io::Error::other(e.to_string()))?;
        writer
            .write_image_data(rgba)
            .map_err(|e| io::Error::other(e.to_string()))?;
    }
    Ok(out)
}

fn content_tile_id(width: u32, height: u32, is_dynamic: bool, pixels: &[u8]) -> String {
    let mut h1: u64 = if is_dynamic {
        0x9e3779b97f4a7c15
    } else {
        0xcbf29ce484222325
    };
    let mut h2: u64 = 0x84222325cbf29ce4;
    for b in width.to_le_bytes().into_iter().chain(height.to_le_bytes()) {
        h1 ^= b as u64;
        h1 = h1.wrapping_mul(0x100000001b3);
        h2 ^= b as u64;
        h2 = h2.wrapping_mul(0x100000001b3).rotate_left(7);
    }
    for &b in pixels {
        h1 ^= b as u64;
        h1 = h1.wrapping_mul(0x100000001b3);
        h2 = (h2 ^ (b as u64)).wrapping_mul(0x100000001b3);
    }
    format!("v_{h1:016x}{h2:016x}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::{HitRegionMeta, RectF, RenderPassMsg, ScrollNodeMeta};

    #[test]
    fn encodes_webp_static_and_jpeg_video_and_crops_content_rect() {
        let mut engine = SidecarEngine::new("tab-1");
        let pixels = vec![0xAA; 16 * 16 * 4];
        let (id1, hit1) = engine
            .ingest_resource(ResourcePixelsMsg {
                resource_id: 1,
                width: 16,
                height: 16,
                pixel_format: 1,
                is_video: false,
                pixels: pixels.clone(),
            })
            .unwrap();
        assert!(!hit1);

        let (vid_id, _) = engine
            .ingest_resource(ResourcePixelsMsg {
                resource_id: 2,
                width: 16,
                height: 16,
                pixel_format: 1,
                is_video: true,
                pixels,
            })
            .unwrap();
        engine.encode_missing_tiles(&[1, 2]);
        assert_eq!(engine.encoded_cache.get(&id1).unwrap().format, "webp");
        assert_eq!(engine.encoded_cache.get(&vid_id).unwrap().format, "jpeg");

        let identity = [
            1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0,
        ];
        let scene = SceneFrameMsg {
            frame_seq: 1,
            timestamp_us: 1000,
            viewport_width: 390,
            viewport_height: 760,
            device_scale_factor: 1.0,
            page_scale_factor: 1.0,
            root_scroll_x: 0.0,
            root_scroll_y: 40.0,
            root_bg_argb: 0xFF0D1117,
            content_rect: RectI { x: 0, y: 40, w: 390, h: 720 },
            scroll_nodes: vec![ScrollNodeMeta {
                id: 0,
                parent_id: -1,
                x: 0.0,
                y: 0.0,
                width: 390.0,
                height: 720.0,
                scroll_x: 0.0,
                scroll_y: 40.0,
                max_scroll_x: 0.0,
                max_scroll_y: 1280.0,
                content_width: 390.0,
                content_height: 2000.0,
            }],
            hit_regions: vec![HitRegionMeta {
                x: 20.0,
                y: 80.0,
                width: 200.0,
                height: 120.0,
                scroll_node_id: 0,
                pass_through: true,
            }],
            render_passes: vec![RenderPassMsg {
                pass_id: 1,
                output_rect: RectI { x: 0, y: 0, w: 390, h: 760 },
                damage_rect: RectI { x: 0, y: 0, w: 390, h: 760 },
                transform_to_root: identity,
                has_transparent_bg: false,
                quads: vec![
                    // Infobar quad at y=0..40 -> must be cropped out!
                    DrawQuadMsg {
                        flags: 0,
                        blend_mode: 0,
                        opacity: 1.0,
                        rect: RectI { x: 0, y: 0, w: 390, h: 40 },
                        visible_rect: RectI { x: 0, y: 0, w: 390, h: 40 },
                        clip_rect: None,
                        transform: identity,
                        payload: QuadPayload::Solid { argb: 0xFFFFFFFF },
                    },
                    // Web content tile at y=40..56 -> shifted to y=0..16!
                    DrawQuadMsg {
                        flags: 0,
                        blend_mode: 0,
                        opacity: 1.0,
                        rect: RectI { x: 0, y: 40, w: 16, h: 16 },
                        visible_rect: RectI { x: 0, y: 40, w: 16, h: 16 },
                        clip_rect: None,
                        transform: identity,
                        payload: QuadPayload::Tile {
                            resource_id: 1,
                            tex_coord_rect: RectF { x: 0.0, y: 0.0, w: 16.0, h: 16.0 },
                        },
                    },
                ],
            }],
        };

        let (uploads, commit, _) = engine.process_scene(&scene);
        assert_eq!(uploads.len(), 1);
        assert_eq!(uploads[0].format, "webp");
        assert_eq!(commit.viewport_height, 720);
        assert_eq!(commit.quads.len(), 1);
        assert_eq!(commit.quads[0].y, 0.0);
        assert_eq!(commit.scroll_nodes[0].max_scroll_y, 1280.0);
        assert_eq!(commit.hit_regions.len(), 1);
    }

    #[test]
    fn flattens_child_render_passes_with_transforms_clips_and_opacity() {
        let mut engine = SidecarEngine::new("tab-1");
        let bg_px = vec![0xEE; 16 * 16 * 4];
        let card_px = vec![0x22; 16 * 16 * 4];
        engine
            .ingest_resource(ResourcePixelsMsg {
                resource_id: 10,
                width: 16,
                height: 16,
                pixel_format: 1,
                is_video: false,
                pixels: bg_px,
            })
            .unwrap();
        engine
            .ingest_resource(ResourcePixelsMsg {
                resource_id: 20,
                width: 16,
                height: 16,
                pixel_format: 1,
                is_video: false,
                pixels: card_px,
            })
            .unwrap();

        let translate = |tx: f32, ty: f32| -> [f32; 16] {
            [
                1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, tx, ty, 0.0, 1.0,
            ]
        };

        // Child pass id=4 at (-64, -24) with transform_to_root (tx=84, ty=414),
        // matching a backdrop-filter/rounded-corner login card inside root_pass.
        let child_pass = RenderPassMsg {
            pass_id: 4,
            output_rect: RectI { x: -64, y: -24, w: 400, h: 500 },
            damage_rect: RectI { x: -64, y: -24, w: 400, h: 500 },
            transform_to_root: translate(84.0, 414.0),
            has_transparent_bg: true,
            quads: vec![DrawQuadMsg {
                flags: 0,
                blend_mode: 0,
                opacity: 0.8,
                rect: RectI { x: 0, y: 0, w: 200, h: 200 },
                visible_rect: RectI { x: 0, y: 0, w: 200, h: 200 },
                clip_rect: None,
                transform: translate(-64.0, -24.0),
                payload: QuadPayload::Tile {
                    resource_id: 20,
                    tex_coord_rect: RectF { x: 0.0, y: 0.0, w: 16.0, h: 16.0 },
                },
            }],
        };

        // Root pass id=1: front-to-back order -> child pass (4) is ON TOP of backdrop (10).
        let root_pass = RenderPassMsg {
            pass_id: 1,
            output_rect: RectI { x: 0, y: 0, w: 1000, h: 1688 },
            damage_rect: RectI { x: 0, y: 0, w: 1000, h: 1688 },
            transform_to_root: MAT4_IDENTITY,
            has_transparent_bg: false,
            quads: vec![
                DrawQuadMsg {
                    flags: 0,
                    blend_mode: 0,
                    opacity: 0.5,
                    rect: RectI { x: -64, y: -24, w: 400, h: 500 },
                    visible_rect: RectI { x: -64, y: -24, w: 400, h: 500 },
                    clip_rect: Some(RectI { x: 0, y: 286, w: 1000, h: 1402 }),
                    transform: translate(84.0, 414.0),
                    payload: QuadPayload::RenderPass { child_pass_id: 4 },
                },
                DrawQuadMsg {
                    flags: 0,
                    blend_mode: 0,
                    opacity: 1.0,
                    rect: RectI { x: 0, y: 0, w: 1000, h: 1402 },
                    visible_rect: RectI { x: 0, y: 0, w: 1000, h: 1402 },
                    clip_rect: Some(RectI { x: 0, y: 286, w: 1000, h: 1402 }),
                    transform: translate(0.0, 286.0),
                    payload: QuadPayload::Tile {
                        resource_id: 10,
                        tex_coord_rect: RectF { x: 0.0, y: 0.0, w: 16.0, h: 16.0 },
                    },
                },
            ],
        };

        let scene = SceneFrameMsg {
            frame_seq: 1,
            timestamp_us: 1000,
            viewport_width: 1000,
            viewport_height: 1688,
            device_scale_factor: 2.0,
            page_scale_factor: 1.0,
            root_scroll_x: 0.0,
            root_scroll_y: 0.0,
            root_bg_argb: 0xFFFFFFFF,
            content_rect: RectI { x: 0, y: 286, w: 1000, h: 1402 },
            scroll_nodes: vec![],
            hit_regions: vec![],
            render_passes: vec![child_pass, root_pass],
        };

        let (uploads, commit, stats) = engine.process_scene(&scene);
        assert_eq!(stats.render_pass_quads, 1);
        assert_eq!(uploads.len(), 2);
        assert_eq!(commit.quads.len(), 2);
        // Back-to-front: backdrop first, child RenderPass card on top!
        assert_eq!(commit.quads[0].x, 0.0);
        assert_eq!(commit.quads[0].y, 0.0);
        // Child tile: root px = (84 - 64, 414 - 24) = (20, 390);
        // minus content_rect (0, 286) = (20, 104); / dpr 2.0 = (10, 52).
        assert!((commit.quads[1].x - 10.0).abs() < 0.01);
        assert!((commit.quads[1].y - 52.0).abs() < 0.01);
        assert!((commit.quads[1].width - 100.0).abs() < 0.01);
        assert!((commit.quads[1].opacity.unwrap() - 0.4).abs() < 0.01);
    }

    #[test]
    fn downscales_and_compresses_oversized_transparent_canvas_and_scales_src_rect() {
        let mut engine = SidecarEngine::new("tab-1");
        let w = 800u32;
        let h = 1200u32;
        let mut pixels = vec![0u8; (w as usize) * (h as usize) * 4];
        for y in 0..h {
            for x in 0..w {
                let idx = ((y as usize) * (w as usize) + (x as usize)) * 4;
                // Smooth radial-like transparent ember gradient (like hero-fire).
                let a = (((x / 4) + (y / 6)) % 200) as u8;
                pixels[idx] = a;
                pixels[idx + 1] = a / 2;
                pixels[idx + 2] = a / 8;
                pixels[idx + 3] = a;
            }
        }
        let (tid, _) = engine
            .ingest_resource(ResourcePixelsMsg {
                resource_id: 77,
                width: w,
                height: h,
                pixel_format: 1,
                is_video: false,
                pixels,
            })
            .unwrap();

        let scene = SceneFrameMsg {
            frame_seq: 1,
            timestamp_us: 1000,
            viewport_width: 800,
            viewport_height: 1200,
            device_scale_factor: 2.0,
            page_scale_factor: 1.0,
            root_scroll_x: 0.0,
            root_scroll_y: 0.0,
            root_bg_argb: 0xFF000000,
            content_rect: RectI { x: 0, y: 0, w: 800, h: 1200 },
            scroll_nodes: vec![],
            hit_regions: vec![],
            render_passes: vec![RenderPassMsg {
                pass_id: 1,
                output_rect: RectI { x: 0, y: 0, w: 800, h: 1200 },
                damage_rect: RectI { x: 0, y: 0, w: 800, h: 1200 },
                transform_to_root: MAT4_IDENTITY,
                has_transparent_bg: false,
                quads: vec![DrawQuadMsg {
                    flags: 0,
                    blend_mode: 0,
                    opacity: 1.0,
                    rect: RectI { x: 0, y: 0, w: 800, h: 1200 },
                    visible_rect: RectI { x: 0, y: 0, w: 800, h: 600 },
                    clip_rect: None,
                    transform: MAT4_IDENTITY,
                    payload: QuadPayload::Texture {
                        resource_id: 77,
                        uv_rect: RectF { x: 0.0, y: 0.0, w: 800.0, h: 1200.0 },
                        bg_argb: 0,
                    },
                }],
            }],
        };

        let (uploads, commit, _) = engine.process_scene(&scene);
        assert_eq!(uploads.len(), 1);
        let enc = engine.get_encoded_tile(&tid).unwrap();
        assert!(enc.width < w && enc.height < h);
        // Must compress dramatically below raw/lossless size.
        assert!(enc.bytes.len() < 120 * 1024);
        // src_h must be scaled into encoded tile coordinates (half of enc.height).
        let q = &commit.quads[0];
        assert!((q.src_h.unwrap() - (enc.height as f32) * 0.5).abs() < 1.0);
    }
}
