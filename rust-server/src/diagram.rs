use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use crate::models::AppError;

static DIAGRAM_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, Deserialize)]
pub struct DiagramNode {
    #[serde(default)]
    pub id: Option<String>,
    pub label: String,
    #[serde(default)]
    pub shape: Option<String>,
    #[serde(default)]
    pub color: Option<String>,
    #[serde(default)]
    pub stroke_color: Option<String>,
    #[serde(default)]
    pub background_color: Option<String>,
    #[serde(default)]
    pub width: Option<f64>,
    #[serde(default)]
    pub height: Option<f64>,
    #[serde(default)]
    pub x: Option<f64>,
    #[serde(default)]
    pub y: Option<f64>,
    #[serde(default)]
    pub font_size: Option<f64>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct DiagramEdge {
    pub from: String,
    pub to: String,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub style: Option<String>,
    #[serde(default)]
    pub arrow: Option<String>,
    #[serde(default)]
    pub color: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct DrawDiagramReq {
    #[serde(default)]
    pub title: Option<String>,
    pub nodes: Vec<DiagramNode>,
    #[serde(default)]
    pub edges: Vec<DiagramEdge>,
    #[serde(default)]
    pub direction: Option<String>,
    #[serde(default)]
    pub mode: Option<String>,
    #[serde(default = "default_true")]
    pub sync_code: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Deserialize)]
pub struct AddShapeReq {
    #[serde(default)]
    pub id: Option<String>,
    #[serde(rename = "type", default)]
    pub shape_type: Option<String>,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub x: Option<f64>,
    #[serde(default)]
    pub y: Option<f64>,
    #[serde(default)]
    pub width: Option<f64>,
    #[serde(default)]
    pub height: Option<f64>,
    #[serde(default)]
    pub color: Option<String>,
    #[serde(default)]
    pub stroke_color: Option<String>,
    #[serde(default)]
    pub background_color: Option<String>,
    #[serde(default)]
    pub font_size: Option<f64>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ConnectShapesReq {
    pub from_id: String,
    pub to_id: String,
    #[serde(default)]
    pub id: Option<String>,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub style: Option<String>,
    #[serde(default)]
    pub arrow: Option<String>,
    #[serde(default)]
    pub color: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct BuiltDiagram {
    pub elements: Vec<Value>,
    pub node_ids: HashMap<String, String>,
    pub edge_ids: Vec<String>,
    pub mermaid: Option<String>,
    pub plantuml: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct AddedShapeResult {
    pub shape_id: String,
    pub text_id: Option<String>,
    pub elements: Vec<Value>,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Serialize)]
pub struct ConnectedShapesResult {
    pub arrow_id: String,
    pub label_id: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct OverlapWarning {
    pub a: String,
    pub b: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct SvgExportResult {
    pub svg: String,
    pub width: f64,
    pub height: f64,
    pub active_element_count: usize,
    pub overlaps: Vec<OverlapWarning>,
}

#[derive(Debug, Clone, Copy)]
struct Rect {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
}

impl Rect {
    fn cx(self) -> f64 {
        self.x + self.w * 0.5
    }
    fn cy(self) -> f64 {
        self.y + self.h * 0.5
    }
    fn right(self) -> f64 {
        self.x + self.w
    }
    fn bottom(self) -> f64 {
        self.y + self.h
    }
}

fn next_seed(now_ms: u64) -> u64 {
    let seq = DIAGRAM_SEQ.fetch_add(1, Ordering::Relaxed);
    (now_ms ^ seq.wrapping_mul(2654435761)) & 0x7fff_ffff
}

fn resolve_colors(
    color: Option<&str>,
    stroke_override: Option<&str>,
    bg_override: Option<&str>,
) -> (String, String) {
    let normalized_color = color.map(str::trim).map(str::to_ascii_lowercase);
    let (default_stroke, default_bg) = match normalized_color.as_deref() {
        Some("blue") => ("#1971c2", "#e7f5ff"),
        Some("green") => ("#2f9e44", "#ebfbee"),
        Some("orange") => ("#e67700", "#fff4e6"),
        Some("purple") | Some("violet") => ("#7950f2", "#f3f0ff"),
        Some("red") => ("#e03131", "#fff5f5"),
        Some("yellow") | Some("amber") => ("#f08c00", "#fff9db"),
        Some("teal") | Some("cyan") => ("#0c8599", "#e3fafc"),
        Some("pink") => ("#c2255c", "#fff0f6"),
        Some("gray") | Some("grey") => ("#495057", "#f1f3f5"),
        Some("dark") | Some("black") => ("#1e1e1e", "transparent"),
        Some(hex) if hex.starts_with('#') => (hex, "transparent"),
        _ => ("#1971c2", "#e7f5ff"),
    };

    let stroke = stroke_override
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(default_stroke)
        .to_string();
    let bg = bg_override
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(default_bg)
        .to_string();
    (stroke, bg)
}

fn resolve_edge_color(color: Option<&str>) -> String {
    match color
        .map(str::trim)
        .map(str::to_ascii_lowercase)
        .as_deref()
    {
        Some("blue") => "#1971c2".to_string(),
        Some("green") => "#2f9e44".to_string(),
        Some("orange") => "#e67700".to_string(),
        Some("purple") | Some("violet") => "#7950f2".to_string(),
        Some("red") => "#e03131".to_string(),
        Some("yellow") | Some("amber") => "#f08c00".to_string(),
        Some("teal") | Some("cyan") => "#0c8599".to_string(),
        Some("gray") | Some("grey") => "#495057".to_string(),
        Some("black") | Some("dark") => "#1e1e1e".to_string(),
        Some(raw) if raw.starts_with('#') => raw.to_string(),
        _ => "#495057".to_string(),
    }
}

fn normalize_shape_type(raw: Option<&str>) -> Result<&'static str, AppError> {
    match raw
        .map(str::trim)
        .map(str::to_ascii_lowercase)
        .as_deref()
        .unwrap_or("rectangle")
    {
        "rectangle" | "rect" | "box" => Ok("rectangle"),
        "ellipse" | "circle" | "oval" => Ok("ellipse"),
        "diamond" | "decision" => Ok("diamond"),
        "text" => Ok("text"),
        "frame" => Ok("frame"),
        other => Err(AppError::BadRequest(format!(
            "Unsupported shape type '{other}'. Expected rectangle, ellipse, diamond, text, or frame"
        ))),
    }
}

fn measure_text(label: &str, font_size: f64) -> (f64, f64) {
    let lines: Vec<&str> = if label.is_empty() {
        vec![""]
    } else {
        label.lines().collect()
    };
    let max_chars = lines
        .iter()
        .map(|l| l.chars().count())
        .max()
        .unwrap_or(1)
        .max(1) as f64;
    let w = (max_chars * font_size * 0.60).max(24.0);
    let h = (lines.len() as f64 * font_size * 1.25).max(font_size * 1.25);
    (w, h)
}

fn auto_size_shape(shape: &str, label: &str, font_size: f64) -> (f64, f64) {
    let (tw, th) = measure_text(label, font_size);
    match shape {
        "text" => (tw + 8.0, th + 4.0),
        "diamond" => ((tw * 1.45 + 56.0).max(150.0), (th * 1.55 + 56.0).max(110.0)),
        "ellipse" => ((tw * 1.22 + 52.0).max(150.0), (th + 46.0).max(80.0)),
        "frame" => ((tw + 80.0).max(320.0), (th + 120.0).max(220.0)),
        _ => ((tw + 48.0).max(168.0), (th + 36.0).max(76.0)),
    }
}

fn existing_bounds(elements: &[Value]) -> Option<Rect> {
    let mut min_x = f64::INFINITY;
    let mut min_y = f64::INFINITY;
    let mut max_x = f64::NEG_INFINITY;
    let mut max_y = f64::NEG_INFINITY;
    let mut found = false;

    for el in elements {
        if el
            .get("isDeleted")
            .and_then(|v| v.as_bool())
            .unwrap_or(false)
        {
            continue;
        }
        let Some(x) = el.get("x").and_then(|v| v.as_f64()) else {
            continue;
        };
        let Some(y) = el.get("y").and_then(|v| v.as_f64()) else {
            continue;
        };
        let (x1, y1, x2, y2) = element_bbox(el, x, y);
        min_x = min_x.min(x1);
        min_y = min_y.min(y1);
        max_x = max_x.max(x2);
        max_y = max_y.max(y2);
        found = true;
    }

    if found {
        Some(Rect {
            x: min_x,
            y: min_y,
            w: (max_x - min_x).max(1.0),
            h: (max_y - min_y).max(1.0),
        })
    } else {
        None
    }
}

fn element_bbox(el: &Value, x: f64, y: f64) -> (f64, f64, f64, f64) {
    if let Some(points) = el.get("points").and_then(|v| v.as_array()) {
        if !points.is_empty() {
            let mut min_x = f64::INFINITY;
            let mut min_y = f64::INFINITY;
            let mut max_x = f64::NEG_INFINITY;
            let mut max_y = f64::NEG_INFINITY;
            for pt in points {
                if let Some(pair) = pt.as_array() {
                    if pair.len() >= 2 {
                        let px = x + pair[0].as_f64().unwrap_or(0.0);
                        let py = y + pair[1].as_f64().unwrap_or(0.0);
                        min_x = min_x.min(px);
                        min_y = min_y.min(py);
                        max_x = max_x.max(px);
                        max_y = max_y.max(py);
                    }
                }
            }
            if min_x.is_finite() {
                return (min_x, min_y, max_x, max_y);
            }
        }
    }
    let w = el.get("width").and_then(|v| v.as_f64()).unwrap_or(0.0).abs();
    let h = el.get("height").and_then(|v| v.as_f64()).unwrap_or(0.0).abs();
    (x, y, x + w, y + h)
}

fn make_shape_json(
    id: &str,
    shape: &str,
    rect: Rect,
    stroke: &str,
    bg: &str,
    bound_elements: Vec<Value>,
    now_ms: u64,
) -> Value {
    let seed = next_seed(now_ms);
    let roundness = match shape {
        "rectangle" => json!({ "type": 3 }),
        "diamond" => json!({ "type": 2 }),
        _ => Value::Null,
    };
    json!({
        "id": id,
        "type": shape,
        "x": rect.x,
        "y": rect.y,
        "width": rect.w,
        "height": rect.h,
        "angle": 0,
        "strokeColor": stroke,
        "backgroundColor": bg,
        "fillStyle": "solid",
        "strokeWidth": 2,
        "strokeStyle": "solid",
        "roughness": 1,
        "opacity": 100,
        "groupIds": [],
        "frameId": Value::Null,
        "roundness": roundness,
        "seed": seed,
        "version": 1,
        "versionNonce": seed.wrapping_add(17) & 0x7fff_ffff,
        "isDeleted": false,
        "boundElements": bound_elements,
        "updated": now_ms,
        "link": Value::Null,
        "locked": false
    })
}

fn make_text_json(
    id: &str,
    text: &str,
    rect: Rect,
    stroke: &str,
    font_size: f64,
    container_id: Option<&str>,
    centered: bool,
    now_ms: u64,
) -> Value {
    let seed = next_seed(now_ms);
    json!({
        "id": id,
        "type": "text",
        "x": rect.x,
        "y": rect.y,
        "width": rect.w,
        "height": rect.h,
        "angle": 0,
        "strokeColor": stroke,
        "backgroundColor": "transparent",
        "fillStyle": "solid",
        "strokeWidth": 2,
        "strokeStyle": "solid",
        "roughness": 1,
        "opacity": 100,
        "groupIds": [],
        "frameId": Value::Null,
        "roundness": Value::Null,
        "seed": seed,
        "version": 1,
        "versionNonce": seed.wrapping_add(19) & 0x7fff_ffff,
        "isDeleted": false,
        "boundElements": Value::Null,
        "updated": now_ms,
        "link": Value::Null,
        "locked": false,
        "text": text,
        "fontSize": font_size,
        "fontFamily": 5,
        "textAlign": if centered { "center" } else { "left" },
        "verticalAlign": if centered { "middle" } else { "top" },
        "containerId": container_id,
        "originalText": text,
        "autoResize": true,
        "lineHeight": 1.25
    })
}

fn anchor_point(rect: Rect, shape: &str, target_cx: f64, target_cy: f64) -> (f64, f64) {
    let dx = target_cx - rect.cx();
    let dy = target_cy - rect.cy();
    if dx.abs() < 1e-6 && dy.abs() < 1e-6 {
        return (rect.right(), rect.cy());
    }
    let rx = (rect.w * 0.5).max(1.0);
    let ry = (rect.h * 0.5).max(1.0);

    let (ux, uy) = match shape {
        "ellipse" => {
            let norm = ((dx / rx).powi(2) + (dy / ry).powi(2)).sqrt().max(1e-6);
            (dx / norm, dy / norm)
        }
        "diamond" => {
            let norm = (dx.abs() / rx + dy.abs() / ry).max(1e-6);
            (dx / norm, dy / norm)
        }
        _ => {
            let scale = (dx.abs() / rx).max(dy.abs() / ry).max(1e-6);
            (dx / scale, dy / scale)
        }
    };

    // Add a small 6px visual gap outside the shape border.
    let len = (ux * ux + uy * uy).sqrt().max(1e-6);
    let gap = 6.0;
    (rect.cx() + ux + (ux / len) * gap, rect.cy() + uy + (uy / len) * gap)
}

fn make_arrow_and_label(
    arrow_id: &str,
    from_id: &str,
    from_rect: Rect,
    from_shape: &str,
    to_id: &str,
    to_rect: Rect,
    to_shape: &str,
    label: Option<&str>,
    style: Option<&str>,
    arrow_kind: Option<&str>,
    color: Option<&str>,
    now_ms: u64,
) -> (Value, Option<Value>) {
    let (sx, sy) = anchor_point(from_rect, from_shape, to_rect.cx(), to_rect.cy());
    let (ex, ey) = anchor_point(to_rect, to_shape, from_rect.cx(), from_rect.cy());
    let dx = ex - sx;
    let dy = ey - sy;

    let stroke = resolve_edge_color(color);
    let stroke_style = match style.map(str::trim).map(str::to_ascii_lowercase).as_deref() {
        Some("dashed") => "dashed",
        Some("dotted") => "dotted",
        _ => "solid",
    };
    let (start_head, end_head) = match arrow_kind
        .map(str::trim)
        .map(str::to_ascii_lowercase)
        .as_deref()
    {
        Some("double") | Some("both") => (json!("arrow"), json!("arrow")),
        Some("none") => (Value::Null, Value::Null),
        _ => (Value::Null, json!("arrow")),
    };

    let clean_label = label.map(str::trim).filter(|s| !s.is_empty());
    let mut arrow_bounds = Vec::new();
    let label_el = clean_label.map(|txt| {
        let lbl_id = format!("{arrow_id}-label");
        arrow_bounds.push(json!({ "id": lbl_id, "type": "text" }));
        let font_size = 14.0;
        let (lw, lh) = measure_text(txt, font_size);
        let mx = sx + dx * 0.5 - lw * 0.5;
        let my = sy + dy * 0.5 - lh * 0.5;
        make_text_json(
            &lbl_id,
            txt,
            Rect {
                x: mx,
                y: my,
                w: lw,
                h: lh,
            },
            &stroke,
            font_size,
            Some(arrow_id),
            true,
            now_ms,
        )
    });

    let seed = next_seed(now_ms);
    let arrow_el = json!({
        "id": arrow_id,
        "type": "arrow",
        "x": sx,
        "y": sy,
        "width": dx.abs().max(1.0),
        "height": dy.abs(),
        "angle": 0,
        "strokeColor": stroke,
        "backgroundColor": "transparent",
        "fillStyle": "solid",
        "strokeWidth": 2,
        "strokeStyle": stroke_style,
        "roughness": 1,
        "opacity": 100,
        "groupIds": [],
        "frameId": Value::Null,
        "roundness": { "type": 2 },
        "seed": seed,
        "version": 1,
        "versionNonce": seed.wrapping_add(23) & 0x7fff_ffff,
        "isDeleted": false,
        "boundElements": arrow_bounds,
        "updated": now_ms,
        "link": Value::Null,
        "locked": false,
        "points": [[0.0, 0.0], [dx, dy]],
        "lastCommittedPoint": Value::Null,
        "startBinding": {
            "elementId": from_id,
            "focus": 0,
            "gap": 6,
            "fixedPoint": Value::Null
        },
        "endBinding": {
            "elementId": to_id,
            "focus": 0,
            "gap": 6,
            "fixedPoint": Value::Null
        },
        "startArrowhead": start_head,
        "endArrowhead": end_head,
        "elbowed": false
    });

    (arrow_el, label_el)
}

/// Builds a complete, cleanly laid-out native Excalidraw diagram from high-level nodes & edges.
pub fn build_diagram(
    req: DrawDiagramReq,
    existing_elements: &[Value],
    now_ms: u64,
) -> Result<BuiltDiagram, AppError> {
    if req.nodes.is_empty() {
        return Err(AppError::BadRequest(
            "`nodes` must contain at least one node".to_string(),
        ));
    }

    let is_tb = matches!(
        req.direction
            .as_deref()
            .map(str::trim)
            .map(str::to_ascii_uppercase)
            .as_deref(),
        Some("TB") | Some("TD")
    );
    let append_mode = matches!(
        req.mode
            .as_deref()
            .map(str::trim)
            .map(str::to_ascii_lowercase)
            .as_deref(),
        Some("append")
    );

    struct ResolvedNode {
        key: String,
        shape_id: String,
        text_id: String,
        label: String,
        shape: &'static str,
        stroke: String,
        bg: String,
        font_size: f64,
        w: f64,
        h: f64,
        explicit_x: Option<f64>,
        explicit_y: Option<f64>,
    }

    let mut seen_keys = HashSet::new();
    let mut nodes: Vec<ResolvedNode> = Vec::with_capacity(req.nodes.len());
    let mut key_to_idx: HashMap<String, usize> = HashMap::new();
    let mut node_ids: HashMap<String, String> = HashMap::new();

    for (idx, raw) in req.nodes.iter().enumerate() {
        let shape = normalize_shape_type(raw.shape.as_deref())?;
        if shape == "text" || shape == "frame" {
            return Err(AppError::BadRequest(format!(
                "Node shape '{shape}' is not supported in draw_diagram; use rectangle, ellipse, or diamond (or use add_shape for text/frame)"
            )));
        }
        let key = raw
            .id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!("node-{}", idx + 1));
        if !seen_keys.insert(key.clone()) {
            return Err(AppError::BadRequest(format!(
                "Duplicate node id '{key}'"
            )));
        }
        let shape_id = if append_mode {
            let seq = DIAGRAM_SEQ.fetch_add(1, Ordering::Relaxed);
            format!("{key}-{seq}")
        } else {
            key.clone()
        };
        let text_id = format!("{shape_id}-text");
        let font_size = raw.font_size.unwrap_or(16.0).clamp(10.0, 48.0);
        let (auto_w, auto_h) = auto_size_shape(shape, &raw.label, font_size);
        let w = raw.width.unwrap_or(auto_w).max(60.0);
        let h = raw.height.unwrap_or(auto_h).max(40.0);
        let (stroke, bg) = resolve_colors(
            raw.color.as_deref(),
            raw.stroke_color.as_deref(),
            raw.background_color.as_deref(),
        );

        key_to_idx.insert(key.clone(), idx);
        node_ids.insert(key.clone(), shape_id.clone());
        nodes.push(ResolvedNode {
            key,
            shape_id,
            text_id,
            label: raw.label.clone(),
            shape,
            stroke,
            bg,
            font_size,
            w,
            h,
            explicit_x: raw.x,
            explicit_y: raw.y,
        });
    }

    // Validate edges and collect adjacency.
    let mut adj: Vec<Vec<usize>> = vec![Vec::new(); nodes.len()];
    let mut preds: Vec<Vec<usize>> = vec![Vec::new(); nodes.len()];
    for edge in &req.edges {
        let &u = key_to_idx.get(edge.from.trim()).ok_or_else(|| {
            AppError::BadRequest(format!("Edge references unknown `from` node '{}'", edge.from))
        })?;
        let &v = key_to_idx.get(edge.to.trim()).ok_or_else(|| {
            AppError::BadRequest(format!("Edge references unknown `to` node '{}'", edge.to))
        })?;
        if u != v {
            adj[u].push(v);
            preds[v].push(u);
        }
    }

    // Layered rank assignment (longest path capped at nodes.len() - 1 to handle cycles safely).
    let mut rank = vec![0usize; nodes.len()];
    let max_rank_cap = nodes.len().saturating_sub(1);
    for _ in 0..nodes.len() {
        let mut changed = false;
        for u in 0..nodes.len() {
            for &v in &adj[u] {
                let candidate = (rank[u] + 1).min(max_rank_cap);
                if candidate > rank[v] {
                    rank[v] = candidate;
                    changed = true;
                }
            }
        }
        if !changed {
            break;
        }
    }

    let max_rank = rank.iter().copied().max().unwrap_or(0);
    let mut layers: Vec<Vec<usize>> = vec![Vec::new(); max_rank + 1];
    for (idx, &r) in rank.iter().enumerate() {
        layers[r].push(idx);
    }

    // One barycenter sweep to reduce edge crossings within each rank.
    let mut pos_in_layer = vec![0usize; nodes.len()];
    for layer in &layers {
        for (pos, &idx) in layer.iter().enumerate() {
            pos_in_layer[idx] = pos;
        }
    }
    for r in 1..=max_rank {
        let mut keyed: Vec<(f64, usize)> = layers[r]
            .iter()
            .map(|&idx| {
                let prevs: Vec<f64> = preds[idx]
                    .iter()
                    .filter(|&&p| rank[p] < r)
                    .map(|&p| pos_in_layer[p] as f64)
                    .collect();
                let score = if prevs.is_empty() {
                    pos_in_layer[idx] as f64
                } else {
                    prevs.iter().sum::<f64>() / prevs.len() as f64
                };
                (score, idx)
            })
            .collect();
        keyed.sort_by(|a, b| a.0.total_cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
        layers[r] = keyed.into_iter().map(|(_, idx)| idx).collect();
        for (pos, &idx) in layers[r].iter().enumerate() {
            pos_in_layer[idx] = pos;
        }
    }

    // Compute clean coordinates along primary (rank) and secondary (cross) axes.
    let rank_gap = 110.0;
    let node_gap = 64.0;
    let mut layer_primary_extent = vec![0.0f64; max_rank + 1];
    let mut layer_cross_total = vec![0.0f64; max_rank + 1];
    for (r, layer) in layers.iter().enumerate() {
        let mut max_p = 0.0f64;
        let mut sum_c = 0.0f64;
        for (i, &idx) in layer.iter().enumerate() {
            let (p_dim, c_dim) = if is_tb {
                (nodes[idx].h, nodes[idx].w)
            } else {
                (nodes[idx].w, nodes[idx].h)
            };
            max_p = max_p.max(p_dim);
            sum_c += c_dim;
            if i > 0 {
                sum_c += node_gap;
            }
        }
        layer_primary_extent[r] = max_p;
        layer_cross_total[r] = sum_c;
    }

    let max_cross = layer_cross_total
        .iter()
        .copied()
        .fold(0.0f64, f64::max);

    let (origin_x, origin_y) = if append_mode {
        if let Some(bounds) = existing_bounds(existing_elements) {
            (bounds.x, bounds.bottom() + 96.0)
        } else {
            (60.0, 80.0)
        }
    } else {
        (60.0, 80.0)
    };
    let title_offset_y = if req.title.as_deref().map(str::trim).is_some_and(|s| !s.is_empty()) {
        56.0
    } else {
        0.0
    };

    let mut rects = vec![
        Rect {
            x: 0.0,
            y: 0.0,
            w: 0.0,
            h: 0.0,
        };
        nodes.len()
    ];

    let mut primary_cursor = 0.0;
    for (r, layer) in layers.iter().enumerate() {
        let mut cross_cursor = (max_cross - layer_cross_total[r]) * 0.5;
        for &idx in layer {
            let n = &nodes[idx];
            let (auto_x, auto_y) = if is_tb {
                (
                    origin_x + cross_cursor,
                    origin_y + title_offset_y + primary_cursor + (layer_primary_extent[r] - n.h) * 0.5,
                )
            } else {
                (
                    origin_x + primary_cursor + (layer_primary_extent[r] - n.w) * 0.5,
                    origin_y + title_offset_y + cross_cursor,
                )
            };
            rects[idx] = Rect {
                x: n.explicit_x.unwrap_or(auto_x),
                y: n.explicit_y.unwrap_or(auto_y),
                w: n.w,
                h: n.h,
            };
            cross_cursor += if is_tb { n.w } else { n.h } + node_gap;
        }
        primary_cursor += layer_primary_extent[r] + rank_gap;
    }

    // Track per-node boundElements so arrows are cleanly bound to shapes.
    let mut node_bindings: Vec<Vec<Value>> = nodes
        .iter()
        .map(|n| vec![json!({ "id": n.text_id, "type": "text" })])
        .collect();

    let mut edge_elements: Vec<Value> = Vec::new();
    let mut edge_ids: Vec<String> = Vec::new();

    for (e_idx, edge) in req.edges.iter().enumerate() {
        let u = key_to_idx[edge.from.trim()];
        let v = key_to_idx[edge.to.trim()];
        let seq = DIAGRAM_SEQ.fetch_add(1, Ordering::Relaxed);
        let arrow_id = format!("edge-{}-{seq}", e_idx + 1);
        node_bindings[u].push(json!({ "id": arrow_id, "type": "arrow" }));
        if u != v {
            node_bindings[v].push(json!({ "id": arrow_id, "type": "arrow" }));
        }

        let (arrow_el, label_el) = make_arrow_and_label(
            &arrow_id,
            &nodes[u].shape_id,
            rects[u],
            nodes[u].shape,
            &nodes[v].shape_id,
            rects[v],
            nodes[v].shape,
            edge.label.as_deref(),
            edge.style.as_deref(),
            edge.arrow.as_deref(),
            edge.color.as_deref(),
            now_ms,
        );
        edge_ids.push(arrow_id);
        edge_elements.push(arrow_el);
        if let Some(lbl) = label_el {
            edge_elements.push(lbl);
        }
    }

    let mut elements = if append_mode {
        existing_elements.to_vec()
    } else {
        Vec::new()
    };

    if let Some(title) = req.title.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        let (tw, th) = measure_text(title, 24.0);
        let seq = DIAGRAM_SEQ.fetch_add(1, Ordering::Relaxed);
        elements.push(make_text_json(
            &format!("diagram-title-{seq}"),
            title,
            Rect {
                x: origin_x,
                y: origin_y,
                w: tw + 8.0,
                h: th + 4.0,
            },
            "#1e1e1e",
            24.0,
            None,
            false,
            now_ms,
        ));
    }

    for (idx, n) in nodes.iter().enumerate() {
        let rect = rects[idx];
        elements.push(make_shape_json(
            &n.shape_id,
            n.shape,
            rect,
            &n.stroke,
            &n.bg,
            std::mem::take(&mut node_bindings[idx]),
            now_ms,
        ));
        let (tw, th) = measure_text(&n.label, n.font_size);
        let text_w = tw.min((rect.w - 20.0).max(24.0));
        let text_h = th.min((rect.h - 16.0).max(20.0));
        let text_rect = Rect {
            x: rect.cx() - text_w * 0.5,
            y: rect.cy() - text_h * 0.5,
            w: text_w,
            h: text_h,
        };
        elements.push(make_text_json(
            &n.text_id,
            &n.label,
            text_rect,
            &n.stroke,
            n.font_size,
            Some(&n.shape_id),
            true,
            now_ms,
        ));
    }

    elements.extend(edge_elements);

    let (mermaid, plantuml) = if req.sync_code && !append_mode {
        (
            Some(generate_mermaid(
                is_tb,
                &nodes
                    .iter()
                    .map(|n| (n.key.as_str(), n.label.as_str(), n.shape))
                    .collect::<Vec<_>>(),
                &req.edges,
            )),
            Some(generate_plantuml(
                is_tb,
                &nodes
                    .iter()
                    .map(|n| (n.key.as_str(), n.label.as_str(), n.shape))
                    .collect::<Vec<_>>(),
                &req.edges,
            )),
        )
    } else {
        (None, None)
    };

    Ok(BuiltDiagram {
        elements,
        node_ids,
        edge_ids,
        mermaid,
        plantuml,
    })
}

fn sanitize_code_id(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        if ch.is_ascii_alphanumeric() || ch == '_' {
            out.push(ch);
        } else {
            out.push('_');
        }
    }
    if out.is_empty() || out.chars().next().is_some_and(|c| c.is_ascii_digit()) {
        format!("n_{out}")
    } else {
        out
    }
}

fn generate_mermaid(
    is_tb: bool,
    nodes: &[(&str, &str, &str)],
    edges: &[DiagramEdge],
) -> String {
    let mut out = String::new();
    out.push_str(if is_tb { "flowchart TB\n" } else { "flowchart LR\n" });
    for &(id, label, shape) in nodes {
        let cid = sanitize_code_id(id);
        let escaped = label.replace('"', "'").replace('\n', "<br/>");
        match shape {
            "diamond" => out.push_str(&format!("  {cid}{{\"{escaped}\"}}\n")),
            "ellipse" => out.push_str(&format!("  {cid}([\"{escaped}\"])\n")),
            _ => out.push_str(&format!("  {cid}[\"{escaped}\"]\n")),
        }
    }
    for edge in edges {
        let u = sanitize_code_id(edge.from.trim());
        let v = sanitize_code_id(edge.to.trim());
        let dashed = matches!(edge.style.as_deref(), Some("dashed") | Some("dotted"));
        let arrow = match (dashed, edge.arrow.as_deref()) {
            (true, Some("double") | Some("both")) => "<-.->",
            (true, Some("none")) => "-.-",
            (true, _) => "-.->",
            (false, Some("double") | Some("both")) => "<-->",
            (false, Some("none")) => "---",
            (false, _) => "-->",
        };
        if let Some(lbl) = edge.label.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            let clean = lbl.replace('|', "/").replace('\n', " ");
            out.push_str(&format!("  {u} {arrow}|{clean}| {v}\n"));
        } else {
            out.push_str(&format!("  {u} {arrow} {v}\n"));
        }
    }
    out
}

fn generate_plantuml(
    is_tb: bool,
    nodes: &[(&str, &str, &str)],
    edges: &[DiagramEdge],
) -> String {
    let mut out = String::from("@startuml\n");
    if !is_tb {
        out.push_str("left to right direction\n");
    }
    for &(id, label, shape) in nodes {
        let cid = sanitize_code_id(id);
        let escaped = label.replace('"', "'").replace('\n', "\\n");
        let kw = match shape {
            "ellipse" => "usecase",
            "diamond" => "hexagon",
            _ => "rectangle",
        };
        out.push_str(&format!("{kw} \"{escaped}\" as {cid}\n"));
    }
    for edge in edges {
        let u = sanitize_code_id(edge.from.trim());
        let v = sanitize_code_id(edge.to.trim());
        let dashed = matches!(edge.style.as_deref(), Some("dashed") | Some("dotted"));
        let arrow = match (dashed, edge.arrow.as_deref()) {
            (true, Some("double") | Some("both")) => "<..>",
            (true, Some("none")) => "..",
            (true, _) => "..>",
            (false, Some("double") | Some("both")) => "<-->",
            (false, Some("none")) => "--",
            (false, _) => "-->",
        };
        if let Some(lbl) = edge.label.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            let clean = lbl.replace('\n', " ");
            out.push_str(&format!("{u} {arrow} {v} : {clean}\n"));
        } else {
            out.push_str(&format!("{u} {arrow} {v}\n"));
        }
    }
    out.push_str("@enduml\n");
    out
}

/// Builds a single labeled shape (or standalone text/frame) with automatic non-overlapping placement.
pub fn build_labeled_shape(
    req: AddShapeReq,
    existing_elements: &[Value],
    now_ms: u64,
) -> Result<AddedShapeResult, AppError> {
    let shape = normalize_shape_type(req.shape_type.as_deref())?;
    let label = req.label.as_deref().unwrap_or("").trim().to_string();
    let font_size = req.font_size.unwrap_or(16.0).clamp(10.0, 64.0);
    let (auto_w, auto_h) = auto_size_shape(shape, &label, font_size);
    let w = req.width.unwrap_or(auto_w).max(24.0);
    let h = req.height.unwrap_or(auto_h).max(24.0);

    let (default_x, default_y) = if let Some(b) = existing_bounds(existing_elements) {
        (b.right() + 64.0, b.y)
    } else {
        (80.0, 80.0)
    };
    let x = req.x.unwrap_or(default_x);
    let y = req.y.unwrap_or(default_y);
    let rect = Rect { x, y, w, h };

    let seq = DIAGRAM_SEQ.fetch_add(1, Ordering::Relaxed);
    let shape_id = req
        .id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| format!("shape-{shape}-{seq}"));

    let (stroke, bg) = resolve_colors(
        req.color.as_deref(),
        req.stroke_color.as_deref(),
        req.background_color.as_deref(),
    );

    if shape == "text" {
        if label.is_empty() {
            return Err(AppError::BadRequest(
                "`label` is required when `type` is `text`".to_string(),
            ));
        }
        let text_el = make_text_json(&shape_id, &label, rect, &stroke, font_size, None, false, now_ms);
        return Ok(AddedShapeResult {
            shape_id,
            text_id: None,
            elements: vec![text_el],
            x,
            y,
            width: w,
            height: h,
        });
    }

    let mut elements = Vec::new();
    let mut bindings = Vec::new();
    let mut text_id = None;

    if shape == "frame" {
        let seed = next_seed(now_ms);
        let frame_name = if label.is_empty() {
            Value::Null
        } else {
            json!(label)
        };
        elements.push(json!({
            "id": shape_id,
            "type": "frame",
            "name": frame_name,
            "x": rect.x,
            "y": rect.y,
            "width": rect.w,
            "height": rect.h,
            "angle": 0,
            "strokeColor": stroke,
            "backgroundColor": "transparent",
            "fillStyle": "solid",
            "strokeWidth": 2,
            "strokeStyle": "solid",
            "roughness": 0,
            "opacity": 100,
            "groupIds": [],
            "frameId": Value::Null,
            "roundness": Value::Null,
            "seed": seed,
            "version": 1,
            "versionNonce": seed.wrapping_add(13) & 0x7fff_ffff,
            "isDeleted": false,
            "boundElements": Value::Null,
            "updated": now_ms,
            "link": Value::Null,
            "locked": false
        }));
        return Ok(AddedShapeResult {
            shape_id,
            text_id: None,
            elements,
            x,
            y,
            width: w,
            height: h,
        });
    }

    if !label.is_empty() {
        let tid = format!("{shape_id}-text");
        bindings.push(json!({ "id": tid, "type": "text" }));
        text_id = Some(tid);
    }

    elements.push(make_shape_json(
        &shape_id, shape, rect, &stroke, &bg, bindings, now_ms,
    ));

    if let Some(ref tid) = text_id {
        let (tw, th) = measure_text(&label, font_size);
        let text_w = tw.min((rect.w - 20.0).max(24.0));
        let text_h = th.min((rect.h - 16.0).max(20.0));
        elements.push(make_text_json(
            tid,
            &label,
            Rect {
                x: rect.cx() - text_w * 0.5,
                y: rect.cy() - text_h * 0.5,
                w: text_w,
                h: text_h,
            },
            &stroke,
            font_size,
            Some(&shape_id),
            true,
            now_ms,
        ));
    }

    Ok(AddedShapeResult {
        shape_id,
        text_id,
        elements,
        x,
        y,
        width: w,
        height: h,
    })
}

/// Connects two existing shapes in `elements` with a properly bound arrow (and optional label).
pub fn connect_existing_shapes(
    req: ConnectShapesReq,
    elements: &mut Vec<Value>,
    now_ms: u64,
) -> Result<ConnectedShapesResult, AppError> {
    let find_shape = |target_id: &str, els: &[Value]| -> Option<(usize, Rect, String)> {
        els.iter().enumerate().find_map(|(i, el)| {
            if el
                .get("isDeleted")
                .and_then(|v| v.as_bool())
                .unwrap_or(false)
            {
                return None;
            }
            if el.get("id").and_then(|v| v.as_str()) != Some(target_id) {
                return None;
            }
            let x = el.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let y = el.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let w = el.get("width").and_then(|v| v.as_f64()).unwrap_or(100.0);
            let h = el.get("height").and_then(|v| v.as_f64()).unwrap_or(60.0);
            let ty = el
                .get("type")
                .and_then(|v| v.as_str())
                .unwrap_or("rectangle")
                .to_string();
            Some((i, Rect { x, y, w, h }, ty))
        })
    };

    let (from_idx, from_rect, from_shape) =
        find_shape(req.from_id.trim(), elements).ok_or_else(|| {
            AppError::NotFound(format!("Source element '{}' not found", req.from_id))
        })?;
    let (to_idx, to_rect, to_shape) =
        find_shape(req.to_id.trim(), elements).ok_or_else(|| {
            AppError::NotFound(format!("Target element '{}' not found", req.to_id))
        })?;

    let seq = DIAGRAM_SEQ.fetch_add(1, Ordering::Relaxed);
    let arrow_id = req
        .id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| format!("arrow-{seq}"));

    let (arrow_el, label_el) = make_arrow_and_label(
        &arrow_id,
        req.from_id.trim(),
        from_rect,
        &from_shape,
        req.to_id.trim(),
        to_rect,
        &to_shape,
        req.label.as_deref(),
        req.style.as_deref(),
        req.arrow.as_deref(),
        req.color.as_deref(),
        now_ms,
    );

    let bind_arrow = |el: &mut Value| {
        if let Some(map) = el.as_object_mut() {
            let entry = map
                .entry("boundElements".to_string())
                .or_insert_with(|| Value::Array(Vec::new()));
            if !entry.is_array() {
                *entry = Value::Array(Vec::new());
            }
            if let Some(arr) = entry.as_array_mut() {
                arr.push(json!({ "id": arrow_id, "type": "arrow" }));
            }
            let next_ver = map
                .get("version")
                .and_then(|v| v.as_u64())
                .unwrap_or(1)
                .saturating_add(1);
            map.insert("version".to_string(), json!(next_ver));
            map.insert("updated".to_string(), json!(now_ms));
        }
    };

    bind_arrow(&mut elements[from_idx]);
    if to_idx != from_idx {
        bind_arrow(&mut elements[to_idx]);
    }

    let label_id = label_el
        .as_ref()
        .and_then(|v| v.get("id").and_then(|s| s.as_str()))
        .map(str::to_string);

    elements.push(arrow_el);
    if let Some(lbl) = label_el {
        elements.push(lbl);
    }

    Ok(ConnectedShapesResult { arrow_id, label_id })
}

/// Renders an Excalidraw scene document directly into standalone SVG + overlap diagnostics.
pub fn render_scene_svg(doc: &Value) -> SvgExportResult {
    let elements = doc
        .get("elements")
        .and_then(|v| v.as_array())
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    let bg_color = doc
        .get("appState")
        .and_then(|v| v.get("viewBackgroundColor"))
        .and_then(|v| v.as_str())
        .unwrap_or("#ffffff");

    let active: Vec<&Value> = elements
        .iter()
        .filter(|el| {
            !el.get("isDeleted")
                .and_then(|v| v.as_bool())
                .unwrap_or(false)
        })
        .collect();

    // Detect pairwise overlaps among top-level non-frame shapes for agent self-verification.
    let mut shape_boxes: Vec<(String, Rect)> = Vec::new();
    for el in &active {
        let ty = el.get("type").and_then(|v| v.as_str()).unwrap_or("");
        if matches!(ty, "rectangle" | "ellipse" | "diamond") {
            let id = el
                .get("id")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let x = el.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let y = el.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let w = el.get("width").and_then(|v| v.as_f64()).unwrap_or(0.0).abs();
            let h = el.get("height").and_then(|v| v.as_f64()).unwrap_or(0.0).abs();
            if w > 1.0 && h > 1.0 {
                shape_boxes.push((id, Rect { x, y, w, h }));
            }
        }
    }
    let mut overlaps = Vec::new();
    for i in 0..shape_boxes.len() {
        for j in (i + 1)..shape_boxes.len() {
            let a = shape_boxes[i].1;
            let b = shape_boxes[j].1;
            let ox = (a.right().min(b.right()) - a.x.max(b.x)).max(0.0);
            let oy = (a.bottom().min(b.bottom()) - a.y.max(b.y)).max(0.0);
            if ox > 2.0 && oy > 2.0 {
                // Ignore intentional nested container boxes where one completely encloses the other.
                let a_in_b = a.x >= b.x && a.y >= b.y && a.right() <= b.right() && a.bottom() <= b.bottom();
                let b_in_a = b.x >= a.x && b.y >= a.y && b.right() <= a.right() && b.bottom() <= a.bottom();
                if !a_in_b && !b_in_a {
                    overlaps.push(OverlapWarning {
                        a: shape_boxes[i].0.clone(),
                        b: shape_boxes[j].0.clone(),
                    });
                }
            }
        }
    }

    let pad = 40.0;
    let (vx, vy, vw, vh) = if let Some(b) = existing_bounds(elements) {
        (b.x - pad, b.y - pad, b.w + pad * 2.0, b.h + pad * 2.0)
    } else {
        (0.0, 0.0, 400.0, 240.0)
    };

    let mut body = String::new();
    let mut marker_colors: HashSet<String> = HashSet::new();

    // Map containers so bound text renders cleanly centered inside its parent shape.
    let mut container_rects: HashMap<&str, Rect> = HashMap::new();
    for el in &active {
        if let Some(id) = el.get("id").and_then(|v| v.as_str()) {
            let x = el.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let y = el.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let (x1, y1, x2, y2) = element_bbox(el, x, y);
            container_rects.insert(
                id,
                Rect {
                    x: x1,
                    y: y1,
                    w: (x2 - x1).max(1.0),
                    h: (y2 - y1).max(1.0),
                },
            );
        }
    }

    for el in &active {
        let ty = el.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let x = el.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let y = el.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let w = el.get("width").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let h = el.get("height").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let stroke = el
            .get("strokeColor")
            .and_then(|v| v.as_str())
            .unwrap_or("#1e1e1e");
        let bg = el
            .get("backgroundColor")
            .and_then(|v| v.as_str())
            .unwrap_or("transparent");
        let fill = if bg == "transparent" { "none" } else { bg };
        let sw = el.get("strokeWidth").and_then(|v| v.as_f64()).unwrap_or(2.0);
        let dash = match el.get("strokeStyle").and_then(|v| v.as_str()) {
            Some("dashed") => " stroke-dasharray=\"8,6\"",
            Some("dotted") => " stroke-dasharray=\"2,5\"",
            _ => "",
        };
        let opacity = el
            .get("opacity")
            .and_then(|v| v.as_f64())
            .unwrap_or(100.0)
            / 100.0;

        match ty {
            "rectangle" | "frame" => {
                let rx = if ty == "rectangle" && !el.get("roundness").map(Value::is_null).unwrap_or(true) {
                    10.0
                } else {
                    0.0
                };
                body.push_str(&format!(
                    "  <rect x=\"{x:.1}\" y=\"{y:.1}\" width=\"{w:.1}\" height=\"{h:.1}\" rx=\"{rx:.1}\" fill=\"{}\" stroke=\"{}\" stroke-width=\"{sw:.1}\"{dash} opacity=\"{opacity:.2}\" />\n",
                    escape_xml(fill),
                    escape_xml(stroke),
                ));
                if ty == "frame" {
                    if let Some(name) = el.get("name").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                        body.push_str(&format!(
                            "  <text x=\"{:.1}\" y=\"{:.1}\" fill=\"{}\" font-family=\"system-ui, sans-serif\" font-size=\"13\" font-weight=\"600\">{}</text>\n",
                            x + 6.0,
                            y - 6.0,
                            escape_xml(stroke),
                            escape_xml(name),
                        ));
                    }
                }
            }
            "ellipse" => {
                body.push_str(&format!(
                    "  <ellipse cx=\"{:.1}\" cy=\"{:.1}\" rx=\"{:.1}\" ry=\"{:.1}\" fill=\"{}\" stroke=\"{}\" stroke-width=\"{sw:.1}\"{dash} opacity=\"{opacity:.2}\" />\n",
                    x + w * 0.5,
                    y + h * 0.5,
                    (w * 0.5).abs(),
                    (h * 0.5).abs(),
                    escape_xml(fill),
                    escape_xml(stroke),
                ));
            }
            "diamond" => {
                let pts = format!(
                    "{:.1},{:.1} {:.1},{:.1} {:.1},{:.1} {:.1},{:.1}",
                    x + w * 0.5,
                    y,
                    x + w,
                    y + h * 0.5,
                    x + w * 0.5,
                    y + h,
                    x,
                    y + h * 0.5
                );
                body.push_str(&format!(
                    "  <polygon points=\"{pts}\" fill=\"{}\" stroke=\"{}\" stroke-width=\"{sw:.1}\"{dash} opacity=\"{opacity:.2}\" />\n",
                    escape_xml(fill),
                    escape_xml(stroke),
                ));
            }
            "arrow" | "line" => {
                if let Some(points) = el.get("points").and_then(|v| v.as_array()) {
                    let coords: Vec<String> = points
                        .iter()
                        .filter_map(|pt| pt.as_array())
                        .filter(|p| p.len() >= 2)
                        .map(|p| {
                            format!(
                                "{:.1},{:.1}",
                                x + p[0].as_f64().unwrap_or(0.0),
                                y + p[1].as_f64().unwrap_or(0.0)
                            )
                        })
                        .collect();
                    if coords.len() >= 2 {
                        let mid = marker_id(stroke);
                        let mut markers = String::new();
                        if el
                            .get("endArrowhead")
                            .and_then(|v| v.as_str())
                            .is_some()
                        {
                            marker_colors.insert(stroke.to_string());
                            markers.push_str(&format!(" marker-end=\"url(#{mid})\""));
                        }
                        if el
                            .get("startArrowhead")
                            .and_then(|v| v.as_str())
                            .is_some()
                        {
                            marker_colors.insert(stroke.to_string());
                            markers.push_str(&format!(" marker-start=\"url(#{mid})\""));
                        }
                        body.push_str(&format!(
                            "  <polyline points=\"{}\" fill=\"none\" stroke=\"{}\" stroke-width=\"{sw:.1}\"{dash}{markers} opacity=\"{opacity:.2}\" />\n",
                            coords.join(" "),
                            escape_xml(stroke),
                        ));
                    }
                }
            }
            "text" => {
                let text = el.get("text").and_then(|v| v.as_str()).unwrap_or("");
                if text.is_empty() {
                    continue;
                }
                let fs = el.get("fontSize").and_then(|v| v.as_f64()).unwrap_or(16.0);
                let lines: Vec<&str> = text.lines().collect();
                let line_h = fs * 1.25;
                let container_id = el.get("containerId").and_then(|v| v.as_str());
                let (tx, start_y, anchor) = if let Some(cid) = container_id {
                    if let Some(crect) = container_rects.get(cid) {
                        let total_h = lines.len() as f64 * line_h;
                        (crect.cx(), crect.cy() - total_h * 0.5 + fs * 0.85, "middle")
                    } else {
                        (x + w * 0.5, y + fs, "middle")
                    }
                } else {
                    let align = el.get("textAlign").and_then(|v| v.as_str()).unwrap_or("left");
                    let (ax, anc) = match align {
                        "center" => (x + w * 0.5, "middle"),
                        "right" => (x + w, "end"),
                        _ => (x, "start"),
                    };
                    (ax, y + fs, anc)
                };

                body.push_str(&format!(
                    "  <text x=\"{tx:.1}\" y=\"{start_y:.1}\" fill=\"{}\" font-family=\"system-ui, -apple-system, sans-serif\" font-size=\"{fs:.1}\" text-anchor=\"{anchor}\" opacity=\"{opacity:.2}\">",
                    escape_xml(stroke),
                ));
                for (i, line) in lines.iter().enumerate() {
                    if i == 0 {
                        body.push_str(&escape_xml(line));
                    } else {
                        body.push_str(&format!(
                            "<tspan x=\"{tx:.1}\" dy=\"{line_h:.1}\">{}</tspan>",
                            escape_xml(line)
                        ));
                    }
                }
                body.push_str("</text>\n");
            }
            _ => {}
        }
    }

    let mut defs = String::new();
    if !marker_colors.is_empty() {
        defs.push_str("  <defs>\n");
        let mut sorted: Vec<String> = marker_colors.into_iter().collect();
        sorted.sort();
        for color in sorted {
            let mid = marker_id(&color);
            defs.push_str(&format!(
                "    <marker id=\"{mid}\" viewBox=\"0 0 10 10\" refX=\"9\" refY=\"5\" markerWidth=\"7\" markerHeight=\"7\" orient=\"auto-start-reverse\"><path d=\"M 0 1 L 10 5 L 0 9 z\" fill=\"{}\" /></marker>\n",
                escape_xml(&color),
            ));
        }
        defs.push_str("  </defs>\n");
    }

    let svg = format!(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"{vx:.1} {vy:.1} {vw:.1} {vh:.1}\" width=\"{vw:.0}\" height=\"{vh:.0}\">\n{defs}  <rect x=\"{vx:.1}\" y=\"{vy:.1}\" width=\"{vw:.1}\" height=\"{vh:.1}\" fill=\"{}\" />\n{body}</svg>\n",
        escape_xml(bg_color),
    );

    SvgExportResult {
        svg,
        width: vw.round(),
        height: vh.round(),
        active_element_count: active.len(),
        overlaps,
    }
}

fn marker_id(color: &str) -> String {
    let clean: String = color
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .collect();
    if clean.is_empty() {
        "arrow-default".to_string()
    } else {
        format!("arrow-{clean}")
    }
}

fn escape_xml(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for ch in input.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            other => out.push(other),
        }
    }
    out
}

pub fn merge_app_state_map(base: Value, patch: Option<Map<String, Value>>) -> Value {
    let mut map = match base {
        Value::Object(m) => m,
        _ => Map::new(),
    };
    if let Some(p) = patch {
        for (k, v) in p {
            map.insert(k, v);
        }
    }
    Value::Object(map)
}
