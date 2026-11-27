mod acp;
mod complete;
mod git_credential;
mod headless;
mod listen;
#[cfg(unix)]
mod muon;
mod render;
mod replay;
mod tui;
mod ws;

use anyhow::{Context, Result};
use clap::Parser;
use frog_engine::config::{Config, ToolMode};
use frog_engine::protocol::Event;
use frog_engine::session;
use frog_engine::{Mode, Options};
use std::io::Read;

#[derive(Parser)]
#[command(
    name = "frog",
    version,
    about = "A local-first coding agent for your terminal",
    after_help = "Commands: frog login · frog logout · frog account · frog setup [MODEL] · frog memory · frog approvals"
)]
struct Cli {
    /// Initial prompt. With -p, run it non-interactively and exit.
    prompt: Vec<String>,
    /// Print mode: run the prompt (or stdin) and exit.
    #[arg(short, long)]
    print: bool,
    /// JSON output: with -p, every engine event as a JSON line; with --sessions or --models, a JSON array.
    #[arg(long)]
    json: bool,
    /// Speak the engine protocol over stdio (Op JSON lines in, Event JSON lines out).
    #[arg(long, conflicts_with = "print")]
    serve: bool,
    /// Serve a muon node's launcher intents: agent:frog on muon-agentd's bus and MCP server
    /// (muon docs/ecosystem.md, "launcher intent"). Runs until the bus closes.
    #[arg(long, conflicts_with_all = ["print", "serve", "acp", "listen"])]
    muon: bool,
    /// With --serve: speak it over a websocket on ADDR (e.g. 127.0.0.1:7070) instead of stdio,
    /// one peer at a time, with `GET /health` on the same port. For Frog Cloud's gateway.
    /// Beyond loopback it needs FROG_SERVE_WS_TOKEN, which every peer must present.
    #[arg(long, value_name = "ADDR", requires = "serve")]
    serve_ws: Option<String>,
    /// With --serve-ws: session store root (default: frog's data dir).
    #[arg(long, value_name = "DIR")]
    store: Option<std::path::PathBuf>,
    /// Git's credentials come from GET <URL>/internal/git-credential, never from disk.
    #[arg(long, value_name = "URL")]
    git_credential_gateway: Option<String>,
    /// Answer one turn per HTTP request on ADDR (e.g. a Tailscale IP:8915): POST /v1/turn,
    /// GET /v1/session/<id>/answer, GET /v1/health. Needs FROG_LISTEN_TOKEN (the bearer token).
    #[arg(long, value_name = "ADDR", conflicts_with_all = ["print", "serve", "acp"])]
    listen: Option<String>,
    /// With --serve: the client can answer MCP elicitations and host MCP Apps.
    #[arg(long, requires = "serve", hide = true)]
    rich: bool,
    /// Profile name from config.toml, or provider/model (e.g. local/qwen3-4b, cloud/glm-5.3-flash, ollama/qwen3, anthropic/claude-sonnet-5)
    #[arg(short, long)]
    model: Option<String>,
    /// Load an alternate config file (useful for isolated setups and testing).
    #[arg(long)]
    config: Option<std::path::PathBuf>,
    /// Override the provider's base URL.
    #[arg(long)]
    base_url: Option<String>,
    /// Continue the most recent session in this directory.
    #[arg(short = 'c', long = "continue")]
    cont: bool,
    /// Resume a session by id.
    #[arg(short, long, conflicts_with = "cont")]
    resume: Option<String>,
    /// With `--resume`: if another frog process holds the session, wait up to this many
    /// seconds for it to exit, then fail rather than start a new session.
    #[arg(long, value_name = "SECS", requires = "resume")]
    wait_lock: Option<u64>,
    /// Fork a session into a new one and continue there: `<id>`, or `<id>@<turn>` to cut right after that turn.
    #[arg(long, conflicts_with_all = ["cont", "resume"])]
    fork: Option<String>,
    /// Confine file writes (including shell commands, on macOS) to the working directory.
    #[arg(long)]
    sandbox: bool,
    /// Speak the Agent Client Protocol on stdio, for editors (Zed, JetBrains, Neovim).
    #[arg(long, conflicts_with_all = ["print", "serve"])]
    acp: bool,
    /// Don't sandbox shell commands; every command asks instead (unless allowed or --yolo).
    #[arg(long)]
    no_shell_sandbox: bool,
    /// This session is an agent's (the app passes it for `StartSession`): its shell commands
    /// reach only the `[egress]` allow-list unless `workers_deny_by_default = false`.
    #[arg(long)]
    worker: bool,
    /// Measure each turn's energy from the Mac's power sensor, and report it with the turn.
    #[arg(long)]
    energy: bool,
    /// Hold this Mac's draw above idle to an average of this many watts while local models run.
    #[arg(long, value_name = "WATTS")]
    power_limit: Option<f64>,
    /// A plain chat, not tied to a project: no file or shell tools.
    #[arg(long)]
    chat: bool,
    /// With --chat: an always-on companion that acts by starting and checking on other
    /// sessions, never by moving into a folder (no UseFolder).
    #[arg(long, requires = "chat")]
    companion: bool,
    /// List the Agent Skills this folder sees (with --json for JSON).
    #[arg(long)]
    skills: bool,
    /// Let the agent see and drive macOS apps (computer use, via the frog-desktop sidecar).
    #[arg(long)]
    computer_use: bool,
    /// Undo a turn and everything after it: restore the files frog edited and branch the
    /// conversation from just before `<id>@<turn>`. With --json, print the result and exit.
    #[arg(long, value_name = "ID@TURN", conflicts_with_all = ["cont", "resume", "fork"])]
    rewind: Option<String>,
    /// Create N worktrees for parallel attempts, all starting from the current working tree
    /// (uncommitted changes included). Prints {"base", "dirs"} as JSON.
    #[arg(long, value_name = "N")]
    attempts: Option<usize>,
    /// Apply an attempt worktree's changes (since --base) to this working tree. Prints the files.
    #[arg(long, value_name = "DIR", requires = "base")]
    apply_attempt: Option<std::path::PathBuf>,
    /// The attempts' base commit (from --attempts).
    #[arg(long)]
    base: Option<String>,
    /// Remove attempt worktrees.
    #[arg(long, value_name = "DIR")]
    discard_attempt: Vec<std::path::PathBuf>,
    /// Play a recorded session (id or .jsonl path) over the serve protocol, for UI work.
    #[arg(long, value_name = "SESSION")]
    replay: Option<String>,
    /// Replay speed multiplier.
    #[arg(long, default_value_t = 2.0, requires = "replay")]
    speed: f64,
    /// During replay, stop at each edit or command for a permission answer.
    #[arg(long, requires = "replay")]
    replay_ask: bool,
    /// With --sessions: every folder's sessions, not just this directory's.
    #[arg(long, requires = "sessions")]
    all: bool,
    /// Name a session that isn't open: --rename <ID> <TITLE>.
    #[arg(long, num_args = 2, value_names = ["ID", "TITLE"])]
    rename: Option<Vec<String>>,
    /// List sessions started in this directory and exit.
    #[arg(long)]
    sessions: bool,
    /// With --sessions: only these session ids (comma-separated). Refreshes just those logs
    /// instead of walking the store.
    #[arg(long, requires = "sessions", value_delimiter = ',')]
    ids: Vec<String>,
    /// Today's delegation roll-up (docs/design/delegation.md) across this directory's
    /// (or --all) sessions, from their logs, and exit.
    #[arg(long, requires = "sessions")]
    digest: bool,
    /// Draw this directory's sessions and their forks as a diagram (JSON with --json) and exit.
    #[arg(long)]
    session_tree: bool,
    /// Connect the configured MCP servers (config.toml and ./.mcp.json), list their tools, and
    /// exit (JSON with --json). A server that wants a sign-in is reported, never signed in:
    /// connecting doesn't open a browser.
    #[arg(long)]
    mcp: bool,
    /// What the agent knows and can do here, for the app's Customize pages: skills,
    /// connections, rules and memory, with what each adds to a turn, its use and whether it's
    /// on (docs/customize-api.md). JSON with --json; then exit.
    #[arg(long)]
    customize: bool,
    /// Make one Customize change (JSON, docs/customize-api.md), print the snapshot after it
    /// (JSON with --json), and exit.
    #[arg(long, value_name = "CHANGE")]
    customize_change: Option<String>,
    /// With --customize or --customize-change: don't connect MCP servers (fast, but no tools).
    #[arg(long)]
    no_connect: bool,
    /// Sign in to a configured MCP server in the browser, then exit. This is what the app's
    /// "Sign in" button runs; it's the only frog command that opens a browser for MCP.
    #[arg(long, value_name = "SERVER")]
    mcp_signin: Option<String>,
    /// Read Mermaid from stdin, lay it out, and print the diagram (JSON with --json) and exit.
    #[arg(long)]
    mermaid: bool,
    /// Map this project's (or a subdirectory's) structure from its code and print it (JSON with
    /// --json) and exit.
    #[arg(long, value_name = "DIR", num_args = 0..=1, default_missing_value = ".")]
    map: Option<String>,
    /// List available models (configured profiles and installed ollama models) and exit.
    #[arg(long)]
    models: bool,
    /// List providers (presets and servers you added) and whether each is connected, and exit.
    #[arg(long)]
    providers: bool,
    /// List every model the connected providers offer, and which are on, and exit.
    #[arg(long)]
    catalog: bool,
    /// With --catalog: fetch fresh lists instead of using cached ones.
    #[arg(long, requires = "catalog")]
    refresh: bool,
    /// Show these provider/model specs in the model list.
    #[arg(long, value_name = "SPEC", num_args = 1..)]
    enable_model: Vec<String>,
    /// Stop showing these specs in the model list.
    #[arg(long, value_name = "SPEC", num_args = 1..)]
    disable_model: Vec<String>,
    /// Store a provider's API key in the Keychain, read from stdin (empty removes it). Web
    /// search keys go here too: brave, exa, tavily.
    #[arg(long, value_name = "PROVIDER")]
    set_key: Option<String>,
    /// Add a server as a provider: --add-provider <ID> <URL> (e.g. gpu http://box:11434).
    #[arg(long, num_args = 2, value_names = ["ID", "URL"])]
    add_provider: Option<Vec<String>>,
    /// With --add-provider: "ollama" or "openai" (any OpenAI-compatible server; the default).
    #[arg(long, requires = "add_provider", default_value = "openai")]
    provider_kind: String,
    /// With --add-provider: a display name.
    #[arg(long, requires = "add_provider")]
    provider_name: Option<String>,
    /// Remove a server you added.
    #[arg(long, value_name = "ID")]
    remove_provider: Option<String>,
    /// What frog found on this Mac for this folder (instruction files, skills, rules, keys in the
    /// environment, Claude Code's MCP servers), as JSON with --json, and exit.
    #[arg(long)]
    setup: bool,
    /// Read Claude Code's MCP servers (from ~/.claude.json): on or off; then exit.
    #[arg(long, value_name = "ON|OFF")]
    use_claude_mcp: Option<String>,
    /// Whether this folder's code may go to cloud models: allow, deny (keep it on your
    /// devices), or ask (forget the answer). Without a value, print the answer; then exit.
    #[arg(long, value_name = "ANSWER", num_args = 0..=1, default_missing_value = "")]
    cloud_policy: Option<String>,
    /// With --serve-ws: ask the peer for permission (Op::Permission) instead of denying.
    #[arg(long, value_name = "ID", num_args = 0..=1, default_missing_value = "")]
    ask: Option<String>,
    /// Never ask for permission.
    #[arg(long)]
    yolo: bool,
    /// Allow file edits without asking.
    #[arg(long)]
    accept_edits: bool,
    /// Auto mode: a local classifier approves steps that plainly serve your request.
    #[arg(long, conflicts_with_all = ["yolo", "accept_edits"])]
    auto: bool,
    /// Permission mode: default (ask), accept-edits, auto (the default for new sessions) or yolo.
    #[arg(long, value_name = "MODE", value_parser = ["default", "accept-edits", "auto", "yolo"],
          conflicts_with_all = ["yolo", "accept_edits", "auto"])]
    mode: Option<String>,
    /// Describe tools in the prompt instead of using native tool calling.
    #[arg(long, conflicts_with = "tool_mode")]
    text_tools: bool,
    /// How tool calls are made: auto (profile the model), native, text, or json (grammar-constrained).
    #[arg(long, value_parser = ["auto", "native", "text", "json"])]
    tool_mode: Option<String>,
    /// Profile the model's tool-calling abilities, print them, cache them, and exit.
    #[arg(long)]
    probe: bool,
}

/// `frog approvals`: who decided what since `--since` (default 24h): the classifier,
/// the second pass, the chief, or the user.
fn approvals(args: &[String]) -> Result<bool> {
    let mut since = "24h".to_string();
    let mut json = false;
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--json" => json = true,
            "--since" => since = it.next().cloned().unwrap_or_default(),
            s if s.starts_with("--since=") => since = s["--since=".len()..].to_string(),
            other => anyhow::bail!("frog approvals [--since 24h] [--json]: unexpected `{other}`"),
        }
    }
    let secs = parse_span(&since).ok_or_else(|| {
        anyhow::anyhow!("--since takes a span like 24h, 90m, 7d or 3600s, not `{since}`")
    })?;
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    let counts = frog_engine::digest::rollup(
        &frog_engine::session::default_dir(),
        now_ms - (secs as i64) * 1000,
    );
    if json {
        println!("{}", serde_json::to_string(&counts)?);
    } else {
        println!("{}", counts.render(&format!("in the last {since}")));
    }
    Ok(true)
}

/// `24h`, `90m`, `7d`, `3600s` or bare seconds, as seconds.
fn parse_span(s: &str) -> Option<u64> {
    let s = s.trim();
    let (n, unit) = match s.char_indices().find(|(_, c)| !c.is_ascii_digit()) {
        Some((i, _)) => (&s[..i], &s[i..]),
        None => (s, "s"),
    };
    let n: u64 = n.parse().ok()?;
    let mult = match unit {
        "s" => 1,
        "m" => 60,
        "h" => 3600,
        "d" => 86_400,
        _ => return None,
    };
    Some(n * mult)
}

/// `frog login [--google]`: sign in to Frog Cloud in the browser and save this machine's key.
async fn login(args: &[String]) -> Result<bool> {
    use frog_engine::{cloud_login, providers};
    let provider = if args.iter().any(|a| a == "--google") {
        "google"
    } else {
        "github"
    };
    let origin = providers::CLOUD_ORIGIN;
    let browser: frog_engine::mcp_oauth::Browser = std::sync::Arc::new(|url: String| {
        let opener = if cfg!(target_os = "macos") {
            "open"
        } else {
            "xdg-open"
        };
        let opened = std::process::Command::new(opener)
            .arg(&url)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .is_ok_and(|s| s.success());
        if !opened {
            eprintln!("open this to sign in:\n  {url}");
        }
    });
    eprintln!("signing in to Frog Cloud with {provider} in your browser…");
    eprintln!("waiting for the browser (up to 3 minutes; ctrl-c to cancel)");
    let http = reqwest::Client::new();
    let device = cloud_login::device_name();
    let key = cloud_login::sign_in(
        &http,
        origin,
        provider,
        &device,
        browser,
        cloud_login::TIMEOUT,
    )
    .await?;
    if let Err(e) = providers::set_key(providers::CLOUD, &key) {
        // No Keychain here (Linux): the key is still yours, it just lives in the environment.
        eprintln!("{e:#}\nsigned in; set this in your shell instead:\n  export FROG_API_KEY={key}");
        return Ok(true);
    }
    println!("signed in to Frog Cloud as \"{device}\"; the key is in the Keychain");
    if std::env::var("FROG_API_KEY").is_ok() {
        println!("  FROG_API_KEY is set in this shell and wins over the saved key");
    }
    println!(
        "  run frog in a project to start (Frog Cloud is billed per token; local models stay free)"
    );
    Ok(true)
}

/// `frog logout`: remove the saved Frog Cloud key.
fn logout() -> Result<bool> {
    use frog_engine::cloud_login::{self, Logout};
    use frog_engine::providers;
    let done = cloud_login::logout(&providers::cloud_key_saved, &|| {
        providers::set_key(providers::CLOUD, "")
    })?;
    match done {
        Logout::Removed => println!("signed out: the Frog Cloud key is gone from the Keychain"),
        Logout::NothingSaved => println!("no Frog Cloud key saved here"),
    }
    if std::env::var("FROG_API_KEY").is_ok() {
        println!("  FROG_API_KEY is still set in this shell; unset it to stop using Frog Cloud");
    }
    Ok(true)
}

#[tokio::main]
async fn main() {
    match run().await {
        Ok(true) => {}
        Ok(false) => std::process::exit(1),
        Err(e) => {
            render::error(&format!("{e:#}"));
            std::process::exit(1);
        }
    }
}

async fn run() -> Result<bool> {
    // `frog setup [MODEL]`: install tang-llm and download the default model's weights.
    let args: Vec<String> = std::env::args().collect();
    if args.get(1).map(String::as_str) == Some("setup") {
        if matches!(args.get(2).map(String::as_str), Some("-h" | "--help")) {
            println!(
                "frog setup [MODEL]: install frog's own engine and download a model's weights, on Apple silicon (default Qwen3 4B, about 2.2 GB)"
            );
            return Ok(true);
        }
        let model = args.get(2).map(|m| {
            let m = m.strip_prefix("local/").unwrap_or(m);
            frog_engine::providers::local_repo(m)
        });
        frog_engine::setup::run(model).await?;
        return Ok(true);
    }
    // `frog account [--json]`: frog cloud's key and where it goes. Local only, no network.
    if args.get(1).map(String::as_str) == Some("account") {
        let a = frog_engine::providers::Account::read();
        // The model a new session starts on, and whether it's free or billed.
        let cfg = Config::load()?;
        let (model, runs) = match cfg.resolve(None) {
            Ok((spec, p)) => {
                let runs = frog_engine::model_policy::where_it_runs(&spec, &p);
                (spec, runs)
            }
            Err(e) => (format!("{e:#}"), "unknown"),
        };
        if args.iter().skip(2).any(|x| x == "--json") {
            let mut v = serde_json::to_value(&a)?;
            v["model"] = model.into();
            v["model_runs"] = runs.into();
            println!("{v}");
        } else {
            println!("model: {model} ({runs})");
            print!("{}", a.render());
        }
        return Ok(true);
    }
    // `frog login [--google]` / `frog logout`: Frog Cloud's key in the Keychain, as the app saves it.
    if args.get(1).map(String::as_str) == Some("login") {
        return login(&args[2..]).await;
    }
    if args.get(1).map(String::as_str) == Some("logout") {
        return logout();
    }
    // `frog memory dump|forget <name>|clear [--model M]`: this project's compiled memory.
    if args.get(1).map(String::as_str) == Some("memory") {
        return memory_command(&args[2..]).await;
    }
    // `frog git-credential get`: git's credential helper under --git-credential-gateway.
    if args.get(1).map(String::as_str) == Some("git-credential") {
        git_credential::helper(args.get(2).map(String::as_str)).await?;
        return Ok(true);
    }
    // `frog approvals [--since 24h] [--json]`: the approvals roll-up across every
    // session's log (docs/design/delegation.md). Local only.
    if args.get(1).map(String::as_str) == Some("approvals") {
        return approvals(&args[2..]);
    }
    let cli = Cli::parse();
    if let Some(url) = &cli.git_credential_gateway {
        git_credential::install(url)?;
    }
    if cli.attempts.is_some() || cli.apply_attempt.is_some() || !cli.discard_attempt.is_empty() {
        return attempts(&cli);
    }
    if let Some(spec) = &cli.replay {
        replay::run(spec, cli.speed, cli.replay_ask).await?;
        return Ok(true);
    }
    let mut cfg = match &cli.config {
        Some(path) => Config::load_from(path)?,
        None => Config::load()?,
    };
    cfg.computer_use |= cli.computer_use;
    cfg.energy |= cli.energy;
    if let Some(w) = cli.power_limit {
        cfg.power_limit_w = Some(w);
    }
    // The engine log is stderr, which only a client like the Mac app keeps.
    cfg.log_calls |= cli.serve;
    cfg.cloud_sandbox = cli.serve_ws.is_some();
    if cli.no_shell_sandbox {
        cfg.sandbox_shell = false;
    }
    cfg.worker |= cli.worker;
    cfg.companion |= cli.companion;
    if cli.models {
        return list_models(&cfg, cli.json).await;
    }
    #[cfg(unix)]
    if cli.muon {
        return muon::run(cfg, cli.model.clone()).await;
    }
    if let Some(done) = manage_providers(&cli).await? {
        return Ok(done);
    }
    if let Some(v) = &cli.use_claude_mcp {
        match v.as_str() {
            "on" => frog_engine::imports::set_claude_mcp(true)?,
            "off" => frog_engine::imports::set_claude_mcp(false)?,
            other => anyhow::bail!("--use-claude-mcp takes on or off, not `{other}`"),
        }
        return Ok(true);
    }
    // Customize reads files and connections; it needs no model, so it runs before one is picked.
    if cli.customize || cli.customize_change.is_some() {
        let cwd = std::env::current_dir()?;
        customize(cli.customize_change.as_deref(), cli.json, cli.no_connect, &cfg, &cwd).await?;
        return Ok(true);
    }
    if cli.setup {
        let found = frog_engine::imports::report(&cfg, &std::env::current_dir()?);
        if cli.json {
            println!("{}", serde_json::to_string(&found)?);
        } else {
            println!("{found:#?}");
        }
        return Ok(true);
    }
    if let Some(answer) = &cli.cloud_policy {
        use frog_engine::policy::{self, Cloud};
        let here = std::env::current_dir()?;
        let set = match answer.as_str() {
            "" => None,
            "allow" => Some(Cloud::Allow),
            "deny" => Some(Cloud::Deny),
            "ask" => Some(Cloud::Ask),
            other => anyhow::bail!("--cloud-policy takes allow, deny or ask, not `{other}`"),
        };
        if let Some(c) = set {
            policy::set_cloud(&here, c)?;
        }
        let c = serde_json::to_value(policy::cloud(&here))?;
        if cli.json {
            println!("{}", serde_json::json!({ "cloud": c }));
        } else {
            println!("{}", c.as_str().unwrap_or("ask"));
        }
        return Ok(true);
    }
    let chosen = match &cli.model {
        Some(m) => Some(m.clone()),
        None if std::env::var_os("FROG_MODEL").is_some() || cfg.default_model.is_some() => None,
        None => match frog_engine::models::last_used() {
            Some(m) => Some(m),
            // Frog Cloud connected through the environment (as in its sandbox): its default,
            // from the list it serves now (tree while listed, else its first).
            None if frog_engine::providers::key_source(frog_engine::providers::CLOUD)
                == Some("env")
                && let Some(m) = frog_engine::catalog::cloud_default(
                    &frog_engine::catalog::cloud_models_fresh().await,
                ) =>
            {
                Some(m)
            }
            None => match frog_engine::models::pick_default().await {
                Some((m, _)) => Some(m),
                None => {
                    eprintln!("{NO_MODEL}");
                    return Ok(false);
                }
            },
        },
    };
    let (profile_name, mut profile) = cfg.resolve(chosen.as_deref())?;
    if let Some(b) = cli.base_url {
        // A saved frog cloud or OpenAI key goes only to its own service: a --base-url
        // elsewhere gets an env key or none.
        let prov = profile_name.split_once('/').map(|(p, _)| p);
        if let Some(prov @ ("cloud" | "openai")) = prov {
            let own = prov == "cloud" && frog_engine::providers::on_cloud_origin(&b);
            if !own && frog_engine::providers::key_source(prov) != Some("env") {
                profile.api_key = None;
            }
        }
        profile.base_url = Some(b);
    }
    if cli.text_tools {
        profile.tool_mode = ToolMode::Text;
    }
    if let Some(m) = &cli.tool_mode {
        profile.tool_mode = serde_json::from_value(serde_json::json!(m))?;
    }
    if cli.probe {
        return probe(&profile_name, &profile).await;
    }
    let cwd = std::env::current_dir()?;
    let store = cli.store.clone().unwrap_or_else(session::default_dir);
    if let Some(r) = &cli.rename {
        session::retitle(&store, &r[0], &r[1])?;
        return Ok(true);
    }
    if cli.sessions && cli.digest {
        digest(&store, &cwd, cli.all)?;
        return Ok(true);
    }
    if cli.sessions {
        let ids = (!cli.ids.is_empty()).then_some(cli.ids.as_slice());
        list_sessions(&store, &cwd, cli.all, ids, cli.json)?;
        return Ok(true);
    }
    if cli.session_tree {
        print_diagram(session_tree(&store, &cwd)?, &cwd, cli.json)?;
        return Ok(true);
    }
    if cli.skills {
        let skills = frog_engine::skills::discover(&cwd);
        if cli.json {
            println!(
                "{}",
                serde_json::to_string(&skills.values().collect::<Vec<_>>())?
            );
        } else if skills.is_empty() {
            println!(
                "no skills (add <name>/SKILL.md under .agents/skills here, or ~/.config/frog/skills)"
            );
        } else {
            for s in skills.values() {
                let first = s
                    .description
                    .split_whitespace()
                    .collect::<Vec<_>>()
                    .join(" ");
                let first: String = first.chars().take(90).collect();
                println!(
                    "{}{}  {first}",
                    s.name,
                    if s.project { " (project)" } else { "" }
                );
            }
            println!(
                "\n{} skills; catalog is {} chars",
                skills.len(),
                frog_engine::skills::catalog(&skills).len()
            );
        }
        return Ok(true);
    }
    if let Some(server) = &cli.mcp_signin {
        let mut configured = frog_engine::mcp::configured(&cfg, &cwd);
        let cfg_of = configured
            .remove(server)
            .with_context(|| format!("`{server}` isn't a configured MCP server here"))?;
        println!("signing in to `{server}` in your browser…");
        let browser: frog_engine::mcp_oauth::Browser = std::sync::Arc::new(|url: String| {
            let opener = if cfg!(target_os = "macos") { "open" } else { "xdg-open" };
            let opened = std::process::Command::new(opener)
                .arg(&url)
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .status()
                .is_ok_and(|s| s.success());
            if !opened {
                eprintln!("open this to sign in:\n  {url}");
            }
        });
        frog_engine::mcp::sign_in(server, &cfg_of, None, browser).await?;
        // Signed in on purpose, so a remembered refusal no longer applies.
        frog_engine::mcp::forget_refusal(&frog_engine::mcp::auth_key(server, &cfg_of));
        println!("signed in to `{server}`");
        return Ok(true);
    }
    if cli.mcp {
        let servers = frog_engine::mcp::configured(&cfg, &cwd);
        let hub =
            frog_engine::mcp::Hub::connect(servers, frog_engine::mcp::Host::headless(&cwd)).await;
        let status = hub.status();
        if cli.json {
            println!("{}", serde_json::to_string(&status)?);
        } else if status.is_empty() {
            println!(
                "no MCP servers configured (add [mcp_servers.<name>] to config.toml, or a .mcp.json here)"
            );
        }
        if !cli.json {
            for st in &status {
                // A server wanting a sign-in also carries an error line (it is one), so it
                // must be matched first or the actionable line never shows.
                match (st.needs_auth, &st.error) {
                    (true, _) => println!(
                        "✗ {}  not signed in · sign in from Settings → MCP in the app",
                        st.name
                    ),
                    (false, Some(e)) => println!("✗ {}  {e}", st.name),
                    (false, None) => println!(
                        "✓ {}  {} tools: {}",
                        st.name,
                        st.tools.len(),
                        st.tools.join(", ")
                    ),
                }
                for q in &st.quarantined {
                    println!("  ⚠ withheld {}: its description {}", q.tool, q.reason);
                }
            }
        }
        hub.shutdown();
        return Ok(true);
    }
    if let Some(dir) = &cli.map {
        let focus = (dir != ".").then(|| std::path::PathBuf::from(dir));
        let opts = frog_engine::codemap::Options {
            focus,
            ..Default::default()
        };
        let (d, summary) = frog_engine::codemap::map_with_summary(&cwd, &opts);
        if cli.json || d.nodes.len() <= 12 {
            print_diagram(d, &cwd, cli.json)?;
        } else {
            print!("{summary}");
        }
        return Ok(true);
    }
    if cli.mermaid {
        let mut src = String::new();
        std::io::Read::read_to_string(&mut std::io::stdin(), &mut src)?;
        let d = frog_engine::diagram::Diagram::from_mermaid(&src)
            .context("not a Mermaid flowchart or sequence diagram frog can draw")?;
        print_diagram(d, &cwd, cli.json)?;
        return Ok(true);
    }
    let resume = if let Some(spec) = &cli.rewind {
        let (id, turn) = spec.split_once('@').context("--rewind takes <id>@<turn>")?;
        let r = session::rewind(&store, id, turn.parse()?)?;
        if cli.json {
            println!("{}", serde_json::to_string(&r)?);
            return Ok(true);
        }
        eprintln!(
            "rewound {id} to before turn {turn} → {} ({} files restored)",
            r.session,
            r.restored.len()
        );
        Some(r.session)
    } else if let Some(spec) = &cli.fork {
        let (id, at) = match spec.split_once('@') {
            Some((id, turn)) => (id, Some(session::turn_end_seq(&store, id, turn.parse()?)?)),
            None => (spec.as_str(), None),
        };
        let new = session::fork(&store, id, at)?;
        eprintln!("forked {id} → {new}");
        Some(new)
    } else if cli.cont {
        Some(session::latest_for(&store, &cwd)?)
    } else {
        cli.resume.clone()
    };
    let resume = match (resume, cli.wait_lock) {
        // Resuming after a relaunch: the old engine may still be on its way out. Wait for it,
        // and never quietly fork the conversation into a new session.
        (Some(id), Some(secs)) => {
            if !session::Log::wait_free(&store, &id, std::time::Duration::from_secs(secs)) {
                anyhow::bail!("session {id} is still open in another frog process after {secs}s");
            }
            Some(id)
        }
        (r, _) => r,
    };
    // A client (the app, say) that opens a session another frog process is running follows it
    // live instead of getting a blank new one.
    if let Some(id) = resume
        .as_ref()
        .filter(|id| cli.wait_lock.is_none() && cli.serve && session::Log::in_use(&store, id))
    {
        eprintln!("session {id} is open in another frog process; following it");
        headless::serve(frog_engine::follow(store.clone(), id.clone())).await?;
        return Ok(true);
    }
    let mode = match (cli.mode.as_deref(), (cli.yolo, cli.accept_edits, cli.auto)) {
        (Some("yolo"), _) | (None, (true, _, _)) => Mode::Yolo,
        (Some("accept-edits"), _) | (None, (_, true, _)) => Mode::AcceptEdits,
        (Some("auto"), _) | (None, (_, _, true)) => Mode::Auto,
        (Some("default"), _) => Mode::Default,
        // A flagless resume: the engine keeps the mode the log has, and a log with none ran
        // in Default, the default before Auto.
        _ if resume.is_some() => Mode::Default,
        // New sessions start in Auto (docs/plans/2026-11-12-composer-tray.md).
        _ => Mode::Auto,
    };
    // A resume runs on the session's own model, unless -m says otherwise: `config.toml`'s
    // default (or the last model used anywhere) may name one this session never ran on, or
    // one whose key is gone — every turn then fails with the provider's 401.
    let (profile_name, profile) = match &resume {
        Some(id) if cli.model.is_none() => match session::model_of(&store, id) {
            Ok(spec) => cfg.resolve(Some(&spec))?,
            Err(_) => (profile_name, profile),
        },
        _ => (profile_name, profile),
    };
    if cli.acp {
        // An editor the person drives: `/remember` and `/forget` work untyped (Config::direct).
        let cfg = Config {
            direct: true,
            ..cfg.clone()
        };
        acp::serve(cfg, profile_name, profile, store, cli.sandbox).await?;
        return Ok(true);
    }
    if let Some(addr) = &cli.listen {
        let token = std::env::var("FROG_LISTEN_TOKEN").unwrap_or_default();
        // Keep it from the agent's tools, which inherit this environment.
        // SAFETY: before any engine or task that reads the environment starts.
        unsafe { std::env::remove_var("FROG_LISTEN_TOKEN") };
        let (cfg, sandbox, chat, dir) = (cfg.clone(), cli.sandbox, cli.chat, store.clone());
        let make = move |resume, model: Option<String>| -> Result<Options> {
            let (profile_name, profile) = match model {
                Some(m) => cfg.resolve(Some(&m))?,
                None => (profile_name.clone(), profile.clone()),
            };
            Ok(Options {
                cfg: cfg.clone(),
                profile_name,
                profile,
                cwd: cwd.clone(),
                mode,
                can_ask: false,
                resume,
                store: Some(dir.clone()),
                sandbox,
                rich: false,
                subagent: false,
                chat,
            })
        };
        let template = listen::Template {
            store: store.clone(),
            make: Box::new(make),
        };
        listen::run(addr, token, template).await?;
        return Ok(true);
    }
    // Checked before the engine starts, so a refused bind costs nothing.
    let ws_token = std::env::var(ws::TOKEN_ENV).ok().filter(|t| !t.is_empty());
    // Keep it from the agent's tools, which inherit this environment.
    // SAFETY: before the engine or any task that reads the environment starts.
    unsafe { std::env::remove_var(ws::TOKEN_ENV) };
    if let Some(addr) = &cli.serve_ws {
        let insecure = std::env::var(ws::INSECURE_ENV).is_ok_and(|v| v == "1");
        ws::check_bind(addr, ws_token.as_deref(), insecure)?;
    }
    let handle = frog_engine::spawn_checked(Options {
        // `frog -p` and the terminal are the person's own (Config::direct); an app over
        // `--serve` or `--serve-ws` marks what the person typed instead.
        cfg: Config {
            direct: !cli.serve && cli.serve_ws.is_none(),
            ..cfg.clone()
        },
        profile_name,
        profile,
        cwd,
        mode,
        // Over a websocket, only with --ask: otherwise headless and denying, as with -p.
        can_ask: match cli.serve_ws {
            Some(_) => cli.ask.as_deref() == Some(""),
            None => !cli.print,
        },
        resume,
        store: Some(store),
        sandbox: cli.sandbox,
        rich: cli.rich,
        subagent: false,
        chat: cli.chat,
    })
    .await?;

    let mut prompt = cli.prompt.join(" ");
    if let Some(addr) = &cli.serve_ws {
        ws::serve(handle, addr, ws_token).await?;
        return Ok(true);
    }
    if cli.serve {
        headless::serve(handle).await?;
        return Ok(true);
    }
    if cli.print {
        if prompt.is_empty() {
            std::io::stdin().read_to_string(&mut prompt)?;
        }
        return headless::print(handle, prompt, cli.json).await;
    }
    tui::run(handle, cfg, (!prompt.is_empty()).then_some(prompt)).await?;
    Ok(true)
}

/// Provider and model-list commands (`--providers`, `--catalog`, `--set-key`, ...); None if
/// the command line has none.
async fn manage_providers(cli: &Cli) -> Result<Option<bool>> {
    use frog_engine::providers::{self, Custom, State};
    if let Some(id) = &cli.set_key {
        let mut key = String::new();
        std::io::Read::read_to_string(&mut std::io::stdin(), &mut key)?;
        providers::set_key(id, &key)?;
        return Ok(Some(true));
    }
    if let Some(a) = &cli.add_provider {
        let kind = match cli.provider_kind.as_str() {
            "ollama" => frog_engine::config::ProviderKind::Ollama,
            "openai" => frog_engine::config::ProviderKind::Openai,
            other => anyhow::bail!("--provider-kind is ollama or openai, not `{other}`"),
        };
        let mut state = State::load();
        let custom = Custom {
            name: cli.provider_name.clone().unwrap_or_else(|| a[0].clone()),
            kind,
            base_url: a[1].trim_end_matches('/').to_string(),
        };
        providers::add_custom(&mut state, &a[0], custom)?;
        state.save()?;
        return Ok(Some(true));
    }
    if let Some(id) = &cli.remove_provider {
        providers::removable(id)?;
        let mut state = State::load();
        state.custom.remove(id);
        state.enabled.retain(|s| !s.starts_with(&format!("{id}/")));
        state.save()?;
        let _ = providers::set_key(id, "");
        return Ok(Some(true));
    }
    if !cli.enable_model.is_empty() || !cli.disable_model.is_empty() {
        let mut state = State::load();
        state.enabled.extend(cli.enable_model.iter().cloned());
        for s in &cli.disable_model {
            state.enabled.remove(s);
        }
        state.save()?;
        return Ok(Some(true));
    }
    if cli.providers {
        let list = providers::list(&State::load());
        if cli.json {
            println!("{}", serde_json::to_string(&list)?);
        } else {
            for p in list {
                let status = match (p.connected, p.local) {
                    (true, _) => "connected",
                    (false, true) => "not installed",
                    (false, false) => "no key",
                };
                println!("{:<12} {:<20} {:<10} {}", p.id, p.name, status, p.base_url);
            }
        }
        return Ok(Some(true));
    }
    if cli.catalog {
        let state = State::load();
        let models = frog_engine::catalog::all(cli.refresh).await;
        if cli.json {
            #[derive(serde::Serialize)]
            struct Row<'a> {
                #[serde(flatten)]
                model: &'a frog_engine::catalog::Model,
                enabled: bool,
            }
            let rows: Vec<Row> = models
                .iter()
                .map(|m| Row {
                    model: m,
                    enabled: state.enabled.contains(&m.spec),
                })
                .collect();
            println!("{}", serde_json::to_string(&rows)?);
        } else {
            for (provider, list) in frog_engine::catalog::by_provider(&models) {
                println!("{provider} ({} models)", list.len());
                for m in list {
                    let on = if state.enabled.contains(&m.spec) {
                        "●"
                    } else {
                        " "
                    };
                    let ctx = m
                        .context
                        .map(|c| format!("{}k", c / 1000))
                        .unwrap_or_default();
                    println!("  {on} {:<56} {ctx:>6}", m.spec);
                }
            }
        }
        return Ok(Some(true));
    }
    Ok(None)
}

const NO_MODEL: &str = "\
frog needs a model. Any one of these works:

  frog login                       Frog Cloud, signed in from your browser; billed per token
  frog setup                       frog's own engine and Qwen3 4B, on Apple silicon (a 2.2 GB download)
  ollama pull qwen3-coder:30b      then run frog again
  LM Studio                        load a model and start its server
  export ANTHROPIC_API_KEY=…       use Claude
  frog -m provider/model           anything else (frog --models lists what's here)";

async fn list_models(cfg: &Config, json: bool) -> Result<bool> {
    let models = frog_engine::models::list(cfg).await;
    if json {
        println!("{}", serde_json::to_string(&models)?);
        return Ok(true);
    }
    for m in models {
        let mode = format!("{:?}", m.tool_mode).to_lowercase();
        let profiled = if m.caps.is_some() {
            ""
        } else {
            " (not profiled)"
        };
        let label = if m.provider == frog_engine::config::ProviderKind::Codex {
            "Codex (ChatGPT plan)"
        } else {
            ""
        };
        println!(
            "{:<32} {:<8} {:?} tier{profiled} {label}",
            m.spec, mode, m.tier
        );
    }
    Ok(true)
}

fn print_diagram(
    mut d: frog_engine::diagram::Diagram,
    cwd: &std::path::Path,
    json: bool,
) -> Result<()> {
    d.finish(cwd);
    if json {
        println!("{}", serde_json::to_string(&d)?);
    } else {
        println!("{}", d.to_ascii());
    }
    Ok(())
}

/// Sessions as a tree: each fork hangs off the session it branched from.
fn session_tree(
    store: &std::path::Path,
    cwd: &std::path::Path,
) -> Result<frog_engine::diagram::Diagram> {
    use frog_engine::diagram::{Diagram, Edge, Node, Shape};
    let mut sessions = session::list(store, Some(cwd), None)?;
    sessions.sort_by_key(|s| s.header.created);
    let ids: std::collections::HashSet<&str> = sessions.iter().map(|s| s.id.as_str()).collect();
    let mut d = Diagram {
        title: "Sessions".into(),
        ..Default::default()
    };
    for s in &sessions {
        let label = s
            .title
            .clone()
            .or_else(|| s.first_input.clone())
            .unwrap_or_else(|| "New session".into());
        let when = chrono::DateTime::<chrono::Local>::from(s.modified).format("%b %d %H:%M");
        d.nodes.push(Node {
            id: s.id.clone(),
            label: label.lines().next().unwrap_or("").to_string(),
            shape: if s.header.forked_from.is_some() {
                Shape::Rounded
            } else {
                Shape::Box
            },
            detail: Some(format!("{} · {when}", s.header.model)),
            ..Default::default()
        });
        if let Some(f) = &s.header.forked_from
            && ids.contains(f.session.as_str())
        {
            d.edges.push(Edge {
                from: f.session.clone(),
                to: s.id.clone(),
                ..Default::default()
            });
        }
    }
    Ok(d)
}

/// Today's delegation roll-up from session logs: count this day's
/// `permission_decision` events by layer, across sessions. The engine's own
/// `Op::Digest` counts in memory; this reads the record, so it covers every
/// session that ran today, including closed ones.
fn digest(store: &std::path::Path, cwd: &std::path::Path, all: bool) -> Result<()> {
    let sessions = session::list(store, (!all).then_some(cwd), None)?;
    let today = chrono::Utc::now().date_naive();
    let mut auto_allowed = 0u32;
    let mut second_pass = 0u32;
    let mut delegated = 0u32;
    let mut blocked = 0u32;
    let mut cards = 0u32;
    for s in &sessions {
        let Ok(records) = session::events_after(store, &s.id, 0) else {
            continue;
        };
        for env in records {
            // Only today's decisions.
            let day = chrono::DateTime::<chrono::Utc>::from_timestamp_millis(env.created)
                .map(|t| t.date_naive());
            if day != Some(today) {
                continue;
            }
            let Event::PermissionDecision { layer, outcome, .. } = &env.event else {
                continue;
            };
            match (layer.as_str(), outcome.as_str()) {
                ("classifier", "allow") => auto_allowed += 1,
                ("second-pass", "allow") => second_pass += 1,
                ("delegated", "allow") => delegated += 1,
                ("delegated", "ask") => blocked += 1,
                ("never-delegable", "ask") | ("breaker", "deny") | ("repeat", "deny") => {
                    blocked += 1
                }
                (_, "ask") | (_, "deny") => cards += 1,
                _ => {}
            }
        }
    }
    println!(
        "delegation today: {auto_allowed} auto-allowed, {second_pass} second-pass upgrades, {delegated} chief-approved, {blocked} blocked, {cards} other asks (target: <=5 cards/day)"
    );
    Ok(())
}

fn list_sessions(
    store: &std::path::Path,
    cwd: &std::path::Path,
    all: bool,
    ids: Option<&[String]>,
    json: bool,
) -> Result<()> {
    let sessions = session::list(store, (!all).then_some(cwd), ids)?;
    if json {
        let rows: Vec<serde_json::Value> = sessions
            .iter()
            .map(|s| {
                serde_json::json!({
                    "id": s.id,
                    "modified": chrono::DateTime::<chrono::Utc>::from(s.modified).timestamp_millis(),
                    "created": s.header.created,
                    "model": s.header.model,
                    "first_input": s.first_input,
                    "title": s.title,
                    "end": s.end.map(|e| serde_json::json!(match e {
                        frog_engine::session::EndState::Open => "open",
                        frog_engine::session::EndState::Complete => "complete",
                        frog_engine::session::EndState::Stopped => "stopped",
                        frog_engine::session::EndState::Failed => "failed",
                    })),
                    "forked_from": s.header.forked_from,
                    "parent": s.header.parent,
                    "cwd": s.header.cwd,
                    // The bound PRs, so the sidebar's row and the composer's git line read
                    // one list (the composer used to be the only place that had them).
                    "prs": s.prs,
                })
            })
            .collect();
        println!("{}", serde_json::to_string(&rows)?);
        return Ok(());
    }
    if sessions.is_empty() {
        println!("no sessions in {}", cwd.display());
    }
    // The started-by tree: a child under its parent (when the parent is listed too).
    let lines: Vec<(String, Option<String>, String)> = sessions
        .into_iter()
        .map(|s| {
            let when = chrono::DateTime::<chrono::Local>::from(s.modified).format("%b %d %H:%M");
            let first = s
                .title
                .or(s.first_input)
                .unwrap_or_default()
                .replace('\n', " ");
            let first: String = first.chars().take(60).collect();
            let fork = s
                .header
                .forked_from
                .map(|f| format!(" (fork of {}@{})", f.session, f.seq))
                .unwrap_or_default();
            let line = format!("{}  {when}  {first}{fork}", s.id);
            (s.id, s.header.parent, line)
        })
        .collect();
    for line in started_by_tree(&lines) {
        println!("{line}");
    }
    Ok(())
}

/// `(id, parent, line)` rows as a tree: roots in order, each child indented under its parent.
/// A row whose parent isn't listed is a root.
fn started_by_tree(rows: &[(String, Option<String>, String)]) -> Vec<String> {
    let ids: std::collections::HashSet<&str> = rows.iter().map(|r| r.0.as_str()).collect();
    let parent_of = |r: &(String, Option<String>, String)| {
        r.1.as_deref()
            .filter(|p| *p != r.0 && ids.contains(p))
            .map(String::from)
    };
    let mut out = Vec::new();
    let mut seen = std::collections::HashSet::new();
    fn walk<'a>(
        rows: &'a [(String, Option<String>, String)],
        id: &'a str,
        depth: usize,
        parent_of: &dyn Fn(&(String, Option<String>, String)) -> Option<String>,
        seen: &mut std::collections::HashSet<&'a str>,
        out: &mut Vec<String>,
    ) {
        if !seen.insert(id) {
            return;
        }
        if let Some(r) = rows.iter().find(|r| r.0 == id) {
            let pad = if depth == 0 {
                String::new()
            } else {
                format!("{}└ ", "  ".repeat(depth - 1))
            };
            out.push(format!("{pad}{}", r.2));
        }
        for c in rows.iter().filter(|c| parent_of(c).as_deref() == Some(id)) {
            walk(rows, &c.0, depth + 1, parent_of, seen, out);
        }
    }
    for r in rows.iter().filter(|r| parent_of(r).is_none()) {
        walk(rows, &r.0, 0, &parent_of, &mut seen, &mut out);
    }
    // A parent cycle leaves rows no root reaches: list them flat rather than lose them.
    for r in rows {
        if !seen.contains(r.0.as_str()) {
            out.push(r.2.clone());
        }
    }
    out
}

// A hung test ends the run (see the file).
#[cfg(test)]
#[path = "../../frog-engine/src/test_watchdog.rs"]
mod test_watchdog;

#[cfg(test)]
mod started_by_tree_tests {
    use super::started_by_tree;

    #[test]
    fn children_nest_under_their_parent() {
        let row = |id: &str, p: Option<&str>| (id.to_string(), p.map(String::from), id.to_string());
        let rows = vec![
            row("a", None),
            row("b", Some("a")),
            row("c", Some("b")),
            row("d", Some("gone")),
            row("e", Some("a")),
        ];
        assert_eq!(
            started_by_tree(&rows),
            vec!["a", "└ b", "  └ c", "└ e", "d"]
        );
    }
}

async fn probe(name: &str, profile: &frog_engine::config::Profile) -> Result<bool> {
    use frog_engine::harness;
    frog_engine::sidecar::ensure(profile).await?;
    let provider = frog_engine::provider::Provider::new(profile)?;
    eprintln!("probing {name}…");
    let caps = harness::probe(
        &provider,
        &frog_engine::tools::specs(),
        |label, completed, total| {
            eprintln!("{label} ({completed}/{total})");
        },
    )
    .await?;
    harness::save(profile, &caps);
    let tier = harness::tier(profile, Some(&caps));
    let mut auto = profile.clone();
    auto.tool_mode = ToolMode::Auto;
    let mode = harness::choose_mode(&auto, Some(&caps), tier);
    let yes = |b: bool| if b { "yes" } else { "no" };
    println!("model         {name}");
    println!(
        "parameters    {}",
        caps.params_b
            .map(|b| format!("{b:.1}B"))
            .unwrap_or_else(|| "unknown".into())
    );
    println!("native tools  {}", yes(caps.native_tools));
    println!("text tools    {}", yes(caps.text_tools));
    println!("json mode     {}", yes(caps.json_mode));
    println!("abstains      {}", yes(caps.abstains));
    println!("tier          {tier:?}");
    println!("auto picks    {mode:?}");
    Ok(true)
}

fn attempts(cli: &Cli) -> Result<bool> {
    use frog_engine::checkpoint;
    let cwd = std::env::current_dir()?;
    let root = checkpoint::repo_root(&cwd).context("parallel attempts need a git repository")?;
    if let Some(n) = cli.attempts {
        let name = format!(
            "{}-{}",
            root.file_name().and_then(|s| s.to_str()).unwrap_or("repo"),
            session::new_id()
        );
        let parent = frog_engine::config::data_dir().join("attempts");
        let a = checkpoint::create_attempts(&root, &name, n.clamp(1, 8), &parent)?;
        println!("{}", serde_json::to_string(&a)?);
    }
    if let (Some(dir), Some(base)) = (&cli.apply_attempt, &cli.base) {
        let files = checkpoint::apply_attempt(&root, dir, base)?;
        println!("{}", serde_json::json!({ "files": files }));
    }
    if !cli.discard_attempt.is_empty() {
        checkpoint::remove_attempts(&root, &cli.discard_attempt);
    }
    Ok(true)
}

#[cfg(test)]
mod approvals_tests {
    #[test]
    fn spans_parse_to_seconds() {
        assert_eq!(super::parse_span("24h"), Some(86_400));
        assert_eq!(super::parse_span("90m"), Some(5_400));
        assert_eq!(super::parse_span("7d"), Some(604_800));
        assert_eq!(super::parse_span("3600"), Some(3_600));
        assert_eq!(super::parse_span("1w"), None);
        assert_eq!(super::parse_span(""), None);
    }
}

/// `frog memory …`: read or edit this project's compiled-memory blob. Reading or deleting one
/// file needs the model server that wrote it (only it can read its store); `clear` doesn't.
async fn memory_command(args: &[String]) -> Result<bool> {
    use frog_engine::compiled_memory as cm;
    let cwd = std::env::current_dir()?;
    let store = frog_engine::memory::Store::new(&frog_engine::memory::default_root(), Some(&cwd));
    let path = cm::blob_path(&store);
    let model = args
        .iter()
        .position(|a| a == "--model" || a == "-m")
        .and_then(|i| args.get(i + 1))
        .cloned();
    let remote = || -> Result<cm::Remote> {
        let cfg = Config::load()?;
        let (name, profile) = cfg.resolve(model.as_deref())?;
        let provider = frog_engine::provider::Provider::new(&profile)?;
        provider.memory_remote().with_context(|| {
            format!("{name} has no compiled memory (it needs tang-llm serve --memory-layer N)")
        })
    };
    match args.first().map(String::as_str) {
        Some("clear") => {
            if cm::clear(&path)? {
                println!("Cleared {}", path.display());
            } else {
                println!("No compiled memory for this project.");
            }
        }
        Some("dump") => {
            let Some(blob) = cm::read_blob(&path)? else {
                println!("No compiled memory for this project.");
                return Ok(true);
            };
            let files = cm::dump(&remote()?, &blob).await?;
            if files.is_empty() {
                println!("Compiled memory is empty ({}).", path.display());
            }
            for (name, text) in files {
                println!("== {name} ==\n{text}\n");
            }
        }
        Some("forget") => {
            let name = args.get(1).filter(|n| !n.starts_with('-'));
            let name = name.context("usage: frog memory forget <name>")?;
            if cm::forget(&remote()?, &path, name).await? {
                println!("Forgot {name}.");
            } else {
                println!("No file named {name}.");
                return Ok(false);
            }
        }
        _ => anyhow::bail!("usage: frog memory dump | forget <name> | clear  [--model M]"),
    }
    Ok(true)
}

/// `--customize` and `--customize-change`: the snapshot the Customize pages draw, measured
/// against a large model (a session measures against its own), after a change if one was asked.
async fn customize(
    change: Option<&str>,
    json: bool,
    no_connect: bool,
    cfg: &frog_engine::config::Config,
    cwd: &std::path::Path,
) -> Result<()> {
    use frog_engine::customize::{self, report as cz};
    let memory = frog_engine::memory::Store::new(&frog_engine::memory::default_root(), Some(cwd));
    let mut error = None;
    if let Some(text) = change {
        let change: cz::Edit =
            serde_json::from_str(text).context("--customize-change takes a change as JSON")?;
        if let Err(e) = cz::apply(cfg, cwd, false, Some(&memory), &customize::Toggles::path(), &change) {
            error = Some(format!("{e:#}"));
        }
    }
    if let Some(e) = &error
        && json
    {
        println!("{}", serde_json::json!({ "error": e }));
        std::process::exit(1);
    }
    if let Some(e) = error {
        anyhow::bail!(e);
    }
    let hub = if no_connect {
        None
    } else {
        let servers = frog_engine::mcp::configured(cfg, cwd);
        Some(frog_engine::mcp::Hub::connect(servers, frog_engine::mcp::Host::headless(cwd)).await)
    };
    let report = cz::report(&cz::Ctx {
        cfg,
        cwd,
        chat: false,
        est: frog_engine::context::Estimator::default(),
        calibrated: false,
        tier: frog_engine::harness::Tier::Strong,
        window: 200_000,
        small_window: false,
        hub: hub.as_ref(),
        connecting: &[],
        connected: hub.is_some(),
        memory: Some(&memory),
    });
    if let Some(h) = &hub {
        h.shutdown();
    }
    if json {
        println!("{}", serde_json::to_string(&report)?);
        return Ok(());
    }
    println!("about {} tokens a turn", report.tokens);
    println!(
        "skills       {:>6}  (the catalog budget is {})",
        report.skills.tokens, report.skills.budget_tokens
    );
    for s in &report.skills.items {
        let state = if !s.on { "off" } else if s.shadowed_by.is_some() { "hidden" } else { "" };
        println!("  /{:<24} {:>5}  {:>3} uses  {state}", s.name, s.tokens, s.use_.count);
    }
    println!("connections  {:>6}", report.connections.tokens);
    for c in &report.connections.items {
        let on = c.tools.iter().filter(|t| t.state == "on").count();
        println!("  {:<25} {:>5}  {}  {on} of {} tools on", c.name, c.tokens, c.state, c.tools.len());
    }
    println!("rules        {:>6}", report.rules.tokens);
    for f in &report.rules.files {
        println!("  {:<40} {:>5}  {} lines", f.path, f.tokens, f.lines.len());
    }
    println!("memory       {:>6}  {} notes", report.memory.tokens, report.memory.notes.len());
    Ok(())
}
