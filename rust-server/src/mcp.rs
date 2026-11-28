use std::io::{BufRead, Write};
use std::sync::atomic::{AtomicU64, Ordering};

use axum::body::Bytes;
use axum::extract::State;
use axum::http::{header, HeaderMap, HeaderName, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use serde_json::{json, Map, Value};

use crate::diagram::{AddShapeReq, ConnectShapesReq, DrawDiagramReq};
use crate::events::EventBus;
use crate::models::{
    AppError, CreateSceneReq, SaveSceneCodeReq, SceneSavePayload, UpdateSceneMetaReq,
};
use crate::storage::Storage;
use crate::AppState;

const PROTOCOL_LATEST: &str = "2025-03-26";
const PROTOCOL_LEGACY: &str = "2024-11-05";
const SERVER_NAME: &str = "excalidraw-studio";
const SERVER_VERSION: &str = env!("CARGO_PKG_VERSION");

static SESSION_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Clone)]
pub struct McpService {
    storage: Storage,
    events: EventBus,
    base_url: String,
}

impl McpService {
    pub fn new(storage: Storage, events: EventBus, base_url: String) -> Self {
        Self {
            storage,
            events,
            base_url: base_url.trim_end_matches('/').to_string(),
        }
    }

    fn scene_url(&self, project: &str, scene: &str) -> String {
        format!("{}/?project={project}&scene={scene}", self.base_url)
    }

    fn svg_preview_url(&self, project: &str, scene: &str) -> String {
        format!(
            "{}/api/projects/{project}/scenes/{scene}/preview.svg",
            self.base_url
        )
    }

    /// Processes a single JSON-RPC 2.0 message (object or batch array).
    /// Returns:
    /// - `Ok(Some(val))`: JSON-RPC response object (or batch response array) to send back.
    /// - `Ok(None)`: Message contained only notifications; no response should be sent.
    /// - `Err(val)`: Parse error (`-32700`) JSON-RPC error payload.
    pub async fn handle_json_message(&self, raw: &str) -> Result<Option<Value>, Value> {
        let parsed: Value = serde_json::from_str(raw).map_err(|e| {
            jsonrpc_error(Value::Null, -32700, format!("Parse error: {e}"), None)
        })?;

        match parsed {
            Value::Object(_) => Ok(self.dispatch_one(parsed).await),
            Value::Array(items) => {
                if items.is_empty() {
                    return Ok(Some(jsonrpc_error(
                        Value::Null,
                        -32600,
                        "Invalid Request: empty JSON-RPC batch".to_string(),
                        None,
                    )));
                }
                let mut responses = Vec::new();
                for item in items {
                    if let Some(resp) = self.dispatch_one(item).await {
                        responses.push(resp);
                    }
                }
                if responses.is_empty() {
                    Ok(None)
                } else {
                    Ok(Some(Value::Array(responses)))
                }
            }
            _ => Ok(Some(jsonrpc_error(
                Value::Null,
                -32600,
                "Invalid Request: expected JSON object or array".to_string(),
                None,
            ))),
        }
    }

    async fn dispatch_one(&self, msg: Value) -> Option<Value> {
        let Some(obj) = msg.as_object() else {
            return Some(jsonrpc_error(
                Value::Null,
                -32600,
                "Invalid Request: expected JSON object".to_string(),
                None,
            ));
        };

        let id = obj.get("id").cloned();
        let is_notification = id.is_none();
        let resp_id = id.unwrap_or(Value::Null);

        if obj.get("jsonrpc").and_then(|v| v.as_str()) != Some("2.0") {
            if is_notification {
                return None;
            }
            return Some(jsonrpc_error(
                resp_id,
                -32600,
                "Invalid Request: `jsonrpc` must be \"2.0\"".to_string(),
                None,
            ));
        }

        let Some(method) = obj.get("method").and_then(|v| v.as_str()) else {
            if is_notification {
                return None;
            }
            return Some(jsonrpc_error(
                resp_id,
                -32600,
                "Invalid Request: missing string `method`".to_string(),
                None,
            ));
        };

        let params = obj
            .get("params")
            .cloned()
            .unwrap_or_else(|| Value::Object(Map::new()));

        if is_notification {
            // Standard MCP notifications (`notifications/initialized`, `notifications/cancelled`, etc.)
            // receive no JSON-RPC response.
            return None;
        }

        let response = match method {
            "initialize" => Ok(self.handle_initialize(&params)),
            "ping" => Ok(json!({})),
            "tools/list" => Ok(json!({ "tools": tool_definitions() })),
            "tools/call" => self.handle_tools_call(&params).await,
            "resources/list" => self.handle_resources_list().await,
            "resources/templates/list" => Ok(json!({ "resourceTemplates": resource_templates() })),
            "resources/read" => self.handle_resources_read(&params).await,
            "prompts/list" => Ok(json!({ "prompts": prompt_definitions() })),
            "prompts/get" => self.handle_prompts_get(&params),
            other => Err(RpcFailure::protocol(
                -32601,
                format!("Method not found: {other}"),
            )),
        };

        Some(match response {
            Ok(result) => json!({
                "jsonrpc": "2.0",
                "id": resp_id,
                "result": result,
            }),
            Err(err) => jsonrpc_error(resp_id, err.code, err.message, err.data),
        })
    }

    fn handle_initialize(&self, params: &Value) -> Value {
        let requested = params
            .get("protocolVersion")
            .and_then(|v| v.as_str())
            .unwrap_or(PROTOCOL_LATEST);
        let negotiated = match requested {
            PROTOCOL_LATEST | PROTOCOL_LEGACY => requested,
            _ => PROTOCOL_LATEST,
        };

        json!({
            "protocolVersion": negotiated,
            "capabilities": {
                "tools": { "listChanged": false },
                "resources": { "subscribe": false, "listChanged": false },
                "prompts": { "listChanged": false }
            },
            "serverInfo": {
                "name": SERVER_NAME,
                "version": SERVER_VERSION
            },
            "instructions": "Excalidraw Studio MCP server. Manage local Excalidraw projects, scenes (.excalidraw), and two-way Mermaid (.mmd) / PlantUML (.puml) diagrams with live browser sync. For fast, clean, non-overlapping native Excalidraw diagrams without manual coordinates, use `draw_diagram` (auto-layouts nodes, binds centered labels & arrows, and syncs .mmd/.puml), or build incrementally with `add_shape` + `connect_shapes` + `update_scene_elements`. Use `export_scene_svg` to inspect the rendered SVG and check for overlapping shapes. All changes push live to open Studio browser tabs via SSE."
        })
    }

    async fn handle_tools_call(&self, params: &Value) -> Result<Value, RpcFailure> {
        let name = params
            .get("name")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .ok_or_else(|| RpcFailure::invalid_params("Missing tool `name`"))?;
        let args = params
            .get("arguments")
            .cloned()
            .unwrap_or_else(|| Value::Object(Map::new()));
        let args_map = args
            .as_object()
            .ok_or_else(|| RpcFailure::invalid_params("Tool `arguments` must be an object"))?;

        let result = match name {
            "list_projects" => self.tool_list_projects().await,
            "create_project" => self.tool_create_project(args_map).await,
            "rename_project" => self.tool_rename_project(args_map).await,
            "delete_project" => self.tool_delete_project(args_map).await,
            "create_scene" => self.tool_create_scene(args_map).await,
            "get_scene" => self.tool_get_scene(args_map).await,
            "save_scene" => self.tool_save_scene(args_map).await,
            "update_scene_elements" => self.tool_update_scene_elements(args_map).await,
            "draw_diagram" => self.tool_draw_diagram(args_map).await,
            "add_shape" => self.tool_add_shape(args_map).await,
            "connect_shapes" => self.tool_connect_shapes(args_map).await,
            "export_scene_svg" => self.tool_export_scene_svg(args_map).await,
            "get_scene_code" => self.tool_get_scene_code(args_map).await,
            "save_scene_code" => self.tool_save_scene_code(args_map).await,
            "rename_or_move_scene" => self.tool_rename_or_move_scene(args_map).await,
            "delete_scene" => self.tool_delete_scene(args_map).await,
            "get_storage_config" => Ok(self.tool_get_storage_config()),
            other => {
                return Err(RpcFailure::invalid_params(format!("Unknown tool: {other}")));
            }
        };

        Ok(match result {
            Ok(payload) => tool_ok(payload),
            Err(err) => tool_err(app_error_message(err)),
        })
    }

    async fn tool_list_projects(&self) -> Result<Value, AppError> {
        let projects = self.storage.list_projects().await?;
        let enriched: Vec<Value> = projects
            .into_iter()
            .map(|p| {
                let p_slug = p.slug.clone();
                let scenes: Vec<Value> = p
                    .scenes
                    .into_iter()
                    .map(|s| {
                        let url = self.scene_url(&p_slug, &s.slug);
                        json!({
                            "slug": s.slug,
                            "name": s.name,
                            "updated_at": s.updated_at,
                            "url": url,
                        })
                    })
                    .collect();
                json!({
                    "slug": p.slug,
                    "name": p.name,
                    "created_at": p.created_at,
                    "updated_at": p.updated_at,
                    "scenes": scenes,
                })
            })
            .collect();

        Ok(json!({
            "studio_url": self.base_url,
            "data_dir": self.storage.data_dir_str(),
            "default_data_dir": self.storage.default_data_dir_str(),
            "is_custom_data_dir": self.storage.is_custom_data_dir(),
            "projects": enriched,
        }))
    }

    async fn tool_create_project(&self, args: &Map<String, Value>) -> Result<Value, AppError> {
        let name = required_str(args, "name")?;
        let created = self.storage.create_project(&name).await?;
        self.events
            .emit("projects_changed", Some(&created.slug), None, "mcp", None);
        Ok(serde_json::to_value(created)?)
    }

    async fn tool_rename_project(&self, args: &Map<String, Value>) -> Result<Value, AppError> {
        let project = required_str(args, "project")?;
        let name = required_str(args, "name")?;
        let updated = self.storage.rename_project(&project, &name).await?;
        self.events
            .emit("projects_changed", Some(&project), None, "mcp", None);
        Ok(serde_json::to_value(updated)?)
    }

    async fn tool_delete_project(&self, args: &Map<String, Value>) -> Result<Value, AppError> {
        let project = required_str(args, "project")?;
        self.storage.delete_project(&project).await?;
        self.events
            .emit("projects_changed", Some(&project), None, "mcp", None);
        Ok(json!({ "ok": true, "deleted_project": project }))
    }

    async fn tool_create_scene(&self, args: &Map<String, Value>) -> Result<Value, AppError> {
        let project = required_str(args, "project")?;
        let name = required_str(args, "name")?;
        let elements = args
            .get("elements")
            .cloned()
            .unwrap_or_else(|| Value::Array(Vec::new()));
        let app_state = args
            .get("appState")
            .cloned()
            .unwrap_or_else(|| Value::Object(Map::new()));
        let mermaid = optional_str(args, "mermaid");
        let plantuml = optional_str(args, "plantuml");

        let created = self
            .storage
            .create_scene(
                &project,
                CreateSceneReq {
                    name,
                    elements,
                    app_state,
                    files: Map::new(),
                    mermaid: mermaid.clone(),
                    plantuml: plantuml.clone(),
                },
            )
            .await?;

        self.events.emit(
            "scene_created",
            Some(&project),
            Some(&created.slug),
            "mcp",
            None,
        );

        let scene_path = self
            .storage
            .scene_path(&project, &created.slug)
            .to_string_lossy()
            .into_owned();
        let mmd_path = self
            .storage
            .mermaid_path(&project, &created.slug)
            .to_string_lossy()
            .into_owned();
        let puml_path = self
            .storage
            .plantuml_path(&project, &created.slug)
            .to_string_lossy()
            .into_owned();

        Ok(json!({
            "project": project,
            "scene": created,
            "url": self.scene_url(&project, &created.slug),
            "svg_preview_url": self.svg_preview_url(&project, &created.slug),
            "scene_path": scene_path,
            "mmd_path": mmd_path,
            "puml_path": puml_path,
            "pending_code_render": mermaid.is_some() || plantuml.is_some(),
        }))
    }

    async fn tool_get_scene(&self, args: &Map<String, Value>) -> Result<Value, AppError> {
        let project = required_str(args, "project")?;
        let scene = required_str(args, "scene")?;
        let include_files = args
            .get("include_files")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        let mut doc = self.storage.get_scene(&project, &scene).await?;
        let file_ids: Vec<String> = doc
            .get("files")
            .and_then(|v| v.as_object())
            .map(|m| m.keys().cloned().collect())
            .unwrap_or_default();

        if !include_files {
            if let Some(obj) = doc.as_object_mut() {
                obj.insert("files".to_string(), Value::Object(Map::new()));
            }
        }

        let active_element_count = doc
            .get("elements")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter(|el| !el.get("isDeleted").and_then(|v| v.as_bool()).unwrap_or(false))
                    .count()
            })
            .unwrap_or(0);

        Ok(json!({
            "project": project,
            "scene": scene,
            "url": self.scene_url(&project, &scene),
            "scene_path": self.storage.scene_path(&project, &scene).to_string_lossy(),
            "active_element_count": active_element_count,
            "file_ids": file_ids,
            "files_omitted": !include_files && !file_ids.is_empty(),
            "document": doc,
        }))
    }

    async fn tool_save_scene(&self, args: &Map<String, Value>) -> Result<Value, AppError> {
        let project = required_str(args, "project")?;
        let scene = required_str(args, "scene")?;
        let elements = args
            .get("elements")
            .cloned()
            .ok_or_else(|| AppError::BadRequest("Missing required `elements` array".to_string()))?;
        let app_state = args
            .get("appState")
            .cloned()
            .unwrap_or_else(|| Value::Object(Map::new()));
        let asset_ids = string_array_arg(args, "asset_ids")?;
        let mermaid = optional_str(args, "mermaid");
        let plantuml = optional_str(args, "plantuml");

        let updated_at = self
            .storage
            .save_scene(
                &project,
                &scene,
                SceneSavePayload {
                    elements,
                    app_state,
                    asset_ids,
                    mermaid,
                    plantuml,
                },
            )
            .await?;

        self.events
            .emit("scene_updated", Some(&project), Some(&scene), "mcp", None);

        Ok(json!({
            "ok": true,
            "project": project,
            "scene": scene,
            "updated_at": updated_at,
            "saved_path": self.storage.scene_path(&project, &scene).to_string_lossy(),
            "url": self.scene_url(&project, &scene),
            "svg_preview_url": self.svg_preview_url(&project, &scene),
        }))
    }

    async fn tool_update_scene_elements(
        &self,
        args: &Map<String, Value>,
    ) -> Result<Value, AppError> {
        let project = required_str(args, "project")?;
        let scene = required_str(args, "scene")?;
        let add_elements = value_array_arg(args, "add_elements")?;
        let update_elements = value_array_arg(args, "update_elements")?;
        let delete_element_ids = string_array_arg(args, "delete_element_ids")?;
        let app_state_patch = match args.get("appState") {
            None | Some(Value::Null) => None,
            Some(Value::Object(m)) => Some(m.clone()),
            Some(_) => {
                return Err(AppError::BadRequest(
                    "`appState` must be a JSON object".to_string(),
                ))
            }
        };

        let resp = self
            .storage
            .update_scene_elements(
                &project,
                &scene,
                add_elements,
                update_elements,
                delete_element_ids,
                app_state_patch,
            )
            .await?;

        self.events
            .emit("scene_updated", Some(&project), Some(&scene), "mcp", None);

        let mut val = serde_json::to_value(resp)?;
        if let Some(obj) = val.as_object_mut() {
            obj.insert("project".to_string(), json!(project));
            obj.insert("scene".to_string(), json!(scene));
            obj.insert("url".to_string(), json!(self.scene_url(&project, &scene)));
            obj.insert(
                "svg_preview_url".to_string(),
                json!(self.svg_preview_url(&project, &scene)),
            );
        }
        Ok(val)
    }

    async fn tool_draw_diagram(&self, args: &Map<String, Value>) -> Result<Value, AppError> {
        let project = required_str(args, "project")?;
        let scene = required_str(args, "scene")?;
        let req: DrawDiagramReq = serde_json::from_value(Value::Object(args.clone()))?;

        let (built, updated_at, active_element_count, overlaps) = self
            .storage
            .draw_diagram(&project, &scene, req)
            .await?;

        self.events
            .emit("scene_updated", Some(&project), Some(&scene), "mcp", None);

        Ok(json!({
            "ok": true,
            "project": project,
            "scene": scene,
            "updated_at": updated_at,
            "active_element_count": active_element_count,
            "node_ids": built.node_ids,
            "edge_ids": built.edge_ids,
            "overlaps": overlaps,
            "mermaid": built.mermaid,
            "plantuml": built.plantuml,
            "url": self.scene_url(&project, &scene),
            "svg_preview_url": self.svg_preview_url(&project, &scene),
        }))
    }

    async fn tool_add_shape(&self, args: &Map<String, Value>) -> Result<Value, AppError> {
        let project = required_str(args, "project")?;
        let scene = required_str(args, "scene")?;
        let req: AddShapeReq = serde_json::from_value(Value::Object(args.clone()))?;

        let (added, updated_at, active_element_count) =
            self.storage.add_shape(&project, &scene, req).await?;

        self.events
            .emit("scene_updated", Some(&project), Some(&scene), "mcp", None);

        Ok(json!({
            "ok": true,
            "project": project,
            "scene": scene,
            "shape_id": added.shape_id,
            "text_id": added.text_id,
            "x": added.x,
            "y": added.y,
            "width": added.width,
            "height": added.height,
            "updated_at": updated_at,
            "active_element_count": active_element_count,
            "url": self.scene_url(&project, &scene),
        }))
    }

    async fn tool_connect_shapes(&self, args: &Map<String, Value>) -> Result<Value, AppError> {
        let project = required_str(args, "project")?;
        let scene = required_str(args, "scene")?;
        let req: ConnectShapesReq = serde_json::from_value(Value::Object(args.clone()))?;

        let (connected, updated_at, active_element_count) =
            self.storage.connect_shapes(&project, &scene, req).await?;

        self.events
            .emit("scene_updated", Some(&project), Some(&scene), "mcp", None);

        Ok(json!({
            "ok": true,
            "project": project,
            "scene": scene,
            "arrow_id": connected.arrow_id,
            "label_id": connected.label_id,
            "updated_at": updated_at,
            "active_element_count": active_element_count,
            "url": self.scene_url(&project, &scene),
        }))
    }

    async fn tool_export_scene_svg(&self, args: &Map<String, Value>) -> Result<Value, AppError> {
        let project = required_str(args, "project")?;
        let scene = required_str(args, "scene")?;
        let rendered = self.storage.export_scene_svg(&project, &scene).await?;
        Ok(json!({
            "project": project,
            "scene": scene,
            "width": rendered.width,
            "height": rendered.height,
            "active_element_count": rendered.active_element_count,
            "overlaps": rendered.overlaps,
            "svg": rendered.svg,
            "url": self.scene_url(&project, &scene),
            "svg_preview_url": self.svg_preview_url(&project, &scene),
        }))
    }

    async fn tool_get_scene_code(&self, args: &Map<String, Value>) -> Result<Value, AppError> {
        let project = required_str(args, "project")?;
        let scene = required_str(args, "scene")?;
        let code = self.storage.get_scene_code(&project, &scene).await?;
        let mut val = serde_json::to_value(code)?;
        if let Some(obj) = val.as_object_mut() {
            obj.insert("project".to_string(), json!(project));
            obj.insert("scene".to_string(), json!(scene));
            obj.insert("url".to_string(), json!(self.scene_url(&project, &scene)));
        }
        Ok(val)
    }

    async fn tool_save_scene_code(&self, args: &Map<String, Value>) -> Result<Value, AppError> {
        let project = required_str(args, "project")?;
        let scene = required_str(args, "scene")?;
        let mermaid = optional_str(args, "mermaid");
        let plantuml = optional_str(args, "plantuml");
        if mermaid.is_none() && plantuml.is_none() {
            return Err(AppError::BadRequest(
                "Provide at least one of `mermaid` or `plantuml`".to_string(),
            ));
        }

        let resp = self
            .storage
            .save_scene_code(&project, &scene, SaveSceneCodeReq { mermaid, plantuml })
            .await?;
        self.events.emit(
            "scene_code_updated",
            Some(&project),
            Some(&scene),
            "mcp",
            None,
        );
        let mut val = serde_json::to_value(resp)?;
        if let Some(obj) = val.as_object_mut() {
            obj.insert("project".to_string(), json!(project));
            obj.insert("scene".to_string(), json!(scene));
            obj.insert("url".to_string(), json!(self.scene_url(&project, &scene)));
        }
        Ok(val)
    }

    async fn tool_rename_or_move_scene(
        &self,
        args: &Map<String, Value>,
    ) -> Result<Value, AppError> {
        let project = required_str(args, "project")?;
        let scene = required_str(args, "scene")?;
        let name = optional_str(args, "name");
        let target_project = optional_str(args, "target_project");
        if name.is_none() && target_project.is_none() {
            return Err(AppError::BadRequest(
                "Provide `name` and/or `target_project`".to_string(),
            ));
        }

        let resp = self
            .storage
            .update_scene_meta(
                &project,
                &scene,
                UpdateSceneMetaReq {
                    name,
                    target_project,
                },
            )
            .await?;
        self.events.emit(
            "projects_changed",
            Some(&resp.project),
            Some(&resp.scene.slug),
            "mcp",
            None,
        );
        let url = self.scene_url(&resp.project, &resp.scene.slug);
        Ok(json!({
            "project": resp.project,
            "scene": resp.scene,
            "url": url,
        }))
    }

    async fn tool_delete_scene(&self, args: &Map<String, Value>) -> Result<Value, AppError> {
        let project = required_str(args, "project")?;
        let scene = required_str(args, "scene")?;
        self.storage.delete_scene(&project, &scene).await?;
        self.events
            .emit("projects_changed", Some(&project), Some(&scene), "mcp", None);
        Ok(json!({ "ok": true, "deleted_project": project, "deleted_scene": scene }))
    }

    fn tool_get_storage_config(&self) -> Value {
        let cfg = self.storage.storage_config_status();
        json!({
            "studio_url": self.base_url,
            "data_dir": cfg.data_dir,
            "default_data_dir": cfg.default_data_dir,
            "is_custom_data_dir": cfg.is_custom_data_dir,
        })
    }

    async fn handle_resources_list(&self) -> Result<Value, RpcFailure> {
        let projects = self
            .storage
            .list_projects()
            .await
            .map_err(|e| RpcFailure::internal(app_error_message(e)))?;

        let mut resources = vec![json!({
            "uri": "excalidraw://projects",
            "name": "Excalidraw Projects Index",
            "description": "All projects and scenes stored in Excalidraw Studio",
            "mimeType": "application/json",
        })];

        for proj in projects {
            for scene in proj.scenes {
                resources.push(json!({
                    "uri": format!("excalidraw://projects/{}/scenes/{}", proj.slug, scene.slug),
                    "name": format!("{} / {}", proj.name, scene.name),
                    "description": "Excalidraw scene JSON (.excalidraw)",
                    "mimeType": "application/json",
                }));
                if self.storage.mermaid_path(&proj.slug, &scene.slug).exists() {
                    resources.push(json!({
                        "uri": format!("excalidraw://projects/{}/scenes/{}/mermaid", proj.slug, scene.slug),
                        "name": format!("{} / {} (Mermaid)", proj.name, scene.name),
                        "description": "Companion Mermaid diagram source (.mmd)",
                        "mimeType": "text/plain",
                    }));
                }
                if self.storage.plantuml_path(&proj.slug, &scene.slug).exists() {
                    resources.push(json!({
                        "uri": format!("excalidraw://projects/{}/scenes/{}/plantuml", proj.slug, scene.slug),
                        "name": format!("{} / {} (PlantUML)", proj.name, scene.name),
                        "description": "Companion PlantUML diagram source (.puml)",
                        "mimeType": "text/plain",
                    }));
                }
            }
        }

        Ok(json!({ "resources": resources }))
    }

    async fn handle_resources_read(&self, params: &Value) -> Result<Value, RpcFailure> {
        let uri = params
            .get("uri")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .ok_or_else(|| RpcFailure::invalid_params("Missing resource `uri`"))?;

        if uri == "excalidraw://projects" {
            let payload = self
                .tool_list_projects()
                .await
                .map_err(|e| RpcFailure::internal(app_error_message(e)))?;
            let text = serde_json::to_string_pretty(&payload)
                .map_err(|e| RpcFailure::internal(e.to_string()))?;
            return Ok(json!({
                "contents": [{
                    "uri": uri,
                    "mimeType": "application/json",
                    "text": text,
                }]
            }));
        }

        let rest = uri.strip_prefix("excalidraw://projects/").ok_or_else(|| {
            RpcFailure::invalid_params(format!("Unsupported resource URI: {uri}"))
        })?;
        let parts: Vec<&str> = rest.split('/').collect();
        match parts.as_slice() {
            [project, "scenes", scene] => {
                let doc = self
                    .storage
                    .get_scene(project, scene)
                    .await
                    .map_err(|e| RpcFailure::from_app_error(e))?;
                let text = serde_json::to_string_pretty(&doc)
                    .map_err(|e| RpcFailure::internal(e.to_string()))?;
                Ok(json!({
                    "contents": [{
                        "uri": uri,
                        "mimeType": "application/json",
                        "text": text,
                    }]
                }))
            }
            [project, "scenes", scene, "mermaid"] => {
                let code = self
                    .storage
                    .get_scene_code(project, scene)
                    .await
                    .map_err(RpcFailure::from_app_error)?;
                let text = code.mermaid.ok_or_else(|| {
                    RpcFailure::protocol(-32002, format!("No Mermaid file for {project}/{scene}"))
                })?;
                Ok(json!({
                    "contents": [{
                        "uri": uri,
                        "mimeType": "text/plain",
                        "text": text,
                    }]
                }))
            }
            [project, "scenes", scene, "plantuml"] => {
                let code = self
                    .storage
                    .get_scene_code(project, scene)
                    .await
                    .map_err(RpcFailure::from_app_error)?;
                let text = code.plantuml.ok_or_else(|| {
                    RpcFailure::protocol(-32002, format!("No PlantUML file for {project}/{scene}"))
                })?;
                Ok(json!({
                    "contents": [{
                        "uri": uri,
                        "mimeType": "text/plain",
                        "text": text,
                    }]
                }))
            }
            _ => Err(RpcFailure::invalid_params(format!(
                "Invalid resource URI: {uri}"
            ))),
        }
    }

    fn handle_prompts_get(&self, params: &Value) -> Result<Value, RpcFailure> {
        let name = params
            .get("name")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .ok_or_else(|| RpcFailure::invalid_params("Missing prompt `name`"))?;
        let args = params
            .get("arguments")
            .and_then(|v| v.as_object())
            .cloned()
            .unwrap_or_default();

        match name {
            "create_architecture_diagram" => {
                let topic = args
                    .get("topic")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or("system architecture");
                let project = args
                    .get("project")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or("default");
                let format = args
                    .get("format")
                    .and_then(|v| v.as_str())
                    .filter(|s| matches!(*s, "mermaid" | "plantuml"))
                    .unwrap_or("mermaid");
                Ok(json!({
                    "description": "Create an interactive diagram in Excalidraw Studio from Mermaid or PlantUML",
                    "messages": [{
                        "role": "user",
                        "content": {
                            "type": "text",
                            "text": format!(
                                "Design a clear architecture diagram for \"{topic}\" in Excalidraw Studio project \"{project}\". Either create a scene with `create_scene` and call `draw_diagram` (for native auto-laid-out Excalidraw shapes, arrows, colors, and instant synced Mermaid/PlantUML), or pass `{format}` directly to `create_scene`. Verify zero overlaps via `export_scene_svg` and share the returned Studio URL."
                            )
                        }
                    }]
                }))
            }
            "summarize_diagram" => {
                let project = args
                    .get("project")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.trim().is_empty())
                    .ok_or_else(|| RpcFailure::invalid_params("Missing prompt argument `project`"))?;
                let scene = args
                    .get("scene")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.trim().is_empty())
                    .ok_or_else(|| RpcFailure::invalid_params("Missing prompt argument `scene`"))?;
                Ok(json!({
                    "description": "Inspect and summarize an existing Excalidraw Studio diagram",
                    "messages": [{
                        "role": "user",
                        "content": {
                            "type": "text",
                            "text": format!(
                                "Inspect Excalidraw Studio scene \"{project}/{scene}\" using `get_scene_code` and `get_scene`, then summarize its components, relationships, and any gaps or suggested improvements."
                            )
                        }
                    }]
                }))
            }
            other => Err(RpcFailure::invalid_params(format!("Unknown prompt: {other}"))),
        }
    }
}

/// Streamable HTTP `POST /mcp` handler.
pub async fn http_post(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    if !is_allowed_origin(&headers) {
        return (
            StatusCode::FORBIDDEN,
            axum::Json(json!({ "error": "Forbidden Origin for local MCP endpoint" })),
        )
            .into_response();
    }

    let session_id = headers
        .get("mcp-session-id")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| {
            let seq = SESSION_SEQ.fetch_add(1, Ordering::Relaxed);
            format!("excalidraw-{}-{seq}", std::process::id())
        });

    let raw = match std::str::from_utf8(&body) {
        Ok(s) => s,
        Err(e) => {
            let err = jsonrpc_error(Value::Null, -32700, format!("Invalid UTF-8 body: {e}"), None);
            return build_mcp_json_response(StatusCode::BAD_REQUEST, &session_id, &err);
        }
    };

    match state.mcp.handle_json_message(raw).await {
        Ok(Some(resp)) => build_mcp_json_response(StatusCode::OK, &session_id, &resp),
        Ok(None) => {
            let mut resp = StatusCode::ACCEPTED.into_response();
            insert_session_header(&mut resp, &session_id);
            resp
        }
        Err(err_val) => build_mcp_json_response(StatusCode::BAD_REQUEST, &session_id, &err_val),
    }
}

/// Streamable HTTP `GET /mcp` handler. Per MCP 2025-03-26, servers not exposing
/// an unsolicited SSE stream at `/mcp` MUST return `405 Method Not Allowed`.
pub async fn http_get() -> Response {
    let mut resp = StatusCode::METHOD_NOT_ALLOWED.into_response();
    resp.headers_mut()
        .insert(header::ALLOW, HeaderValue::from_static("POST, DELETE"));
    resp
}

/// Streamable HTTP `DELETE /mcp` handler (terminates session cleanly).
pub async fn http_delete(headers: HeaderMap) -> Response {
    if !is_allowed_origin(&headers) {
        return StatusCode::FORBIDDEN.into_response();
    }
    StatusCode::NO_CONTENT.into_response()
}

/// Runs the newline-delimited JSON-RPC 2.0 MCP server over stdin/stdout.
pub fn run_stdio(storage: Storage, base_url: String, rt: &tokio::runtime::Runtime) {
    let events = EventBus::new(storage.clone());
    let service = McpService::new(storage, events, base_url);
    let stdin = std::io::stdin();
    let stdout = std::io::stdout();
    let mut out = stdout.lock();

    for line_res in stdin.lock().lines() {
        let Ok(line) = line_res else {
            break;
        };
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let maybe_resp = match rt.block_on(service.handle_json_message(trimmed)) {
            Ok(opt) => opt,
            Err(err_val) => Some(err_val),
        };
        if let Some(resp) = maybe_resp {
            if let Ok(encoded) = serde_json::to_string(&resp) {
                if writeln!(out, "{encoded}").is_err() || out.flush().is_err() {
                    break;
                }
            }
        }
    }
}

fn build_mcp_json_response(status: StatusCode, session_id: &str, body: &Value) -> Response {
    let bytes = serde_json::to_vec(body).unwrap_or_else(|_| b"{}".to_vec());
    let mut resp = (
        status,
        [(header::CONTENT_TYPE, HeaderValue::from_static("application/json"))],
        bytes,
    )
        .into_response();
    insert_session_header(&mut resp, session_id);
    resp
}

fn insert_session_header(resp: &mut Response, session_id: &str) {
    if let Ok(val) = HeaderValue::from_str(session_id) {
        resp.headers_mut()
            .insert(HeaderName::from_static("mcp-session-id"), val);
    }
}

fn is_allowed_origin(headers: &HeaderMap) -> bool {
    let Some(origin) = headers.get(header::ORIGIN).and_then(|v| v.to_str().ok()) else {
        return true;
    };
    let lower = origin.trim().to_ascii_lowercase();
    let rest = lower
        .strip_prefix("http://")
        .or_else(|| lower.strip_prefix("https://"));
    let Some(host_port) = rest else {
        return false;
    };
    let host_port = host_port.split('/').next().unwrap_or("");
    if host_port == "localhost"
        || host_port.starts_with("localhost:")
        || host_port == "127.0.0.1"
        || host_port.starts_with("127.0.0.1:")
        || host_port == "[::1]"
        || host_port.starts_with("[::1]:")
    {
        return true;
    }
    false
}

struct RpcFailure {
    code: i64,
    message: String,
    data: Option<Value>,
}

impl RpcFailure {
    fn protocol(code: i64, message: String) -> Self {
        Self {
            code,
            message,
            data: None,
        }
    }

    fn invalid_params(message: impl Into<String>) -> Self {
        Self::protocol(-32602, message.into())
    }

    fn internal(message: impl Into<String>) -> Self {
        Self::protocol(-32603, message.into())
    }

    fn from_app_error(err: AppError) -> Self {
        match err {
            AppError::NotFound(m) => Self::protocol(-32002, m),
            AppError::BadRequest(m) => Self::invalid_params(m),
            AppError::Internal(m) => Self::internal(m),
        }
    }
}

fn jsonrpc_error(id: Value, code: i64, message: String, data: Option<Value>) -> Value {
    let mut err_obj = Map::new();
    err_obj.insert("code".to_string(), json!(code));
    err_obj.insert("message".to_string(), json!(message));
    if let Some(d) = data {
        err_obj.insert("data".to_string(), d);
    }
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": Value::Object(err_obj),
    })
}

fn tool_ok(payload: Value) -> Value {
    let text = serde_json::to_string_pretty(&payload).unwrap_or_else(|_| payload.to_string());
    json!({
        "content": [{
            "type": "text",
            "text": text,
        }],
        "structuredContent": payload,
        "isError": false,
    })
}

fn tool_err(message: String) -> Value {
    json!({
        "content": [{
            "type": "text",
            "text": message,
        }],
        "isError": true,
    })
}

fn app_error_message(err: AppError) -> String {
    match err {
        AppError::BadRequest(m) | AppError::NotFound(m) | AppError::Internal(m) => m,
    }
}

fn required_str(args: &Map<String, Value>, key: &str) -> Result<String, AppError> {
    args.get(key)
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .ok_or_else(|| AppError::BadRequest(format!("Missing required string argument `{key}`")))
}

fn optional_str(args: &Map<String, Value>, key: &str) -> Option<String> {
    args.get(key)
        .and_then(|v| v.as_str())
        .map(str::to_string)
}

fn string_array_arg(args: &Map<String, Value>, key: &str) -> Result<Vec<String>, AppError> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(Vec::new()),
        Some(Value::Array(items)) => {
            let mut out = Vec::with_capacity(items.len());
            for item in items {
                let s = item.as_str().ok_or_else(|| {
                    AppError::BadRequest(format!("`{key}` must be an array of strings"))
                })?;
                out.push(s.to_string());
            }
            Ok(out)
        }
        Some(_) => Err(AppError::BadRequest(format!(
            "`{key}` must be an array of strings"
        ))),
    }
}

fn value_array_arg(args: &Map<String, Value>, key: &str) -> Result<Vec<Value>, AppError> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(Vec::new()),
        Some(Value::Array(items)) => Ok(items.clone()),
        Some(_) => Err(AppError::BadRequest(format!(
            "`{key}` must be a JSON array"
        ))),
    }
}

fn resource_templates() -> Value {
    json!([
        {
            "uriTemplate": "excalidraw://projects/{project}/scenes/{scene}",
            "name": "Excalidraw Scene JSON",
            "description": "Raw .excalidraw document for a scene",
            "mimeType": "application/json"
        },
        {
            "uriTemplate": "excalidraw://projects/{project}/scenes/{scene}/mermaid",
            "name": "Scene Mermaid Source",
            "description": "Companion Mermaid (.mmd) source for a scene",
            "mimeType": "text/plain"
        },
        {
            "uriTemplate": "excalidraw://projects/{project}/scenes/{scene}/plantuml",
            "name": "Scene PlantUML Source",
            "description": "Companion PlantUML (.puml) source for a scene",
            "mimeType": "text/plain"
        }
    ])
}

fn prompt_definitions() -> Value {
    json!([
        {
            "name": "create_architecture_diagram",
            "description": "Create a Mermaid or PlantUML architecture diagram in Excalidraw Studio and return its interactive canvas link",
            "arguments": [
                { "name": "topic", "description": "System or workflow to diagram", "required": true },
                { "name": "project", "description": "Target project slug (default: default)", "required": false },
                { "name": "format", "description": "Diagram syntax: mermaid or plantuml (default: mermaid)", "required": false }
            ]
        },
        {
            "name": "summarize_diagram",
            "description": "Inspect a saved Excalidraw Studio scene and summarize its components and connections",
            "arguments": [
                { "name": "project", "description": "Project slug", "required": true },
                { "name": "scene", "description": "Scene slug", "required": true }
            ]
        }
    ])
}

fn tool_definitions() -> Value {
    Value::Array(vec![
        json!({
            "name": "list_projects",
            "description": "List all Excalidraw Studio projects, their scenes, Studio URLs, and active autosave data directory.",
            "inputSchema": {
                "type": "object",
                "properties": {},
                "additionalProperties": false
            }
        }),
        json!({
            "name": "create_project",
            "description": "Create a new Excalidraw Studio project folder.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "name": { "type": "string", "description": "Display name of the project (slug is auto-generated)." }
                },
                "required": ["name"],
                "additionalProperties": false
            }
        }),
        json!({
            "name": "rename_project",
            "description": "Rename an existing project's display name.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": "string", "description": "Project slug." },
                    "name": { "type": "string", "description": "New display name." }
                },
                "required": ["project", "name"],
                "additionalProperties": false
            }
        }),
        json!({
            "name": "delete_project",
            "description": "Delete a project and all scenes/assets inside it.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": "string", "description": "Project slug to delete." }
                },
                "required": ["project"],
                "additionalProperties": false
            }
        }),
        json!({
            "name": "create_scene",
            "description": "Create a new diagram scene in a project. Pass `mermaid` or `plantuml` to initialize it from diagram code (automatically rendered onto the Excalidraw canvas when opened in Studio), or pass Excalidraw `elements` directly.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": "string", "description": "Project slug." },
                    "name": { "type": "string", "description": "Display name of the scene." },
                    "elements": { "type": "array", "description": "Optional initial Excalidraw elements array.", "items": { "type": "object" } },
                    "appState": { "type": "object", "description": "Optional initial Excalidraw appState object." },
                    "mermaid": { "type": "string", "description": "Optional initial Mermaid (.mmd) diagram source." },
                    "plantuml": { "type": "string", "description": "Optional initial PlantUML (.puml) diagram source." }
                },
                "required": ["project", "name"],
                "additionalProperties": false
            }
        }),
        json!({
            "name": "get_scene",
            "description": "Read a scene's Excalidraw document (`elements`, `appState`, and optionally embedded image `files`).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": "string", "description": "Project slug." },
                    "scene": { "type": "string", "description": "Scene slug." },
                    "include_files": { "type": "boolean", "description": "Include base64 embedded image data in `files` (default false)." }
                },
                "required": ["project", "scene"],
                "additionalProperties": false
            }
        }),
        json!({
            "name": "save_scene",
            "description": "Replace and atomically save a scene's Excalidraw `elements`, `appState`, and optional companion `mermaid`/`plantuml` source.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": "string", "description": "Project slug." },
                    "scene": { "type": "string", "description": "Scene slug." },
                    "elements": { "type": "array", "description": "Full Excalidraw elements array.", "items": { "type": "object" } },
                    "appState": { "type": "object", "description": "Optional Excalidraw appState object." },
                    "asset_ids": { "type": "array", "description": "Optional referenced asset IDs to preserve.", "items": { "type": "string" } },
                    "mermaid": { "type": "string", "description": "Optional companion Mermaid (.mmd) source." },
                    "plantuml": { "type": "string", "description": "Optional companion PlantUML (.puml) source." }
                },
                "required": ["project", "scene", "elements"],
                "additionalProperties": false
            }
        }),
        json!({
            "name": "update_scene_elements",
            "description": "Incrementally add, patch (by element `id`), or soft-delete Excalidraw elements on an existing scene without rewriting the entire canvas. Missing Excalidraw metadata fields on added elements are populated automatically.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": "string", "description": "Project slug." },
                    "scene": { "type": "string", "description": "Scene slug." },
                    "add_elements": {
                        "type": "array",
                        "description": "Elements to append (at minimum `type`, e.g. rectangle/ellipse/diamond/text/arrow/line, plus `x`, `y`, `width`, `height`, `text`, etc.).",
                        "items": { "type": "object" }
                    },
                    "update_elements": {
                        "type": "array",
                        "description": "Partial element patches merged onto existing elements matching `id`.",
                        "items": { "type": "object" }
                    },
                    "delete_element_ids": {
                        "type": "array",
                        "description": "Element IDs to soft-delete (`isDeleted: true`).",
                        "items": { "type": "string" }
                    },
                    "appState": {
                        "type": "object",
                        "description": "Optional key-value overrides merged into `appState`."
                    }
                },
                "required": ["project", "scene"],
                "additionalProperties": false
            }
        }),
        json!({
            "name": "draw_diagram",
            "description": "Draw a complete, automatically laid-out native Excalidraw diagram from high-level `nodes` and `edges` (no manual coordinates required). Automatically sizes boxes to fit labels, binds centered text and arrows, checks for overlaps, syncs companion Mermaid/PlantUML files, and updates open Studio browser tabs live.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": "string", "description": "Project slug." },
                    "scene": { "type": "string", "description": "Scene slug." },
                    "title": { "type": "string", "description": "Optional heading placed above the diagram." },
                    "direction": { "type": "string", "enum": ["LR", "TB"], "description": "Layout flow direction: LR (left-to-right, default) or TB (top-to-bottom)." },
                    "mode": { "type": "string", "enum": ["replace", "append"], "description": "Whether to replace existing canvas elements (default) or append cleanly below existing elements." },
                    "sync_code": { "type": "boolean", "description": "Also generate and save companion .mmd and .puml files in replace mode (default true)." },
                    "nodes": {
                        "type": "array",
                        "description": "Diagram nodes to draw.",
                        "items": {
                            "type": "object",
                            "properties": {
                                "id": { "type": "string", "description": "Node identifier referenced by edges (auto-generated if omitted)." },
                                "label": { "type": "string", "description": "Display text inside the node (supports \\n line breaks)." },
                                "shape": { "type": "string", "enum": ["rectangle", "ellipse", "diamond"], "description": "Shape type (default rectangle)." },
                                "color": { "type": "string", "description": "Color preset (blue, green, orange, purple, red, yellow, teal, pink, gray, dark) or hex #rrggbb." },
                                "stroke_color": { "type": "string", "description": "Optional explicit stroke hex color." },
                                "background_color": { "type": "string", "description": "Optional explicit fill hex color." },
                                "width": { "type": "number", "description": "Optional explicit width in px." },
                                "height": { "type": "number", "description": "Optional explicit height in px." },
                                "x": { "type": "number", "description": "Optional explicit X coordinate override." },
                                "y": { "type": "number", "description": "Optional explicit Y coordinate override." },
                                "font_size": { "type": "number", "description": "Optional label font size (default 16)." }
                            },
                            "required": ["label"]
                        }
                    },
                    "edges": {
                        "type": "array",
                        "description": "Directed or undirected arrows connecting node IDs.",
                        "items": {
                            "type": "object",
                            "properties": {
                                "from": { "type": "string", "description": "Source node ID." },
                                "to": { "type": "string", "description": "Target node ID." },
                                "label": { "type": "string", "description": "Optional text label placed on the arrow." },
                                "style": { "type": "string", "enum": ["solid", "dashed", "dotted"], "description": "Line style (default solid)." },
                                "arrow": { "type": "string", "enum": ["single", "double", "none"], "description": "Arrowhead style (default single)." },
                                "color": { "type": "string", "description": "Color preset or hex #rrggbb." }
                            },
                            "required": ["from", "to"]
                        }
                    }
                },
                "required": ["project", "scene", "nodes"],
                "additionalProperties": false
            }
        }),
        json!({
            "name": "add_shape",
            "description": "Add a single labeled shape (rectangle, ellipse, diamond, text, or frame) to a scene with automatic non-overlapping placement when x/y are omitted and proper Excalidraw text binding.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": "string", "description": "Project slug." },
                    "scene": { "type": "string", "description": "Scene slug." },
                    "id": { "type": "string", "description": "Optional element ID (auto-generated if omitted)." },
                    "type": { "type": "string", "enum": ["rectangle", "ellipse", "diamond", "text", "frame"], "description": "Element type (default rectangle)." },
                    "label": { "type": "string", "description": "Centered label inside the shape (or text content for type=text)." },
                    "x": { "type": "number", "description": "Optional X coordinate (auto-placed to the right of existing elements if omitted)." },
                    "y": { "type": "number", "description": "Optional Y coordinate." },
                    "width": { "type": "number", "description": "Optional width (auto-sized to label if omitted)." },
                    "height": { "type": "number", "description": "Optional height (auto-sized to label if omitted)." },
                    "color": { "type": "string", "description": "Color preset (blue, green, orange, purple, red, yellow, teal, pink, gray, dark) or hex." },
                    "stroke_color": { "type": "string", "description": "Optional explicit stroke hex." },
                    "background_color": { "type": "string", "description": "Optional explicit fill hex." },
                    "font_size": { "type": "number", "description": "Optional font size (default 16)." }
                },
                "required": ["project", "scene"],
                "additionalProperties": false
            }
        }),
        json!({
            "name": "connect_shapes",
            "description": "Connect two existing shapes on a scene with a properly bound Excalidraw arrow (computed from exact shape borders) and optional arrow label.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": "string", "description": "Project slug." },
                    "scene": { "type": "string", "description": "Scene slug." },
                    "from_id": { "type": "string", "description": "Existing source shape element ID." },
                    "to_id": { "type": "string", "description": "Existing target shape element ID." },
                    "id": { "type": "string", "description": "Optional custom arrow ID." },
                    "label": { "type": "string", "description": "Optional text label bound to the arrow." },
                    "style": { "type": "string", "enum": ["solid", "dashed", "dotted"], "description": "Line style (default solid)." },
                    "arrow": { "type": "string", "enum": ["single", "double", "none"], "description": "Arrowhead style (default single)." },
                    "color": { "type": "string", "description": "Color preset or hex #rrggbb." }
                },
                "required": ["project", "scene", "from_id", "to_id"],
                "additionalProperties": false
            }
        }),
        json!({
            "name": "export_scene_svg",
            "description": "Render a scene directly to standalone SVG and report canvas dimensions plus any overlapping shape pairs so an agent can verify diagram layout.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": "string", "description": "Project slug." },
                    "scene": { "type": "string", "description": "Scene slug." }
                },
                "required": ["project", "scene"],
                "additionalProperties": false
            }
        }),
        json!({
            "name": "get_scene_code",
            "description": "Read a scene's companion Mermaid (.mmd) and PlantUML (.puml) files, disk paths, and external change status.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": "string", "description": "Project slug." },
                    "scene": { "type": "string", "description": "Scene slug." }
                },
                "required": ["project", "scene"],
                "additionalProperties": false
            }
        }),
        json!({
            "name": "save_scene_code",
            "description": "Write companion Mermaid (.mmd) and/or PlantUML (.puml) diagram code for a scene and flag it so Excalidraw Studio automatically renders the updated diagram onto the canvas on open.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": "string", "description": "Project slug." },
                    "scene": { "type": "string", "description": "Scene slug." },
                    "mermaid": { "type": "string", "description": "Mermaid (.mmd) diagram source." },
                    "plantuml": { "type": "string", "description": "PlantUML (.puml) diagram source." }
                },
                "required": ["project", "scene"],
                "additionalProperties": false
            }
        }),
        json!({
            "name": "rename_or_move_scene",
            "description": "Rename a scene and/or move it (along with referenced assets and .mmd/.puml files) to another project.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": "string", "description": "Current project slug." },
                    "scene": { "type": "string", "description": "Scene slug." },
                    "name": { "type": "string", "description": "Optional new display name." },
                    "target_project": { "type": "string", "description": "Optional destination project slug." }
                },
                "required": ["project", "scene"],
                "additionalProperties": false
            }
        }),
        json!({
            "name": "delete_scene",
            "description": "Delete a scene and its companion .mmd/.puml files from a project.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": "string", "description": "Project slug." },
                    "scene": { "type": "string", "description": "Scene slug." }
                },
                "required": ["project", "scene"],
                "additionalProperties": false
            }
        }),
        json!({
            "name": "get_storage_config",
            "description": "Inspect the active local autosave folder, default data directory, and Studio base URL.",
            "inputSchema": {
                "type": "object",
                "properties": {},
                "additionalProperties": false
            }
        }),
    ])
}
