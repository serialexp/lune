//! The mahina launcher for Zed: `mahina lsp` for the language server (doc 74
//! §13.2) and `mahina dap` for the debugger (doc 86 §8.3). Highlighting,
//! brackets, outline and indents are Tree-sitter queries; everything else is
//! one of the two servers, both found the same way.

use zed_extension_api::{
    self as zed,
    serde_json::{self, Map, Value},
    settings::LspSettings,
    DebugAdapterBinary, DebugConfig, DebugRequest, DebugScenario, DebugTaskDefinition,
    LanguageServerId, Result, StartDebuggingRequestArguments,
    StartDebuggingRequestArgumentsRequest, TaskTemplate, TcpArguments, TcpArgumentsTemplate,
    Worktree,
};

/// The debug adapter's and the locator's name (`extension.toml`).
const DAP: &str = "mahina";
/// The language server's name, whose settings also say where `mahina` is.
const LSP: &str = "mahina";

struct MahinaExtension;

/// The `mahina` binary: `lsp.mahina.binary.path` in Zed's settings, else the
/// one on PATH.
fn mahina_binary(worktree: &Worktree) -> Result<String> {
    let settings = LspSettings::for_worktree(LSP, worktree).ok();
    if let Some(path) = settings.and_then(|s| s.binary).and_then(|b| b.path) {
        return Ok(path);
    }
    worktree.which("mahina").ok_or_else(|| {
        "`mahina` was not found on PATH; install the CLI (`just cli`) or set \
         `lsp.mahina.binary.path` in Zed's settings"
            .to_string()
    })
}

/// Launch or attach, from a configuration's `request`. A launch runs the
/// script in `mahina dap`; an attach connects to a host program that
/// embeds mahina and listens for a debugger (doc 86 §9.4). A configuration
/// without `request` is a launch.
fn request_kind(config: &Value) -> Result<StartDebuggingRequestArgumentsRequest> {
    match config.get("request").and_then(Value::as_str) {
        None | Some("launch") => Ok(StartDebuggingRequestArgumentsRequest::Launch),
        Some("attach") => Ok(StartDebuggingRequestArgumentsRequest::Attach),
        Some(other) => Err(format!("mahina: unknown request {other:?}; use \"launch\" or \"attach\"")),
    }
}

/// 127.0.0.1, as Zed packs an IPv4 address (`Ipv4Addr::to_bits`): where a
/// host's debug listener binds (`mh_debug_attach_tcp`).
const LOCALHOST: u32 = 0x7f00_0001;

/// The host's listener, from an attach configuration's `tcp_connection`.
fn attach_connection(tcp: Option<TcpArgumentsTemplate>) -> Result<TcpArguments> {
    let missing = "mahina: an attach configuration names the host program's debug port: \
                   \"tcp_connection\": { \"port\": N }";
    let tcp = tcp.ok_or_else(|| missing.to_string())?;
    let port = tcp.port.ok_or_else(|| missing.to_string())?;
    Ok(TcpArguments { port, host: tcp.host.unwrap_or(LOCALHOST), timeout: tcp.timeout })
}

/// An attach configuration: the host owns the program, so only
/// `stopOnEntry` (the next function entry stops) is the debugger's.
fn attach_config(stop_on_entry: bool) -> Value {
    let mut config = Map::new();
    config.insert("request".into(), "attach".into());
    if stop_on_entry {
        config.insert("stopOnEntry".into(), true.into());
    }
    Value::Object(config)
}

fn env_object(envs: &[(String, String)]) -> Map<String, Value> {
    envs.iter().map(|(k, v)| (k.clone(), Value::String(v.clone()))).collect()
}

/// A launch configuration for `program`.
fn launch_config(program: &str, args: &[String], cwd: Option<&str>, envs: &[(String, String)], stop_on_entry: bool) -> Value {
    let mut config = Map::new();
    config.insert("request".into(), "launch".into());
    config.insert("program".into(), program.into());
    config.insert("args".into(), args.iter().map(|a| Value::String(a.clone())).collect());
    if let Some(cwd) = cwd {
        config.insert("cwd".into(), cwd.into());
    }
    if !envs.is_empty() {
        config.insert("env".into(), Value::Object(env_object(envs)));
    }
    if stop_on_entry {
        config.insert("stopOnEntry".into(), true.into());
    }
    Value::Object(config)
}

/// Whether a task runs a script with `mahina`, and if so the script and its
/// arguments: `mahina <script> [args...]`, the script a `.mah` or `.lua`
/// file. Subcommands (`mahina fmt`, `lsp`, ...) and flags are not runs to
/// debug.
fn script_run(task: &TaskTemplate) -> Option<(&str, &[String])> {
    let name = task.command.rsplit(['/', '\\']).next()?;
    if name != "mahina" && name != "mahina.exe" {
        return None;
    }
    let (script, rest) = task.args.split_first()?;
    let is_script = script.ends_with(".mah") || script.ends_with(".lua") || script.contains("$ZED_FILE");
    if script.starts_with('-') || !is_script {
        return None;
    }
    Some((script.as_str(), rest))
}

impl zed::Extension for MahinaExtension {
    fn new() -> Self {
        MahinaExtension
    }

    fn language_server_command(
        &mut self,
        language_server_id: &LanguageServerId,
        worktree: &zed::Worktree,
    ) -> Result<zed::Command> {
        // `lsp.mahina.binary.path` / `.arguments` in Zed's settings win.
        let settings = LspSettings::for_worktree(language_server_id.as_ref(), worktree).ok();
        let configured = settings.as_ref().and_then(|s| s.binary.as_ref());
        let command = match configured.and_then(|b| b.path.clone()) {
            Some(path) => path,
            None => mahina_binary(worktree)?,
        };
        let args = configured
            .and_then(|b| b.arguments.clone())
            .unwrap_or_else(|| vec!["lsp".to_string()]);

        Ok(zed::Command {
            command,
            args,
            env: worktree.shell_env(),
        })
    }

    /// `lsp.mahina.initialization_options` in Zed's settings: the tables of
    /// `mahina.toml` as JSON, overriding it in every folder (doc 74 §7.4).
    fn language_server_initialization_options(
        &mut self,
        language_server_id: &LanguageServerId,
        worktree: &zed::Worktree,
    ) -> Result<Option<zed::serde_json::Value>> {
        Ok(LspSettings::for_worktree(language_server_id.as_ref(), worktree)
            .ok()
            .and_then(|s| s.initialization_options))
    }

    /// A launch is `mahina dap` over stdio. The program runs inside the
    /// adapter, so the configuration's `env` and `cwd` become the adapter
    /// process's. An attach is a connection to the host program's listener,
    /// with no process to start.
    fn get_dap_binary(
        &mut self,
        adapter_name: String,
        config: DebugTaskDefinition,
        user_provided_debug_adapter_path: Option<String>,
        worktree: &Worktree,
    ) -> Result<DebugAdapterBinary, String> {
        if adapter_name != DAP {
            return Err(format!("mahina: no debug adapter named {adapter_name:?}"));
        }
        let parsed: Value = serde_json::from_str(&config.config)
            .map_err(|e| format!("mahina: the debug configuration is not JSON: {e}"))?;
        if !parsed.is_object() {
            return Err("mahina: the debug configuration must be an object".to_string());
        }
        let request = request_kind(&parsed)?;
        if let StartDebuggingRequestArgumentsRequest::Attach = request {
            return Ok(DebugAdapterBinary {
                command: None,
                arguments: Vec::new(),
                envs: Vec::new(),
                cwd: None,
                connection: Some(attach_connection(config.tcp_connection)?),
                request_args: StartDebuggingRequestArguments { configuration: config.config, request },
            });
        }
        if config.tcp_connection.is_some() {
            return Err("mahina: a launch runs `mahina dap` over stdio; remove `tcp_connection`, \
                        or use \"request\": \"attach\" to connect to a host program"
                .to_string());
        }
        let command = match user_provided_debug_adapter_path {
            Some(path) => path,
            None => mahina_binary(worktree)?,
        };
        let mut envs = worktree.shell_env();
        if let Some(extra) = parsed.get("env").and_then(Value::as_object) {
            for (k, v) in extra {
                let Some(v) = v.as_str() else {
                    return Err(format!("mahina: `env.{k}` must be a string"));
                };
                envs.retain(|(name, _)| name != k);
                envs.push((k.clone(), v.to_string()));
            }
        }
        let cwd = parsed
            .get("cwd")
            .and_then(Value::as_str)
            .map(str::to_string)
            .unwrap_or_else(|| worktree.root_path());
        Ok(DebugAdapterBinary {
            command: Some(command),
            arguments: vec!["dap".to_string()],
            envs,
            cwd: Some(cwd),
            connection: None,
            request_args: StartDebuggingRequestArguments {
                configuration: config.config,
                request,
            },
        })
    }

    fn dap_request_kind(
        &mut self,
        adapter_name: String,
        config: Value,
    ) -> Result<StartDebuggingRequestArgumentsRequest, String> {
        if adapter_name != DAP {
            return Err(format!("mahina: no debug adapter named {adapter_name:?}"));
        }
        request_kind(&config)
    }

    /// The new-session dialog's launch of a program, or attach, as a mahina
    /// scenario. An attach is by port, not by process: the scenario's
    /// `tcp_connection` has none until one is set (`get_dap_binary` says so).
    fn dap_config_to_scenario(&mut self, config: DebugConfig) -> Result<DebugScenario, String> {
        let launch = match config.request {
            DebugRequest::Launch(launch) => launch,
            DebugRequest::Attach(_) => {
                return Ok(DebugScenario {
                    label: config.label,
                    adapter: config.adapter,
                    build: None,
                    config: attach_config(config.stop_on_entry.unwrap_or(false)).to_string(),
                    tcp_connection: Some(TcpArgumentsTemplate { port: None, host: None, timeout: None }),
                })
            }
        };
        let body = launch_config(
            &launch.program,
            &launch.args,
            launch.cwd.as_deref(),
            &launch.envs,
            config.stop_on_entry.unwrap_or(false),
        );
        Ok(DebugScenario {
            label: config.label,
            adapter: config.adapter,
            build: None,
            config: body.to_string(),
            tcp_connection: None,
        })
    }

    /// A task that runs a script with `mahina` (the "mahina: run" task, or a
    /// user's own) becomes a session that debugs the same script, with no
    /// build step.
    fn dap_locator_create_scenario(
        &mut self,
        locator_name: String,
        build_task: TaskTemplate,
        resolved_label: String,
        debug_adapter_name: String,
    ) -> Option<DebugScenario> {
        if locator_name != DAP || debug_adapter_name != DAP {
            return None;
        }
        let (script, args) = script_run(&build_task)?;
        let body = launch_config(script, args, build_task.cwd.as_deref(), &build_task.env, false);
        Some(DebugScenario {
            label: resolved_label,
            adapter: debug_adapter_name,
            build: None,
            config: body.to_string(),
            tcp_connection: None,
        })
    }
}

zed::register_extension!(MahinaExtension);

#[cfg(test)]
mod tests {
    use super::*;

    fn task(command: &str, args: &[&str]) -> TaskTemplate {
        TaskTemplate {
            label: "t".into(),
            command: command.into(),
            args: args.iter().map(|a| a.to_string()).collect(),
            env: vec![("A".into(), "1".into())],
            cwd: Some("/w".into()),
        }
    }

    #[test]
    fn a_configuration_without_request_launches() {
        let launch = |v: Value| matches!(request_kind(&v), Ok(StartDebuggingRequestArgumentsRequest::Launch));
        assert!(launch(serde_json::json!({ "program": "a.mah" })));
        assert!(launch(serde_json::json!({ "request": "launch" })));
        assert!(matches!(
            request_kind(&serde_json::json!({ "request": "attach" })),
            Ok(StartDebuggingRequestArgumentsRequest::Attach)
        ));
        assert!(request_kind(&serde_json::json!({ "request": "frobnicate" })).is_err());
    }

    #[test]
    fn an_attach_connects_to_the_hosts_port() {
        let tcp = |port, host| Some(TcpArgumentsTemplate { port, host, timeout: Some(5000) });
        let c = attach_connection(tcp(Some(4711), None)).unwrap();
        assert_eq!((c.port, c.host, c.timeout), (4711, u32::from(std::net::Ipv4Addr::LOCALHOST), Some(5000)));
        let other = u32::from(std::net::Ipv4Addr::new(10, 0, 0, 2));
        assert_eq!(attach_connection(tcp(Some(1), Some(other))).unwrap().host, other);
        // No port, or no `tcp_connection` at all, is the configuration's error.
        assert!(attach_connection(tcp(None, None)).unwrap_err().contains("\"port\""));
        assert!(attach_connection(None).is_err());
        assert_eq!(attach_config(true), serde_json::json!({ "request": "attach", "stopOnEntry": true }));
        assert_eq!(attach_config(false), serde_json::json!({ "request": "attach" }));
    }

    #[test]
    fn only_a_script_run_is_located() {
        let t = task("mahina", &["$ZED_FILE", "x"]);
        let (script, rest) = script_run(&t).unwrap();
        assert_eq!(script, "$ZED_FILE");
        assert_eq!(rest, ["x".to_string()]);
        assert!(script_run(&task("/usr/local/bin/mahina", &["main.mah"])).is_some());
        assert!(script_run(&task("mahina", &["fmt", "a.mah"])).is_none());
        assert!(script_run(&task("mahina", &["--trace", "a.mah"])).is_none());
        assert!(script_run(&task("mahina", &[])).is_none());
        assert!(script_run(&task("lua", &["a.lua"])).is_none());
    }

    #[test]
    fn a_launch_configuration_carries_what_mahina_dap_reads() {
        let v = launch_config("a.mah", &["1".into()], Some("/w"), &[("A".into(), "1".into())], true);
        assert_eq!(
            v,
            serde_json::json!({
                "request": "launch",
                "program": "a.mah",
                "args": ["1"],
                "cwd": "/w",
                "env": { "A": "1" },
                "stopOnEntry": true,
            })
        );
        let bare = launch_config("a.mah", &[], None, &[], false);
        assert_eq!(bare, serde_json::json!({ "request": "launch", "program": "a.mah", "args": [] }));
    }
}
