use std::borrow::Cow;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex};

use rmcp::{ErrorData as McpError, RoleServer, ServerHandler, model::*, service::RequestContext};
use schemars::JsonSchema;
use serde::de::DeserializeOwned;
use tokio_util::sync::CancellationToken;

use crate::exec::AllowlistExecutor;
pub use crate::git_diff::GitDiffArgs;
use crate::guard::{ExecutionGuard, HARD_TIMEOUT_MS};
use crate::sandbox::{ReadRoot, ReadRootSpec, SandboxPath};
use crate::snapshot::SnapshotManager;
use crate::state::WorkspaceLedger;
use crate::task_bus::{ReportStatus, TaskBus};

mod args;
mod exec_delegate;
mod helpers;
mod patch;
mod read;
#[cfg(test)]
mod tests;

pub use args::*;
pub(crate) use helpers::{clip_chars, reject_reserved, reject_reserved_with_mode};
pub const TOOL_RESPONSE_BYTES: usize = 96 * 1024;
const MUTATION_RESPONSE_BYTES: usize = 32 * 1024;
const MAX_FILE_BYTES: u64 = 8 * 1024 * 1024;
const TRUNCATED: &str =
    "\n[output truncated at configured byte limit; narrow the requested range/subpath]";
const EXCLUDED: &[&str] = &[".git", ".mcp-trash", "target", "node_modules"];
type ToolError = Box<dyn std::error::Error + Send + Sync>;
type ToolResult<T> = Result<T, ToolError>;

#[cfg(windows)]
pub const SERVER_INSTRUCTIONS: &str = "This MCP server provides path-checked tools for a local software workspace. Start with workspace_snapshot or code_outline, then code_search and batch_read. Follow BATCH_READ_TRUNCATION JSON remaining line ranges for continuation; read-only output defaults to 96 KiB (configurable). Use git_diff for full per-file working-tree/staged/base-ref patches. Combine edits into safe_patch with verify='cargo_check' for Rust; rollback_last only undoes snapshotted patches, NOT commands. scoped_exec remains a no-shell allowlist. shell_exec is unrestricted OS shell access (PowerShell default, cmd optional), not a sandbox: obtain approval, avoid secrets in commands (logged locally), and inspect exit_code/timed_out/cancelled and the retained output tail.";

#[cfg(not(windows))]
pub const SERVER_INSTRUCTIONS: &str = "This MCP server provides path-checked tools for a local software workspace. Start with workspace_snapshot or code_outline, then code_search and batch_read. Follow BATCH_READ_TRUNCATION JSON remaining line ranges for continuation; read-only output defaults to 96 KiB (configurable). Use git_diff for full per-file working-tree/staged/base-ref patches. Combine edits into safe_patch with verify='cargo_check' for Rust; rollback_last only undoes snapshotted patches, NOT commands. scoped_exec remains a no-shell allowlist. shell_exec is unrestricted OS shell access (Linux/Unix: sh default, powershell via pwsh optional), not a sandbox: obtain approval, avoid secrets in commands (logged locally), and inspect exit_code/timed_out/cancelled and the retained output tail.";

pub const DELEGATE_INSTRUCTIONS: &str = " Delegation mode is enabled: call get_pending_task to read the active delegated task and follow its completion instructions.";

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ToolOptions {
    pub allow_shell_exec: bool,
    pub enable_delegate: bool,
    pub allow_read_image: bool,
}

pub fn tool_definitions(allow_shell_exec: bool) -> Vec<Tool> {
    tool_definitions_with_options(ToolOptions {
        allow_shell_exec,
        enable_delegate: false,
        allow_read_image: false,
    })
}

pub fn tool_definitions_with_options(options: ToolOptions) -> Vec<Tool> {
    fn definition<A: JsonSchema>(
        name: &'static str,
        description: &'static str,
        read_only: bool,
    ) -> Tool {
        let schema = schemars::schema_for!(A).to_value();
        Tool::new(
            name,
            description,
            schema
                .as_object()
                .expect("argument schema is an object")
                .clone(),
        )
        .with_annotations(
            ToolAnnotations::new()
                .read_only(read_only)
                .destructive(!read_only),
        )
    }
    static DEFINITIONS: LazyLock<Vec<Tool>> = LazyLock::new(|| {
        vec![
            definition::<WorkspaceSnapshotArgs>(
                "workspace_snapshot",
                "Read a bounded workspace tree, scoped git status/diff and recent workspace ledger.",
                true,
            ),
            definition::<CodeOutlineArgs>(
                "code_outline",
                "Read declarations in Rust, TypeScript/TSX, Python, JavaScript/JSX, Go, C/C++, C#, Java and Kotlin with 1-based source lines; no bodies. Skips .d.ts, dist and node_modules.",
                true,
            ),
            definition::<CodeSearchArgs>(
                "code_search",
                "Search workspace text by regex, optional glob/subpath and bounded context; default response cap 96 KiB, configurable via max_response_bytes.",
                true,
            ),
            definition::<BatchReadArgs>(
                "batch_read",
                "Read up to 8 targeted file fragments with 1-based inclusive line ranges. Default 96 KiB (configurable); truncation preserves complete lines and ends with BATCH_READ_TRUNCATION JSON listing every unread path, last_output_line and remaining_start_line/remaining_end_line for exact continuation.",
                true,
            ),
            definition::<GitDiffArgs>(
                "git_diff",
                "Read a unified Git diff filtered by literal workspace-relative paths. staged defaults false; optional base_ref commit, context_lines default 3, max_bytes defaults to configured 96 KiB. Includes truncation file/hunk location and an untracked-file notice; no external diff/textconv.",
                true,
            ),
            definition::<SafePatchArgs>(
                "safe_patch",
                "Apply exact-match edits to existing files or create new files with create=true (requires empty old_str, omitted expect, and non-existent target), with a recovery snapshot and unified diff; use verify='cargo_check' after Rust edits. A failed verification keeps edits for rollback_last.",
                false,
            ),
            definition::<ScopedExecArgs>(
                "scoped_exec",
                "Run a configured allowlist preset without a shell; accepts only permitted arguments and bounded execution/output.",
                false,
            ),
            definition::<ShellExecArgs>(
                "shell_exec",
                if cfg!(windows) {
                    "Execute an unrestricted shell command (NOT an OS sandbox, no rollback). command required; optional workspace-relative subpath; shell powershell (default), cmd, or sh; timeout_ms default 60000, maximum 300000. Windows UTF-8; entire process tree terminated on timeout/cancel. Returns JSON exit_code/stdout/stderr/duration_ms/timed_out/cancelled. Each stream keeps 8 KiB head + 56 KiB tail and marks omitted bytes; command/result recorded in workspace ledger."
                } else {
                    "Execute an unrestricted shell command (NOT an OS sandbox, no rollback). command required; optional workspace-relative subpath; shell sh (default) or powershell (requires pwsh); timeout_ms default 60000, maximum 300000. Linux/Unix UTF-8; entire process group terminated on timeout/cancel. Returns JSON exit_code/stdout/stderr/duration_ms/timed_out/cancelled. Each stream keeps 8 KiB head + 56 KiB tail and marks omitted bytes; command/result recorded in workspace ledger."
                },
                false,
            ),
            definition::<RollbackLastArgs>(
                "rollback_last",
                "Restore the most recent recovery snapshot or a specified snapshot_id, restoring modified files' contents and permissions and removing files created by that patch. The previous compiler check becomes stale.",
                false,
            ),
        ]
    });
    let mut tools = DEFINITIONS.clone();
    if !options.allow_shell_exec {
        // Safe-by-default: omit shell_exec entirely unless explicitly enabled.
        tools.retain(|tool| tool.name != "shell_exec");
    }
    if options.enable_delegate {
        static DELEGATE_DEFINITIONS: LazyLock<Vec<Tool>> = LazyLock::new(|| {
            let get_schema = schemars::schema_for!(GetPendingTaskArgs).to_value();
            let get_tool = Tool::new(
                "get_pending_task",
                "Read the currently pending delegated task specification, constraints, acceptance criteria and context files. Pure read-only.",
                get_schema.as_object().expect("argument schema is an object").clone(),
            )
            .with_annotations(ToolAnnotations::new().read_only(true).destructive(false));

            let report_schema = schemars::schema_for!(ReportTaskDoneArgs).to_value();
            let report_tool = Tool::new(
                "report_task_done",
                "Report completion, failure, or clarifying questions for build, test, or untemplated delegated tasks.",
                report_schema.as_object().expect("argument schema is an object").clone(),
            )
            .with_annotations(ToolAnnotations::new().read_only(false).destructive(false).idempotent(true));
            vec![get_tool, report_tool]
        });
        tools.extend(DELEGATE_DEFINITIONS.iter().cloned());
    }
    if options.allow_read_image {
        static READ_IMAGE_DEFINITION: LazyLock<Tool> = LazyLock::new(|| {
            let schema = schemars::schema_for!(ReadImageArgs).to_value();
            Tool::new(
                "read_image",
                "Read a local PNG, JPEG, WebP, or GIF image file (inside workspace root or configured @alias extra_read_roots) and return metadata plus image content. Bypasses max_response_bytes; capped by max_bytes (default 2 MiB, max 8 MiB).",
                schema
                    .as_object()
                    .expect("argument schema is an object")
                    .clone(),
            )
            .with_annotations(
                ToolAnnotations::new()
                    .read_only(true)
                    .destructive(false)
                    .idempotent(true)
                    .open_world(false),
            )
        });
        tools.push(READ_IMAGE_DEFINITION.clone());
    }
    tools
}

/// Every stateless HTTP request shares the same workspace, mutation lock and guard.
#[derive(Clone)]
pub struct McpServer {
    workspace: Arc<std::sync::RwLock<Arc<AgentTools>>>,
    guard: ExecutionGuard,
    next_call: Arc<AtomicU64>,
    allow_shell_exec: bool,
    enable_delegate: bool,
    allow_read_image: bool,
}

struct HeartbeatGuard {
    bus: Arc<TaskBus>,
    tool_name: String,
    started: std::time::Instant,
    finished: bool,
}

impl HeartbeatGuard {
    fn start(bus: Arc<TaskBus>, tool_name: String) -> Self {
        bus.on_tool_start(&tool_name);
        Self {
            bus,
            tool_name,
            started: std::time::Instant::now(),
            finished: false,
        }
    }
    fn finish(mut self, ok: bool) {
        self.finished = true;
        self.bus.on_tool_finish(
            &self.tool_name,
            ok,
            self.started.elapsed().as_millis() as u64,
        );
    }
}

impl Drop for HeartbeatGuard {
    fn drop(&mut self) {
        if !self.finished {
            self.bus.on_tool_finish(
                &self.tool_name,
                false,
                self.started.elapsed().as_millis() as u64,
            );
        }
    }
}

struct ActiveCall {
    guard: ExecutionGuard,
    id: String,
    cancel: CancellationToken,
}

impl Drop for ActiveCall {
    fn drop(&mut self) {
        // Also runs if rmcp drops the handler future; do not leak registry entries
        // or leave a detached verifier running after its HTTP call has gone away.
        self.cancel.cancel();
        self.guard.remove(&self.id);
    }
}

impl McpServer {
    pub fn new(core: AgentTools, guard: ExecutionGuard) -> Self {
        let allow_shell_exec = core.allow_shell_exec();
        let enable_delegate = core.enable_delegate();
        let allow_read_image = core.allow_read_image();
        Self {
            workspace: Arc::new(std::sync::RwLock::new(Arc::new(core))),
            guard,
            next_call: Arc::new(AtomicU64::new(1)),
            allow_shell_exec,
            enable_delegate,
            allow_read_image,
        }
    }

    pub fn from_shared(
        workspace: Arc<std::sync::RwLock<Arc<AgentTools>>>,
        guard: ExecutionGuard,
        options: ToolOptions,
    ) -> Self {
        Self {
            workspace,
            guard,
            next_call: Arc::new(AtomicU64::new(1)),
            allow_shell_exec: options.allow_shell_exec,
            enable_delegate: options.enable_delegate,
            allow_read_image: options.allow_read_image,
        }
    }

    pub fn core(&self) -> Arc<AgentTools> {
        self.workspace
            .read()
            .expect("workspace RwLock poisoned")
            .clone()
    }

    pub fn execution_guard(&self) -> ExecutionGuard {
        self.guard.clone()
    }

    /// Whether this server advertises and permits the `shell_exec` tool.
    pub fn allow_shell_exec(&self) -> bool {
        self.allow_shell_exec
    }

    /// Whether this server advertises and permits delegation task bus tools.
    pub fn enable_delegate(&self) -> bool {
        self.enable_delegate
    }

    /// Whether this server advertises and permits the `read_image` tool.
    pub fn allow_read_image(&self) -> bool {
        self.allow_read_image
    }

    pub fn tool_options(&self) -> ToolOptions {
        ToolOptions {
            allow_shell_exec: self.allow_shell_exec,
            enable_delegate: self.enable_delegate,
            allow_read_image: self.allow_read_image,
        }
    }

    pub fn task_bus(&self) -> Option<Arc<TaskBus>> {
        self.core().task_bus()
    }

    pub fn ledger_summary(&self) -> String {
        self.core().ledger_summary()
    }

    pub fn root(&self) -> PathBuf {
        self.core().root().to_path_buf()
    }

    async fn guarded_call(
        &self,
        request: CallToolRequestParams,
        client_cancel: CancellationToken,
    ) -> Result<CallToolResponse, McpError> {
        if request.name == "shell_exec" && !self.allow_shell_exec {
            return Err(McpError::new(
                ErrorCode::METHOD_NOT_FOUND,
                "shell_exec is disabled in safe mode; restart with --enable-shell-exec or set allow_shell_exec = true",
                None,
            ));
        }
        if matches!(
            request.name.as_ref(),
            "get_pending_task" | "report_task_done"
        ) && !self.enable_delegate
        {
            return Err(McpError::new(
                ErrorCode::METHOD_NOT_FOUND,
                "delegate tools are disabled; restart with --enable-delegate or set enable_delegate = true",
                None,
            ));
        }
        if request.name == "read_image" && !self.allow_read_image {
            return Err(McpError::new(
                ErrorCode::METHOD_NOT_FOUND,
                "read_image is disabled; restart with --enable-read-image or set allow_read_image = true",
                None,
            ));
        }
        if !tool_definitions_with_options(self.tool_options())
            .iter()
            .any(|tool| tool.name == request.name)
        {
            return Err(McpError::new(
                ErrorCode::METHOD_NOT_FOUND,
                "unknown tool",
                None,
            ));
        }
        let core = self.core();
        let heartbeat = core
            .task_bus()
            .map(|bus| HeartbeatGuard::start(bus, request.name.to_string()));
        // JSON-RPC request IDs can be reused by different stateless clients.
        let id = format!("tool-{}", self.next_call.fetch_add(1, Ordering::Relaxed));
        let cancel = client_cancel.child_token();
        let _active = ActiveCall {
            guard: self.guard.clone(),
            id: id.clone(),
            cancel: cancel.clone(),
        };
        let worker_cancel = cancel.clone();
        let runtime = tokio::runtime::Handle::current();
        let is_shell = request.name == "shell_exec";
        let timeout_ms = if is_shell {
            // The process deadline starts after acquiring the mutation lock.
            // Reserve cleanup time without extending other tools' 20s contract.
            request
                .arguments
                .as_ref()
                .and_then(|a| a.get("timeout_ms"))
                .and_then(|v| v.as_u64())
                .unwrap_or(60_000)
                .min(300_000)
                .saturating_add(5_000)
        } else if request.name == "report_task_done" {
            let parsed = request.arguments.clone().and_then(|a| {
                serde_json::from_value::<ReportTaskDoneArgs>(serde_json::Value::Object(a)).ok()
            });
            if let Some(args) = parsed
                && args.status == ReportStatus::Completed
                && let Some(bus) = core.task_bus()
                && let Ok(snap) = bus.get_task(&args.task_id)
                && !snap.task.acceptance_commands.is_empty()
            {
                acceptance_guard_timeout_ms(
                    snap.task.acceptance_timeout_sec,
                    snap.task.acceptance_commands.len(),
                )
            } else {
                HARD_TIMEOUT_MS
            }
        } else {
            HARD_TIMEOUT_MS
        };
        let output = self.guard.run_with_limit(id, timeout_ms, async move {
            tokio::select! {
                biased;
                _ = cancel.cancelled() => Ok(ToolOutput::text("[ERROR] execution was cancelled".to_owned())),
                output = async move {
                    // Filesystem/AST work must not block the timer or /abort on
                    // a Tokio runtime thread. Blocking I/O cancellation remains
                    // cooperative; commit's non-awaiting atomic section finishes
                    // consistently rather than being interrupted mid-rename.
                    tokio::task::spawn_blocking(move || runtime.block_on(async move {
                        if is_shell {
                            // Let the supervised process handle cancellation and
                            // persist its final audit record even if HTTP drops.
                            return dispatch_tool(core, request, worker_cancel).await;
                        }
                        tokio::select! {
                            biased;
                            _ = worker_cancel.cancelled() => Ok(ToolOutput::text("[ERROR] execution was cancelled".to_owned())),
                            output = dispatch_tool(core, request, worker_cancel.clone()) => output,
                        }
                    })).await.map_err(|_| McpError::internal_error("tool worker failed", None))?
                } => output,
            }
        }).await;
        let tool_output = match output {
            Ok(res) => res?,
            Err(error) => ToolOutput::text(format!(
                "[ERROR] {error}; inspect workspace_snapshot before retrying a mutation"
            )),
        };
        if let Some(hb) = heartbeat {
            hb.finish(!tool_output.is_error);
        }
        let result = if tool_output.is_error {
            CallToolResult::error(tool_output.content)
        } else {
            CallToolResult::success(tool_output.content)
        };
        Ok(result.into())
    }
}

struct ToolOutput {
    content: Vec<ContentBlock>,
    is_error: bool,
}

impl ToolOutput {
    fn text(text: String) -> Self {
        let is_error = text.starts_with("[ERROR]");
        Self {
            content: vec![ContentBlock::text(text)],
            is_error,
        }
    }

    fn blocks(result: ToolResult<Vec<ContentBlock>>) -> Self {
        match result {
            Ok(content) => Self {
                content,
                is_error: false,
            },
            Err(error) => Self::text(format!("[ERROR] {error}")),
        }
    }
}

fn acceptance_guard_timeout_ms(acceptance_timeout_sec: u64, cmd_count: usize) -> u64 {
    acceptance_timeout_sec
        .saturating_mul(cmd_count as u64)
        .saturating_add(30)
        .min(3600)
        .saturating_mul(1000)
}

fn arguments<A: DeserializeOwned>(arguments: Option<JsonObject>) -> Result<A, McpError> {
    serde_json::from_value(serde_json::Value::Object(arguments.unwrap_or_default()))
        .map_err(|error| McpError::invalid_params(error.to_string(), None))
}

async fn dispatch_tool(
    core: Arc<AgentTools>,
    request: CallToolRequestParams,
    cancel: CancellationToken,
) -> Result<ToolOutput, McpError> {
    let args = request.arguments;
    Ok(match request.name.as_ref() {
        "workspace_snapshot" => ToolOutput::text(
            core.bounded_read(
                core.workspace_snapshot_inner(arguments(args)?, &cancel)
                    .await,
            ),
        ),
        "code_outline" => {
            ToolOutput::text(core.bounded_read(core.code_outline_inner(arguments(args)?, &cancel)))
        }
        "code_search" => {
            ToolOutput::text(core.bounded_read(core.code_search_inner(arguments(args)?, &cancel)))
        }
        "batch_read" => {
            ToolOutput::text(core.bounded_read(core.batch_read_inner(arguments(args)?, &cancel)))
        }
        "read_image" => ToolOutput::blocks(core.read_image_inner(arguments(args)?, &cancel)),
        "git_diff" => ToolOutput::text(core.git_diff(arguments(args)?, cancel).await),
        "shell_exec" => ToolOutput::text(core.shell_exec(arguments(args)?, cancel).await),
        "safe_patch" => ToolOutput::text(core.safe_patch(arguments(args)?, cancel).await),
        "scoped_exec" => ToolOutput::text(core.scoped_exec(arguments(args)?, cancel).await),
        "rollback_last" => ToolOutput::text(core.rollback_last(arguments(args)?).await),
        "get_pending_task" => ToolOutput::text(core.get_pending_task(arguments(args)?)),
        "report_task_done" => {
            ToolOutput::text(core.report_task_done(arguments(args)?, cancel).await)
        }
        _ => {
            return Err(McpError::new(
                ErrorCode::METHOD_NOT_FOUND,
                "unknown tool",
                None,
            ));
        }
    })
}

impl ServerHandler for McpServer {
    fn get_info(&self) -> ServerConfig {
        let mut instructions = if self.allow_shell_exec {
            format!("{SERVER_INSTRUCTIONS} [full mode: shell_exec enabled]")
        } else {
            format!("{SERVER_INSTRUCTIONS} [safe mode: shell_exec disabled]")
        };
        if self.enable_delegate {
            instructions.push_str(DELEGATE_INSTRUCTIONS);
        }
        let core = self.core();
        if core.is_unrestricted() {
            instructions.push_str(
                " [unrestricted_fs enabled: absolute and cross-directory paths are allowed; allowlist.toml and secret.key remain protected]",
            );
        }
        let aliases = core.read_root_aliases();
        if !aliases.is_empty() {
            instructions.push_str(&format!(
                " [extra_read_roots (read_image only): {}]",
                aliases.join(", ")
            ));
        }
        ServerConfig::new(ServerCapabilities::builder().enable_tools().build())
            .with_protocol_version(ProtocolVersion::V_2025_11_25)
            .with_server_info(Implementation::new("gemlatch", env!("CARGO_PKG_VERSION")))
            .with_instructions(instructions)
    }

    fn supported_protocol_versions(&self) -> Cow<'static, [ProtocolVersion]> {
        Cow::Owned(vec![
            ProtocolVersion::V_2025_11_25,
            ProtocolVersion::V_2025_03_26,
        ])
    }

    async fn list_tools(
        &self,
        _: Option<PaginatedRequestParams>,
        _: RequestContext<RoleServer>,
    ) -> Result<ListToolsResult, McpError> {
        Ok(ListToolsResult::with_all_items(
            tool_definitions_with_options(self.tool_options()),
        ))
    }

    fn get_tool(&self, name: &str) -> Option<Tool> {
        tool_definitions_with_options(self.tool_options())
            .into_iter()
            .find(|tool| tool.name == name)
    }

    async fn call_tool(
        &self,
        request: CallToolRequestParams,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResponse, McpError> {
        self.guarded_call(request, context.ct).await
    }
}

/// Transport-independent B-2 core. B-3 can share one instance for all MCP calls.
/// The mutation lock spans patch -> verify -> ledger and also serializes exec /
/// rollback. Each file is replaced atomically; a failed batch compensates all
/// files it already replaced. Snapshots remain available after a process crash.
pub struct AgentTools {
    sandbox: SandboxPath,
    snapshots: SnapshotManager,
    executor: AllowlistExecutor,
    response_bytes: usize,
    ledger: Mutex<WorkspaceLedger>,
    mutation: tokio::sync::Mutex<()>,
    allow_shell_exec: bool,
    enable_delegate: bool,
    allow_read_image: bool,
    task_bus: Option<Arc<TaskBus>>,
}

impl AgentTools {
    pub fn new(root: impl AsRef<Path>, allowlist: impl AsRef<Path>) -> ToolResult<Self> {
        Self::new_with_options(root, allowlist, false, Vec::new())
    }

    pub fn new_with_options(
        root: impl AsRef<Path>,
        allowlist: impl AsRef<Path>,
        cli_unrestricted_fs: bool,
        protected_paths: Vec<PathBuf>,
    ) -> ToolResult<Self> {
        Self::new_with_read_options(
            root,
            allowlist,
            cli_unrestricted_fs,
            protected_paths,
            Vec::new(),
            false,
        )
    }

    pub fn new_with_read_options(
        root: impl AsRef<Path>,
        allowlist: impl AsRef<Path>,
        cli_unrestricted_fs: bool,
        protected_paths: Vec<PathBuf>,
        cli_read_roots: Vec<ReadRootSpec>,
        allow_broad_read_root: bool,
    ) -> ToolResult<Self> {
        let root = root.as_ref();
        // Fail closed before the caller can expose any tool endpoint.
        let executor =
            AllowlistExecutor::load_with_unrestricted(root, allowlist, cli_unrestricted_fs)?;
        let unrestricted = cli_unrestricted_fs || executor.allow_unrestricted_fs();
        let mut combined_read_roots = executor.extra_read_roots().to_vec();
        combined_read_roots.extend(cli_read_roots);
        let sandbox = SandboxPath::new(root)?
            .with_unrestricted(unrestricted)
            .with_allow_broad_read_root(allow_broad_read_root)
            .with_protected_paths(protected_paths.clone())
            .with_read_roots(combined_read_roots)?;
        let snapshots = SnapshotManager::with_sandbox(sandbox.clone());
        let ledger = WorkspaceLedger::load(root)?
            .with_unrestricted(unrestricted)
            .with_protected_paths(protected_paths);
        let allow_shell_exec = executor.allow_shell_exec();
        let enable_delegate = executor.enable_delegate();
        let allow_read_image = executor.allow_read_image();
        Ok(Self {
            sandbox,
            snapshots,
            response_bytes: executor.max_response_bytes(),
            executor,
            ledger: Mutex::new(ledger),
            mutation: tokio::sync::Mutex::new(()),
            allow_shell_exec,
            enable_delegate,
            allow_read_image,
            task_bus: if enable_delegate {
                Some(Arc::new(
                    TaskBus::load(root)?.with_unrestricted(unrestricted),
                ))
            } else {
                None
            },
        })
    }

    pub fn is_unrestricted(&self) -> bool {
        self.sandbox.is_unrestricted()
    }

    pub fn mutation_lock(&self) -> &tokio::sync::Mutex<()> {
        &self.mutation
    }

    pub fn allow_shell_exec(&self) -> bool {
        self.allow_shell_exec
    }

    pub fn with_shell_exec(mut self, enabled: bool) -> Self {
        self.allow_shell_exec = enabled;
        self
    }

    pub fn enable_delegate(&self) -> bool {
        self.enable_delegate
    }

    pub fn allow_read_image(&self) -> bool {
        self.allow_read_image
    }

    pub fn with_read_image(mut self, enabled: bool) -> Self {
        self.allow_read_image = enabled;
        self
    }

    pub fn read_roots(&self) -> &[ReadRoot] {
        self.sandbox.read_roots()
    }

    pub fn protected_paths(&self) -> &[PathBuf] {
        self.sandbox.protected_paths()
    }

    pub fn read_root_aliases(&self) -> Vec<String> {
        self.sandbox.read_root_aliases()
    }

    pub fn with_delegate(mut self, enabled: bool) -> ToolResult<Self> {
        self.enable_delegate = enabled;
        if enabled && self.task_bus.is_none() {
            self.task_bus = Some(Arc::new(
                TaskBus::load(self.sandbox.root())?
                    .with_unrestricted(self.sandbox.is_unrestricted()),
            ));
        } else if !enabled {
            self.task_bus = None;
        }
        Ok(self)
    }

    pub fn task_bus(&self) -> Option<Arc<TaskBus>> {
        self.task_bus.clone()
    }

    pub fn ledger_summary(&self) -> String {
        self.ledger
            .lock()
            .map(|ledger| ledger.render_summary())
            .unwrap_or_else(|_| "[WORKSPACE LEDGER]\n(unavailable)\n".to_owned())
    }

    pub fn root(&self) -> &Path {
        self.sandbox.root()
    }
}
