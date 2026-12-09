use std::{env, net::SocketAddr, sync::Arc, time::Duration};

use axum::{
    Router, middleware,
    routing::{delete, get, patch, post},
};
use tokio::{net::TcpListener, sync::RwLock};
use tracing::info;
use tracing_subscriber::{EnvFilter, filter::LevelFilter};

mod activity;
mod admin_user;
mod auth;
mod config;
mod control;
mod endpoint_signin;
mod error;
mod extensions;
mod gateway;
mod gemini;
mod health;
mod limits;
mod models;
mod pricing;
mod protocol;
mod protocol_stream;
mod routes;
mod storage;
#[cfg(test)]
mod test_support;
mod usage;
mod web;

use auth::load_auth;
use config::{AppState, UpstreamTimeouts, load_providers, validate_configuration_references};

const DEFAULT_UPSTREAM_CONNECT_TIMEOUT_SECONDS: u64 = 15;
const DEFAULT_UPSTREAM_READ_TIMEOUT_SECONDS: u64 = 5 * 60;
const DEFAULT_UPSTREAM_TOTAL_TIMEOUT_SECONDS: u64 = 8 * 60 * 60;
const MAX_UPSTREAM_TIMEOUT_SECONDS: u64 = 24 * 60 * 60;

const HELP: &str = "Yabane — a clear, reliable gateway to every LLM

Usage: yabane [OPTIONS]

Options:
  --addr <ADDRESS>  Listen address [default: 127.0.0.1:8080]
  --log <FILTER>    Tracing filter [env: YABANE_LOG] [default: info]
  --no-extensions   Disable all compiled Extensions for this run
  -h, --help        Print help
  -V, --version     Print commit information

Environment:
  YABANE_ACTIVITY_RETENTION_DAYS          Initial Activity retention before a setting is saved [default: 30]
  YABANE_UPSTREAM_CONNECT_TIMEOUT_SECONDS Provider connection deadline [default: 15]
  YABANE_UPSTREAM_READ_TIMEOUT_SECONDS    Provider per-read deadline [default: 300]
  YABANE_UPSTREAM_TOTAL_TIMEOUT_SECONDS   Provider total request deadline [default: 28800]
  YABANE_SHUTDOWN_GRACE_SECONDS           Shutdown grace before interrupting requests [default: 60]
  TURNSTILE_SITE_KEY              Cloudflare Turnstile widget site key
  TURNSTILE_SECRET                Cloudflare Turnstile server secret
  TURNSTILE_HOSTNAMES             Comma-separated accepted hostnames

Yabane also reads a .env file in the current directory for non-listener settings.
Persistent configuration is stored in data/.

Examples:
  yabane --addr 127.0.0.1:9090
  yabane --no-extensions
  yabane --addr 0.0.0.0:8080 --log debug
  YABANE_ACTIVITY_RETENTION_DAYS=90 yabane
";

#[derive(Default)]
struct Cli {
    address: Option<String>,
    log_filter: Option<String>,
    no_extensions: bool,
}

impl Cli {
    fn parse() -> Self {
        let mut cli = Self::default();
        let mut args = env::args().skip(1);
        while let Some(arg) = args.next() {
            match arg.as_str() {
                "-h" | "--help" => {
                    print!("{HELP}");
                    std::process::exit(0);
                }
                "-V" | "--version" => {
                    println!(
                        "yabane {} ({})",
                        env!("YABANE_GIT_COMMIT"),
                        env!("YABANE_GIT_COMMIT_TIME")
                    );
                    std::process::exit(0);
                }
                "--addr" => cli.address = Some(required_value(&mut args, "--addr")),
                "--log" => cli.log_filter = Some(required_value(&mut args, "--log")),
                "--no-extensions" => cli.no_extensions = true,
                _ if arg.starts_with("--addr=") => {
                    cli.address = Some(arg["--addr=".len()..].to_owned())
                }
                _ if arg.starts_with("--log=") => {
                    cli.log_filter = Some(arg["--log=".len()..].to_owned())
                }
                _ => cli_error(&format!("unexpected argument '{arg}'")),
            }
        }
        cli
    }
}

fn required_value(args: &mut impl Iterator<Item = String>, option: &str) -> String {
    args.next()
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| cli_error(&format!("a value is required for '{option}'")))
}

fn cli_error(message: &str) -> ! {
    eprintln!("error: {message}\n\nFor more information, try '--help'.");
    std::process::exit(2);
}

#[tokio::main]
async fn main() {
    let cli = Cli::parse();
    dotenvy::dotenv().ok();

    let log_filter = EnvFilter::builder()
        .with_default_directive(LevelFilter::INFO.into())
        .parse(
            cli.log_filter
                .or_else(|| env::var("YABANE_LOG").ok())
                .unwrap_or_else(|| "info".to_owned()),
        )
        .unwrap_or_else(|error| cli_error(&format!("invalid log filter: {error}")));
    tracing_subscriber::fmt().with_env_filter(log_filter).init();

    storage::recover_transaction(
        storage::CONFIG_TRANSACTION_FILE,
        &[auth::AUTH_FILE, config::PROVIDERS_FILE, routes::ROUTES_FILE],
    )
    .await
    .expect("recover interrupted configuration transaction");
    storage::recover_transaction(
        activity::ACTIVITY_TRANSACTION_FILE,
        &[activity::ACTIVITY_DIRECTORY],
    )
    .await
    .expect("recover interrupted Activity transaction");

    let upstream_timeouts = UpstreamTimeouts {
        connect: timeout_from_env(
            "YABANE_UPSTREAM_CONNECT_TIMEOUT_SECONDS",
            DEFAULT_UPSTREAM_CONNECT_TIMEOUT_SECONDS,
        ),
        read: timeout_from_env(
            "YABANE_UPSTREAM_READ_TIMEOUT_SECONDS",
            DEFAULT_UPSTREAM_READ_TIMEOUT_SECONDS,
        ),
        total: timeout_from_env(
            "YABANE_UPSTREAM_TOTAL_TIMEOUT_SECONDS",
            DEFAULT_UPSTREAM_TOTAL_TIMEOUT_SECONDS,
        ),
    };

    let providers = load_providers().await.expect("load provider configuration");
    let pricing = pricing::load()
        .await
        .expect("load global pricing configuration");
    let extensions = extensions::ExtensionRegistry::built_in(cli.no_extensions)
        .await
        .expect("load extensions");
    #[cfg(feature = "extension-traffic-capture")]
    let traffic_capture = yabane_extension_traffic_capture::TrafficCapture::load()
        .await
        .expect("load Traffic Capture extension");
    let activity = activity::ActivityStore::load()
        .await
        .expect("load activity");
    activity.start_flusher();
    let routes = routes::RouteStore::load().await.expect("load routes");
    let admin = admin_user::load_admin().await.expect("load administrator");
    let auth = load_auth()
        .await
        .expect("load authentication configuration");
    {
        // Identity kinds are declared by Endpoint types, which Extensions own, so
        // the configuration is checked against the registry rather than against a
        // list of names kept here.
        config::validate_provider_declarations(
            &providers.values().cloned().collect::<Vec<_>>(),
            &extensions,
        )
        .expect("validate provider declarations");
        let loaded_routes = routes.0.read().await;
        validate_configuration_references(&providers, &auth, &loaded_routes)
            .expect("validate configuration references");
    }
    let state = AppState {
        client: upstream_timeouts
            .client_builder()
            .build()
            .expect("build HTTP client"),
        upstream_timeouts,
        providers: Arc::new(RwLock::new(providers)),
        pricing: Arc::new(RwLock::new(pricing)),
        auth: Arc::new(RwLock::new(auth)),
        activity,
        routes,
        credential_health: crate::health::CredentialHealth::default(),
        extensions: Arc::new(extensions),
        #[cfg(feature = "extension-traffic-capture")]
        traffic_capture: Arc::new(traffic_capture),
        sign_in: endpoint_signin::SignInState::default(),
        admin: admin_user::AdminState {
            user: Arc::new(RwLock::new(admin)),
            ..admin_user::AdminState::default()
        },
    };

    let inference = Router::new()
        .route("/v1/models", get(models::list_models))
        .route("/v1/chat/completions", post(gateway::proxy_openai))
        .route("/v1/responses", post(gateway::proxy_openai))
        .route("/v1/messages", post(gateway::proxy_anthropic))
        .route("/v1/models/{*model_action}", post(gateway::proxy_gemini))
        .route_layer(middleware::from_fn_with_state(
            state.clone(),
            auth::authorize,
        ));

    let profile_admin = Router::new()
        .route("/admin/profile", patch(admin_user::update_profile))
        .route(
            "/admin/management-keys",
            get(admin_user::list_management_api_keys).post(admin_user::create_management_api_key),
        )
        .route(
            "/admin/management-keys/{id}",
            delete(admin_user::delete_management_api_key),
        )
        .route_layer(middleware::from_fn_with_state(
            state.clone(),
            admin_user::require_browser_admin,
        ));

    let protected_admin = control::router(state.clone());

    let app = Router::new()
        .route("/", get(web::index))
        .route("/login", get(web::index))
        .route("/home", get(web::index))
        .route("/providers", get(web::index))
        .route("/providers/{id}", get(web::index))
        .route("/model-routing", get(web::index))
        .route("/model-pricing", get(web::index))
        .route("/extensions", get(web::index))
        .route("/extensions/traffic-capture", get(web::index))
        .route("/api-access", get(web::index))
        .route("/activity", get(web::index))
        .route("/management-api", get(web::index))
        .route("/docs", get(web::api_docs))
        .route("/openapi.json", get(web::openapi_spec))
        .route("/app.css", get(web::css))
        .route("/app.js", get(web::js))
        .route("/favicon.svg", get(web::favicon))
        .route(
            "/fonts/ubuntu-sans-regular.woff2",
            get(web::ubuntu_sans_regular),
        )
        .route(
            "/fonts/ubuntu-sans-medium.woff2",
            get(web::ubuntu_sans_medium),
        )
        .route("/healthz", get(web::health))
        .route("/about", get(web::about))
        .route("/admin/session", get(admin_user::session))
        .route("/admin/turnstile-config", get(admin_user::turnstile_config))
        .route("/admin/setup", post(admin_user::setup))
        .route("/admin/login", post(admin_user::login))
        .route("/admin/logout", post(admin_user::logout))
        .merge(profile_admin)
        .merge(protected_admin)
        .merge(inference)
        .with_state(state.clone());

    let address: SocketAddr = cli
        .address
        .unwrap_or_else(|| "127.0.0.1:8080".to_owned())
        .parse()
        .unwrap_or_else(|error| cli_error(&format!("invalid --addr value: {error}")));
    let listener = TcpListener::bind(address).await.expect("bind server");
    let browser_host = match address.ip() {
        std::net::IpAddr::V4(ip) if ip.is_unspecified() => "127.0.0.1".to_owned(),
        std::net::IpAddr::V6(ip) if ip.is_unspecified() => "[::1]".to_owned(),
        ip => ip.to_string(),
    };
    let admin_url = format!("http://{browser_host}:{}/", address.port());
    let shutdown_grace = timeout_from_env("YABANE_SHUTDOWN_GRACE_SECONDS", 60);
    info!(%address, %admin_url, "Yabane is ready");
    let (stopping, stopped) = tokio::sync::oneshot::channel();
    let server = axum::serve(listener, app).with_graceful_shutdown(async move {
        shutdown_signal().await;
        let _ = stopping.send(());
    });
    tokio::select! {
        result = server => result.expect("serve Yabane"),
        () = async move {
            if stopped.await.is_err() {
                std::future::pending::<()>().await;
            }
            tokio::time::sleep(shutdown_grace).await;
        } => {
            // Long generations are interrupted rather than holding the process
            // open indefinitely; each one is still recorded before the flush.
            crate::gateway::mark_shutting_down();
            tracing::warn!(
                grace_seconds = shutdown_grace.as_secs(),
                "Shutdown grace period ended; requests still in flight were interrupted"
            );
        }
    }
    let settle_deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
    while crate::gateway::active_stream_records() > 0 && std::time::Instant::now() < settle_deadline
    {
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    state.activity.flush().await;
    #[cfg(feature = "extension-traffic-capture")]
    if let Err(error) = state.traffic_capture.flush().await {
        tracing::error!(%error, "could not flush Traffic Capture during shutdown");
    }
}

fn timeout_from_env(name: &str, default: u64) -> Duration {
    let seconds = match env::var(name) {
        Ok(value) => parse_timeout_seconds(name, &value),
        Err(env::VarError::NotPresent) => default,
        Err(error) => cli_error(&format!("could not read {name}: {error}")),
    };
    Duration::from_secs(seconds)
}

fn parse_timeout_seconds(name: &str, value: &str) -> u64 {
    value
        .parse::<u64>()
        .ok()
        .filter(|seconds| (1..=MAX_UPSTREAM_TIMEOUT_SECONDS).contains(seconds))
        .unwrap_or_else(|| {
            cli_error(&format!(
                "{name} must be an integer between 1 and {MAX_UPSTREAM_TIMEOUT_SECONDS}"
            ))
        })
}

async fn shutdown_signal() {
    let ctrl_c = async {
        tokio::signal::ctrl_c()
            .await
            .expect("install Ctrl-C handler");
    };
    #[cfg(unix)]
    let terminate = async {
        tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
            .expect("install terminate handler")
            .recv()
            .await;
    };
    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        () = ctrl_c => {},
        () = terminate => {},
    }
}
