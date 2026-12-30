//! Binary wire parser for Chromium's `SpeedDialVizExporter` (`SDVZ` v1/v2)
//! and renderer `cc::ScrollTree` + `TouchActionRegion` metadata (`SDM1`).
#![allow(dead_code)]

use std::io::{self, Read};

pub const MAGIC: &[u8; 4] = b"SDVZ";
pub const PROTOCOL_VERSION_V1: u8 = 1;
pub const PROTOCOL_VERSION_V2: u8 = 2;

pub const MSG_HELLO: u8 = 1;
pub const MSG_RESOURCE_PIXELS: u8 = 2;
pub const MSG_SCENE_FRAME: u8 = 3;
pub const MSG_RESOURCE_RELEASE: u8 = 4;

pub const QUAD_SOLID: u8 = 1;
pub const QUAD_TILE: u8 = 2;
pub const QUAD_TEXTURE: u8 = 3;
pub const QUAD_RENDER_PASS: u8 = 4;

pub const QUAD_FLAG_HAS_CLIP: u8 = 1 << 0;
pub const QUAD_FLAG_NEEDS_BLENDING: u8 = 1 << 1;
pub const QUAD_FLAG_IS_VIDEO: u8 = 1 << 2;

pub const HIT_FLAG_PASS_THROUGH: u32 = 1 << 0;

#[derive(Debug, Clone)]
pub enum VizMessage {
    Hello(HelloMsg),
    ResourcePixels(ResourcePixelsMsg),
    SceneFrame(SceneFrameMsg),
    ResourceRelease(Vec<u32>),
}

#[derive(Debug, Clone)]
pub struct HelloMsg {
    pub pid: u32,
    pub renderer_kind: u8, // 1 = software, 2 = gpu
}

#[derive(Debug, Clone)]
pub struct ResourcePixelsMsg {
    pub resource_id: u32,
    pub width: u32,
    pub height: u32,
    pub pixel_format: u8, // 1 = RGBA8_PREMUL
    pub is_video: bool,
    pub pixels: Vec<u8>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct RectI {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

#[derive(Debug, Clone, Copy, Default)]
pub struct RectF {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
}

#[derive(Debug, Clone)]
pub struct ScrollNodeMeta {
    pub id: i32,
    pub parent_id: i32,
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

#[derive(Debug, Clone)]
pub struct HitRegionMeta {
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
    pub scroll_node_id: i32,
    pub pass_through: bool,
}

#[derive(Debug, Clone)]
pub enum QuadPayload {
    Solid { argb: u32 },
    Tile { resource_id: u32, tex_coord_rect: RectF },
    Texture { resource_id: u32, uv_rect: RectF, bg_argb: u32 },
    RenderPass { child_pass_id: u64 },
}

#[derive(Debug, Clone)]
pub struct DrawQuadMsg {
    pub flags: u8,
    pub blend_mode: u8,
    pub opacity: f32,
    pub rect: RectI,
    pub visible_rect: RectI,
    pub clip_rect: Option<RectI>,
    pub transform: [f32; 16], // col-major 4x4
    pub payload: QuadPayload,
}

impl DrawQuadMsg {
    pub fn is_video(&self) -> bool {
        (self.flags & QUAD_FLAG_IS_VIDEO) != 0
    }
}

#[derive(Debug, Clone)]
pub struct RenderPassMsg {
    pub pass_id: u64,
    pub output_rect: RectI,
    pub damage_rect: RectI,
    pub transform_to_root: [f32; 16],
    pub has_transparent_bg: bool,
    pub quads: Vec<DrawQuadMsg>,
}

#[derive(Debug, Clone)]
pub struct SceneFrameMsg {
    pub frame_seq: u64,
    pub timestamp_us: u64,
    pub viewport_width: u32,
    pub viewport_height: u32,
    pub device_scale_factor: f32,
    pub page_scale_factor: f32,
    pub root_scroll_x: f32,
    pub root_scroll_y: f32,
    pub root_bg_argb: u32,
    /// Web content bounding rect in root display pixels (excludes Chrome UI/infobar).
    pub content_rect: RectI,
    pub scroll_nodes: Vec<ScrollNodeMeta>,
    pub hit_regions: Vec<HitRegionMeta>,
    pub render_passes: Vec<RenderPassMsg>,
}

pub fn read_message<R: Read>(reader: &mut R) -> io::Result<Option<VizMessage>> {
    let mut hdr = [0u8; 12];
    match reader.read_exact(&mut hdr) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e),
    }

    if &hdr[0..4] != MAGIC {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("Invalid SDVZ magic: {:?}", &hdr[0..4]),
        ));
    }
    let version = hdr[4];
    if version != PROTOCOL_VERSION_V1 && version != PROTOCOL_VERSION_V2 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("Unsupported SDVZ version: {version}"),
        ));
    }
    let msg_type = hdr[5];
    let len = u32::from_le_bytes([hdr[8], hdr[9], hdr[10], hdr[11]]) as usize;
    if len > 128 * 1024 * 1024 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("SDVZ message too large: {len} bytes"),
        ));
    }

    let mut payload = vec![0u8; len];
    if len > 0 {
        reader.read_exact(&mut payload)?;
    }

    let mut cur = Cursor::new(&payload);
    let msg = match msg_type {
        MSG_HELLO => {
            let pid = cur.u32()?;
            let renderer_kind = cur.u8()?;
            VizMessage::Hello(HelloMsg { pid, renderer_kind })
        }
        MSG_RESOURCE_PIXELS => {
            let resource_id = cur.u32()?;
            let width = cur.u32()?;
            let height = cur.u32()?;
            let pixel_format = cur.u8()?;
            let is_video = cur.u8()? != 0;
            let _reserved = cur.u16()?;
            let expected = (width as usize)
                .checked_mul(height as usize)
                .and_then(|n| n.checked_mul(4))
                .ok_or_else(|| {
                    io::Error::new(io::ErrorKind::InvalidData, "Resource dimensions overflow")
                })?;
            let pixels = cur.bytes(expected)?.to_vec();
            VizMessage::ResourcePixels(ResourcePixelsMsg {
                resource_id,
                width,
                height,
                pixel_format,
                is_video,
                pixels,
            })
        }
        MSG_SCENE_FRAME => {
            let frame_seq = cur.u64()?;
            let timestamp_us = cur.u64()?;
            let viewport_width = cur.u32()?;
            let viewport_height = cur.u32()?;
            let device_scale_factor = cur.f32()?;
            let page_scale_factor = cur.f32()?;
            let root_scroll_x = cur.f32()?;
            let root_scroll_y = cur.f32()?;
            let root_bg_argb = cur.u32()?;

            let (content_rect, scroll_nodes, hit_regions) = if version >= PROTOCOL_VERSION_V2 {
                let cr = cur.rect_i()?;
                let meta_len = cur.u32()? as usize;
                let meta_bytes = cur.bytes(meta_len)?;
                let (sns, hrs) = parse_sdm1_meta(meta_bytes);
                (cr, sns, hrs)
            } else {
                (
                    RectI {
                        x: 0,
                        y: 0,
                        w: viewport_width as i32,
                        h: viewport_height as i32,
                    },
                    Vec::new(),
                    Vec::new(),
                )
            };

            let pass_count = cur.u32()? as usize;
            let mut render_passes = Vec::with_capacity(pass_count.min(256));

            for _ in 0..pass_count {
                let pass_id = cur.u64()?;
                let output_rect = cur.rect_i()?;
                let damage_rect = cur.rect_i()?;
                let transform_to_root = cur.transform()?;
                let has_transparent_bg = cur.u8()? != 0;
                let _pad1 = cur.u8()?;
                let _pad2 = cur.u16()?;
                let quad_count = cur.u32()? as usize;
                let mut quads = Vec::with_capacity(quad_count.min(4096));

                for _ in 0..quad_count {
                    let material = cur.u8()?;
                    let flags = cur.u8()?;
                    let blend_mode = cur.u8()?;
                    let _pad = cur.u8()?;
                    let opacity = cur.f32()?;
                    let rect = cur.rect_i()?;
                    let visible_rect = cur.rect_i()?;
                    let raw_clip = cur.rect_i()?;
                    let clip_rect = if (flags & QUAD_FLAG_HAS_CLIP) != 0 {
                        Some(raw_clip)
                    } else {
                        None
                    };
                    let transform = cur.transform()?;

                    let payload = match material {
                        QUAD_SOLID => {
                            let argb = cur.u32()?;
                            let _ = cur.bytes(20)?;
                            QuadPayload::Solid { argb }
                        }
                        QUAD_TILE => {
                            let resource_id = cur.u32()?;
                            let tex_coord_rect = cur.rect_f()?;
                            let _ = cur.u32()?;
                            QuadPayload::Tile {
                                resource_id,
                                tex_coord_rect,
                            }
                        }
                        QUAD_TEXTURE => {
                            let resource_id = cur.u32()?;
                            let uv_rect = cur.rect_f()?;
                            let bg_argb = cur.u32()?;
                            QuadPayload::Texture {
                                resource_id,
                                uv_rect,
                                bg_argb,
                            }
                        }
                        QUAD_RENDER_PASS => {
                            let child_pass_id = cur.u64()?;
                            let _ = cur.bytes(16)?;
                            QuadPayload::RenderPass { child_pass_id }
                        }
                        other => {
                            return Err(io::Error::new(
                                io::ErrorKind::InvalidData,
                                format!("Unknown quad material code: {other}"),
                            ));
                        }
                    };

                    quads.push(DrawQuadMsg {
                        flags,
                        blend_mode,
                        opacity,
                        rect,
                        visible_rect,
                        clip_rect,
                        transform,
                        payload,
                    });
                }

                render_passes.push(RenderPassMsg {
                    pass_id,
                    output_rect,
                    damage_rect,
                    transform_to_root,
                    has_transparent_bg,
                    quads,
                });
            }

            VizMessage::SceneFrame(SceneFrameMsg {
                frame_seq,
                timestamp_us,
                viewport_width,
                viewport_height,
                device_scale_factor,
                page_scale_factor,
                root_scroll_x,
                root_scroll_y,
                root_bg_argb,
                content_rect,
                scroll_nodes,
                hit_regions,
                render_passes,
            })
        }
        MSG_RESOURCE_RELEASE => {
            let count = cur.u32()? as usize;
            let mut ids = Vec::with_capacity(count.min(4096));
            for _ in 0..count {
                ids.push(cur.u32()?);
            }
            VizMessage::ResourceRelease(ids)
        }
        other => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("Unknown SDVZ message type: {other}"),
            ));
        }
    };

    Ok(Some(msg))
}

fn parse_sdm1_meta(bytes: &[u8]) -> (Vec<ScrollNodeMeta>, Vec<HitRegionMeta>) {
    if bytes.len() < 8 || &bytes[0..4] != b"SDM1" {
        return (Vec::new(), Vec::new());
    }
    let mut cur = Cursor::new(&bytes[4..]);
    let Ok(sn_count) = cur.u16() else {
        return (Vec::new(), Vec::new());
    };
    let Ok(hr_count) = cur.u16() else {
        return (Vec::new(), Vec::new());
    };
    let mut scroll_nodes = Vec::with_capacity(sn_count as usize);
    for _ in 0..sn_count {
        let Ok(id) = cur.i32() else { break };
        let Ok(parent_id) = cur.i32() else { break };
        let Ok(x) = cur.f32() else { break };
        let Ok(y) = cur.f32() else { break };
        let Ok(width) = cur.f32() else { break };
        let Ok(height) = cur.f32() else { break };
        let Ok(scroll_x) = cur.f32() else { break };
        let Ok(scroll_y) = cur.f32() else { break };
        let Ok(max_scroll_x) = cur.f32() else { break };
        let Ok(max_scroll_y) = cur.f32() else { break };
        let Ok(content_width) = cur.f32() else { break };
        let Ok(content_height) = cur.f32() else { break };
        scroll_nodes.push(ScrollNodeMeta {
            id,
            parent_id,
            x,
            y,
            width,
            height,
            scroll_x,
            scroll_y,
            max_scroll_x,
            max_scroll_y,
            content_width,
            content_height,
        });
    }
    let mut hit_regions = Vec::with_capacity(hr_count as usize);
    for _ in 0..hr_count {
        let Ok(x) = cur.f32() else { break };
        let Ok(y) = cur.f32() else { break };
        let Ok(width) = cur.f32() else { break };
        let Ok(height) = cur.f32() else { break };
        let Ok(scroll_node_id) = cur.i32() else { break };
        let Ok(flags) = cur.u32() else { break };
        hit_regions.push(HitRegionMeta {
            x,
            y,
            width,
            height,
            scroll_node_id,
            pass_through: (flags & HIT_FLAG_PASS_THROUGH) != 0,
        });
    }
    (scroll_nodes, hit_regions)
}

struct Cursor<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Cursor<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0 }
    }

    fn bytes(&mut self, n: usize) -> io::Result<&'a [u8]> {
        if self.pos + n > self.data.len() {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "Truncated SDVZ payload",
            ));
        }
        let slice = &self.data[self.pos..self.pos + n];
        self.pos += n;
        Ok(slice)
    }

    fn u8(&mut self) -> io::Result<u8> {
        Ok(self.bytes(1)?[0])
    }

    fn u16(&mut self) -> io::Result<u16> {
        let b = self.bytes(2)?;
        Ok(u16::from_le_bytes([b[0], b[1]]))
    }

    fn u32(&mut self) -> io::Result<u32> {
        let b = self.bytes(4)?;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    fn i32(&mut self) -> io::Result<i32> {
        Ok(self.u32()? as i32)
    }

    fn u64(&mut self) -> io::Result<u64> {
        let b = self.bytes(8)?;
        Ok(u64::from_le_bytes([
            b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
        ]))
    }

    fn f32(&mut self) -> io::Result<f32> {
        Ok(f32::from_bits(self.u32()?))
    }

    fn rect_i(&mut self) -> io::Result<RectI> {
        Ok(RectI {
            x: self.i32()?,
            y: self.i32()?,
            w: self.i32()?,
            h: self.i32()?,
        })
    }

    fn rect_f(&mut self) -> io::Result<RectF> {
        Ok(RectF {
            x: self.f32()?,
            y: self.f32()?,
            w: self.f32()?,
            h: self.f32()?,
        })
    }

    fn transform(&mut self) -> io::Result<[f32; 16]> {
        let mut out = [0.0f32; 16];
        for slot in &mut out {
            *slot = self.f32()?;
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor as IoCursor;

    fn frame(ver: u8, msg_type: u8, payload: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(12 + payload.len());
        out.extend_from_slice(MAGIC);
        out.push(ver);
        out.push(msg_type);
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        out.extend_from_slice(payload);
        out
    }

    #[test]
    fn parses_hello_release_and_sdm1_meta() {
        let mut buf = Vec::new();
        let mut hello = Vec::new();
        hello.extend_from_slice(&4242u32.to_le_bytes());
        hello.push(1);
        hello.extend_from_slice(&[0, 0, 0]);
        buf.extend_from_slice(&frame(PROTOCOL_VERSION_V2, MSG_HELLO, &hello));

        let mut sdm = Vec::new();
        sdm.extend_from_slice(b"SDM1");
        sdm.extend_from_slice(&1u16.to_le_bytes());
        sdm.extend_from_slice(&1u16.to_le_bytes());
        sdm.extend_from_slice(&0i32.to_le_bytes());
        sdm.extend_from_slice(&(-1i32).to_le_bytes());
        for f in [0.0f32, 0.0, 390.0, 720.0, 0.0, 120.0, 0.0, 1800.0, 390.0, 2520.0] {
            sdm.extend_from_slice(&f.to_bits().to_le_bytes());
        }
        for f in [16.0f32, 100.0, 300.0, 200.0] {
            sdm.extend_from_slice(&f.to_bits().to_le_bytes());
        }
        sdm.extend_from_slice(&0i32.to_le_bytes());
        sdm.extend_from_slice(&HIT_FLAG_PASS_THROUGH.to_le_bytes());

        let (sns, hrs) = parse_sdm1_meta(&sdm);
        assert_eq!(sns.len(), 1);
        assert_eq!(sns[0].max_scroll_y, 1800.0);
        assert_eq!(hrs.len(), 1);
        assert!(hrs[0].pass_through);

        let mut reader = IoCursor::new(buf);
        match read_message(&mut reader).unwrap().unwrap() {
            VizMessage::Hello(h) => {
                assert_eq!(h.pid, 4242);
                assert_eq!(h.renderer_kind, 1);
            }
            _ => panic!("expected Hello"),
        }
    }
}
