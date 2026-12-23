//! Tencent CodeBuddy (CN) Endpoint type.
//!
//! CodeBuddy's CN deployment serves an OpenAI Chat Completions surface under a
//! `/v2` root, so an Endpoint of this type keeps the administrator's own base
//! URL and adds the client-identification headers the service expects on a chat
//! request. Authentication is a pasted API key sent as `Authorization: Bearer`.
//!
//! Service constraints shape this implementation and are stated here rather
//! than hidden behind a fallback:
//!
//! * Chat completions are streaming-only. A request without `stream: true` is
//!   answered with error `11101`, so the prepared body always asks for a stream.
//! * A verified CN request with a `developer` message fails channel verification
//!   (`11128`), while the same request with `system` succeeds. This Endpoint
//!   therefore sends developer instructions as system messages, in place.
//! * There is no standard `/models` operation. `/v3/config` is client-specific,
//!   so this Endpoint uses an explicit catalog rather than generic discovery
//!   or inference from model names. Its model IDs are the ones this
//!   deployment actually serves to a key, which is why the CN catalog contains no
//!   overseas model: those answer `11102 ... only available for authorized users`.

use http::{HeaderMap, HeaderName, HeaderValue, header};
use yabane_extension_api::{
    EXTENSION_API_VERSION, Extension, HookStage, Protocol, ProviderCredentialKind,
    ProviderEndpoint, ProviderEndpointMaterial, ProviderEndpointRequest, ProviderEndpointType,
};

pub const ID: &str = "codebuddy";
pub const ENDPOINT_TYPE: &str = "codebuddy_cn";

/// The identity this Endpoint type owns: an API key the administrator pastes.
/// Core stores it generically and hands it back for this Endpoint to place on
/// the wire, so Core never assumes how a CodeBuddy key authenticates.
const CREDENTIAL_KINDS: &[ProviderCredentialKind] = &[ProviderCredentialKind {
    id: "codebuddy_api_key",
    label: "API key",
    flow: yabane_extension_api::CredentialFlow::Secret,
}];

/// The deployment this Endpoint type talks to. The base URL is not fixed here:
/// an administrator may point at a staging or self-hosted deployment, and the
/// version segment is preserved by Core's URL join, so `https://host/v2` is
/// called at `/v2/chat/completions` rather than `/v2/v1/chat/completions`.
const DEFAULT_BASE_URL_HINT: &str = "https://copilot.tencent.com/v2";

/// Models this deployment serves to a CodeBuddy API key.
///
/// There is no `/models` operation, and `/v3/config` depends on client identity.
/// This catalog is maintained explicitly rather than discovered over the wire
/// or read from the bundled product configuration, which can go stale.
///
/// Snapshot fetched from the live CN `/v3/config` on 2026-12-23 using the CLI
/// 2.191.5 identity: only the IDs advertised by the `cli` agent, plus the
/// previously verified `auto` selector. The config's full `models` array also
/// includes legacy and image entries not advertised to this client; those are
/// deliberately absent. Catalog membership is not a per-model invocation test.
const MODELS: &[&str] = &[
    "auto",
    "deepseek-v4-pro",
    "deepseek-v4.1-flash",
    "glm-5.2",
    "glm-5.3",
    "glm-5.3-flash",
    "glm-5.3-flashx",
    "glm-5.4",
    "hy4flash",
    "hy4flash-free",
    "hy4std",
    "kimi-k2.8-preview",
    "kimi-k3-2",
    "kimi-k3.1-pro",
    "kimi-k3.1-pro-highspeed",
    "kimi-k3.2-flash",
    "mimo-v2.6-pro",
    "minimax-m3-pay",
    "minimax-m3.1-flash",
    "minimax-m4",
    "minimax-m4-highspeed",
    "qwen4-max",
    "space-bunny",
    "step-5",
];

/// Client identity aligned with CodeBuddy CLI 2.191.5. The CLI's
/// UserAgentHttpInterceptor sends both platform and product segments; IDE
/// headers alone no longer suffice for CN channel verification. Keep their
/// versions together, and do not claim a Node/Python SDK runtime.
const IDE_TYPE: &str = "CLI";
const IDE_VERSION: &str = "2.191.5";
const AGENT_INTENT: &str = "craft";
const AGENT_TYPE: &str = "main";
const AGENT_CORE: &str = "agent-cli";
const FEATURE_MODULE: &str = "cli_local";
const CLIENT_PRODUCT: &str = "CodeBuddy";
const PRODUCT_DEPLOYMENT: &str = "SaaS";
/// The runtime this Endpoint claims: the CLI's local-conversation form. The
/// caller's agent loop and tool execution happen on its own machine, not in a
/// CodeBuddy cloud sandbox or between agents, so the request presents the
/// `local-agent` form rather than the CLI's `other` fallback for an unstated
/// runtime. The service's other runtimes are `cloud-agent` and `agent-agent`.
const AGENT_RUNTIME: &str = "local-agent";

/// Header names CodeBuddy clients use. Header names are case-insensitive on the
/// wire and `HeaderName::from_static` requires lowercase, so these are written
/// lowercase; the official clients spell the same names in title case.
const HEADER_IDE_TYPE: &str = "x-ide-type";
const HEADER_IDE_NAME: &str = "x-ide-name";
const HEADER_IDE_VERSION: &str = "x-ide-version";
const HEADER_AGENT_INTENT: &str = "x-agent-intent";
const HEADER_AGENT_TYPE: &str = "x-agent-type";
const HEADER_AGENT_RUNTIME: &str = "x-agent-runtime";
const HEADER_AGENT_CORE: &str = "x-agent-core";
const HEADER_FEATURE_MODULE: &str = "x-feature-module";
const HEADER_CLIENT_VERSION: &str = "x-client-version";
const HEADER_CLIENT_PLATFORM: &str = "x-client-platform";
const HEADER_CLIENT_PRODUCT: &str = "x-client-product";
const HEADER_PRODUCT: &str = "x-product";
const HEADER_CONVERSATION_ID: &str = "x-conversation-id";
const HEADER_CONVERSATION_REQUEST_ID: &str = "x-conversation-request-id";
const HEADER_CONVERSATION_MESSAGE_ID: &str = "x-conversation-message-id";
const HEADER_REQUEST_ID: &str = "x-request-id";
const HEADER_USER_ID: &str = "x-user-id";

/// Headers this Endpoint owns because it derives them from the request and the
/// configured key, so an inbound copy is stale by definition. A caller's
/// conversation identifiers describe the caller's session, not this exchange,
/// and a caller's `X-User-Id` must never name an identity on this account.
const ENDPOINT_OWNED_HEADERS: &[&str] = &[
    "x-ide-type",
    "x-ide-name",
    "x-ide-version",
    "x-agent-intent",
    "x-agent-type",
    "x-agent-runtime",
    "x-agent-core",
    "x-feature-module",
    "x-client-version",
    "x-client-platform",
    "x-client-product",
    "x-product",
    "x-conversation-id",
    "x-conversation-request-id",
    "x-conversation-message-id",
    "x-request-id",
    "x-user-id",
    "user-agent",
];

pub fn metadata() -> Extension {
    Extension {
        id: ID,
        name: "Tencent CodeBuddy",
        version: env!("CARGO_PKG_VERSION"),
        api_version: EXTENSION_API_VERSION,
        description: "Adds a Tencent CodeBuddy CN Endpoint type with an API key of your own and a configurable base URL.",
        hooks: &[HookStage::ProviderEndpoint],
    }
}

pub static ENDPOINT: CodeBuddyEndpoint = CodeBuddyEndpoint;

pub struct CodeBuddyEndpoint;

impl ProviderEndpoint for CodeBuddyEndpoint {
    fn extension_id(&self) -> &'static str {
        ID
    }

    fn endpoint_type(&self) -> ProviderEndpointType {
        ProviderEndpointType {
            id: ENDPOINT_TYPE,
            display_name: "CodeBuddy (CN)",
            description: "Tencent CodeBuddy CN chat completions with an API key",
            default_endpoint_id: "codebuddy",
            // The administrator supplies the base URL, so this Endpoint type
            // fixes no connection and the console leaves the field editable.
            fixed_base_url: None,
            upstream_protocol: Protocol::OpenAiChatCompletions,
            // The service answers a chat completion with SSE and refuses a
            // non-streaming request, so a successful response is an event
            // stream regardless of what the caller asked for.
            always_event_stream: true,
            surfaces: &[Protocol::OpenAiChatCompletions],
            credential_kinds: CREDENTIAL_KINDS,
            sign_in: None,
            deprecated: false,
        }
    }

    fn models(&self) -> &'static [&'static str] {
        MODELS
    }

    fn prepare_request(&self, request: ProviderEndpointRequest<'_>) -> Result<(), String> {
        let credential = request
            .credential
            .ok_or_else(|| "This CodeBuddy Endpoint has no API key configured".to_owned())?;
        let ProviderEndpointMaterial::Secret { secret } = credential.material else {
            return Err("A CodeBuddy Endpoint needs a pasted API key".to_owned());
        };

        // Read the caller's conversation and correlation values before clearing
        // the headers this Endpoint owns. A caller that maintains a conversation
        // keeps its boundary; a caller that leaves any other owned header in
        // place still cannot override the value written below.
        let caller = CallerIdentifiers::from_headers(request.headers);

        strip_endpoint_owned_headers(request.headers);
        write_credentials(request.headers, secret)?;
        write_client_identity(request.headers, caller);
        write_chat_body(request.body)?;

        Ok(())
    }
}

/// Removes gateway-internal markers and headers this Endpoint is about to
/// author. This runs after Header Hooks, so caller headers and configured
/// defaults cannot leak Yabane markers or override this client's identity.
/// Header names in a `HeaderMap` are already lowercase.
fn strip_endpoint_owned_headers(headers: &mut HeaderMap) {
    let stale: Vec<HeaderName> = headers
        .keys()
        .filter(|name| {
            let name = name.as_str();
            ENDPOINT_OWNED_HEADERS.contains(&name) || name.starts_with("x-yabane-")
        })
        .cloned()
        .collect();
    for name in stale {
        headers.remove(name);
    }
}

/// Installs authentication and the identity derived from the configured key.
///
/// The key authenticates as itself; CodeBuddy does not exchange it for a token.
/// `X-User-Id` is metadata the official client sends as `anonymous_` plus the
/// key's last eight characters, which is a fragment of the key rather than a
/// separate secret and is derived here only so a request resembles the client
/// that owns the credential.
fn write_credentials(headers: &mut HeaderMap, secret: &str) -> Result<(), String> {
    headers.insert(
        header::AUTHORIZATION,
        HeaderValue::from_str(&format!("Bearer {secret}")).map_err(|_| {
            "The configured CodeBuddy API key is not a valid header value".to_owned()
        })?,
    );
    headers.insert(
        HeaderName::from_static(HEADER_USER_ID),
        HeaderValue::from_str(&anonymous_user_id(secret))
            .map_err(|_| "Could not derive an identity from the configured API key".to_owned())?,
    );
    Ok(())
}

/// `anonymous_` followed by the key's last eight characters, as the official
/// client identifies an API-key session. A key shorter than eight characters
/// yields the whole key rather than a fabricated suffix.
fn anonymous_user_id(secret: &str) -> String {
    let suffix = if secret.len() > 8 {
        &secret[secret.len() - 8..]
    } else {
        secret
    };
    format!("anonymous_{suffix}")
}

/// Identifiers a caller already stated, read before this Endpoint replaces the
/// headers that carry them.
#[derive(Default)]
struct CallerIdentifiers {
    /// The caller's conversation boundary. CodeBuddy's own clients keep this
    /// stable across the exchanges of one conversation, so a caller that states
    /// one is understood as continuing that conversation rather than starting a
    /// new one on every request.
    conversation_id: Option<String>,
    /// The caller's per-exchange identifier. The service echoes it back as the
    /// response `id`, so preserving it keeps a caller's own tracing intact.
    request_id: Option<String>,
}

impl CallerIdentifiers {
    fn from_headers(headers: &HeaderMap) -> Self {
        let read = |name: &str| {
            headers
                .get(name)
                .and_then(|value| value.to_str().ok())
                .filter(|value| !value.is_empty())
                .map(str::to_owned)
        };
        Self {
            conversation_id: read(HEADER_CONVERSATION_ID),
            request_id: read(HEADER_REQUEST_ID),
        }
    }
}

/// States Yabane as the CodeBuddy client it proxies as, and answers with the
/// request identifiers the service echoes back.
///
/// `prepare_request` is given no conversation state, so a caller's own
/// conversation and request identifiers are the only boundary available: the
/// caller keeps the conversation it declared, and an exchange with no declared
/// conversation is its own. The message identifier is always fresh, because it
/// names this exchange and nothing else.
fn client_os_platform() -> Option<&'static str> {
    match std::env::consts::OS {
        "macos" => Some("macos"),
        "windows" => Some("windows"),
        "linux" => Some("linux"),
        _ => None,
    }
}

fn write_client_identity(headers: &mut HeaderMap, caller: CallerIdentifiers) {
    let message_id = generated_message_id();
    let conversation_id = caller.conversation_id.unwrap_or_else(|| message_id.clone());
    let request_id = caller.request_id.unwrap_or_else(|| message_id.clone());
    let header = |name: &'static str, value: &str| {
        (
            HeaderName::from_static(name),
            HeaderValue::from_str(value).unwrap_or_else(|_| HeaderValue::from_static("")),
        )
    };
    for (name, value) in [
        header(HEADER_REQUEST_ID, &request_id),
        header(HEADER_CONVERSATION_MESSAGE_ID, &message_id),
        header(HEADER_CONVERSATION_ID, &conversation_id),
        header(HEADER_CONVERSATION_REQUEST_ID, &message_id),
        header(HEADER_IDE_TYPE, IDE_TYPE),
        header(HEADER_IDE_NAME, IDE_TYPE),
        header(HEADER_IDE_VERSION, IDE_VERSION),
        header(
            "user-agent",
            &format!("{IDE_TYPE}/{IDE_VERSION} CodeBuddy/{IDE_VERSION}"),
        ),
        header(HEADER_AGENT_INTENT, AGENT_INTENT),
        header(HEADER_AGENT_TYPE, AGENT_TYPE),
        header(HEADER_AGENT_RUNTIME, AGENT_RUNTIME),
        header(HEADER_AGENT_CORE, AGENT_CORE),
        header(HEADER_FEATURE_MODULE, FEATURE_MODULE),
        header(HEADER_CLIENT_VERSION, IDE_VERSION),
        header(HEADER_CLIENT_PRODUCT, CLIENT_PRODUCT),
        header(HEADER_PRODUCT, PRODUCT_DEPLOYMENT),
    ] {
        headers.insert(name, value);
    }
    if let Some(platform) = client_os_platform() {
        headers.insert(
            HeaderName::from_static(HEADER_CLIENT_PLATFORM),
            HeaderValue::from_static(platform),
        );
    }
}

/// The message identifier for one exchange, in the shape the official client
/// sends: a UUIDv7 encoded as 32 lowercase hexadecimal characters with no
/// hyphens. The service validates that shape, and a UUIDv7 leads with a
/// millisecond timestamp so successive exchanges increase instead of colliding
/// the way a random identifier can.
fn generated_message_id() -> String {
    uuid::Uuid::now_v7().simple().to_string()
}

/// Applies this Endpoint's declared streaming and instruction-role adaptation.
/// Neither constraint is inferred from a model name; other Endpoint types keep
/// their own wire behavior. Instructions stay separate and in their original order.
fn write_chat_body(body: &mut Vec<u8>) -> Result<(), String> {
    let mut value: serde_json::Value = serde_json::from_slice(body)
        .map_err(|error| format!("The request body is not valid JSON: {error}"))?;
    let object = value
        .as_object_mut()
        .ok_or_else(|| "The request body must be a JSON object".to_owned())?;
    object.insert("stream".to_owned(), serde_json::Value::Bool(true));
    if let Some(messages) = object
        .get_mut("messages")
        .and_then(serde_json::Value::as_array_mut)
    {
        for message in messages {
            if let Some(role) = message.get_mut("role")
                && role.as_str() == Some("developer")
            {
                *role = serde_json::Value::String("system".to_owned());
            }
        }
    }
    let encoded = serde_json::to_vec(&value)
        .map_err(|error| format!("Could not serialize the request: {error}"))?;
    *body = encoded;
    Ok(())
}

/// The base URL a new Endpoint of this type suggests. Exposed for the console
/// and tests; the administrator remains free to change it.
pub const SUGGESTED_BASE_URL: &str = DEFAULT_BASE_URL_HINT;

#[cfg(test)]
mod tests {
    use http::{HeaderMap, HeaderValue};
    use yabane_extension_api::{
        Protocol, ProviderEndpoint, ProviderEndpointMaterial, ProviderEndpointRequest,
    };

    use super::{
        AGENT_CORE, AGENT_INTENT, AGENT_RUNTIME, AGENT_TYPE, CLIENT_PRODUCT, CodeBuddyEndpoint,
        ENDPOINT_TYPE, FEATURE_MODULE, IDE_TYPE, IDE_VERSION, PRODUCT_DEPLOYMENT,
        anonymous_user_id, client_os_platform,
    };

    fn request<'a>(
        headers: &'a mut HeaderMap,
        body: &'a mut Vec<u8>,
        secret: &'a str,
    ) -> ProviderEndpointRequest<'a> {
        ProviderEndpointRequest {
            headers,
            body,
            target_path: Box::leak(Box::new(String::from("/v1/chat/completions"))),
            credential: Some(yabane_extension_api::ProviderEndpointCredential {
                kind: "codebuddy_api_key",
                material: ProviderEndpointMaterial::Secret { secret },
            }),
        }
    }

    fn prepare(headers: &mut HeaderMap, body: &mut Vec<u8>, secret: &str) {
        CodeBuddyEndpoint
            .prepare_request(request(headers, body, secret))
            .expect("request preparation succeeds");
    }

    /// ENDPOINT-45: the declaration fixes no connection and serves Chat only, so
    /// the administrator supplies the deployment's base URL and keeps it editable.
    #[test]
    fn the_declaration_owns_no_connection_and_serves_chat_only() {
        let declaration = CodeBuddyEndpoint.endpoint_type();
        assert_eq!(declaration.id, ENDPOINT_TYPE);
        assert!(
            declaration.fixed_base_url.is_none(),
            "an administrator supplies the base URL, so the console must keep it editable"
        );
        assert_eq!(
            declaration.upstream_protocol,
            Protocol::OpenAiChatCompletions
        );
        assert_eq!(declaration.surfaces, &[Protocol::OpenAiChatCompletions]);
        assert!(declaration.always_event_stream);
        assert_eq!(declaration.credential_kinds.len(), 1);
        assert!(declaration.sign_in.is_none());
    }

    /// ENDPOINT-45: the catalog uses the CN CLI snapshot rather than all config
    /// entries, so unadvertised legacy, overseas, and auxiliary IDs stay absent.
    #[test]
    fn the_catalog_matches_the_cn_cli_advertisement() {
        let models = CodeBuddyEndpoint.models();
        assert!(!models.is_empty());
        for overseas in ["gpt-5.5", "gpt-5.4", "gemini-3.1-pro", "gemini-3.0-flash"] {
            assert!(
                !models.contains(&overseas),
                "{overseas} is refused for an API key and must not be offered"
            );
        }
        for auxiliary in [
            "codewise-completions",
            "codewise-rewrite",
            "codewise-jump",
            "nes-gf",
            "hunyuan-image-alpha",
        ] {
            assert!(
                !models.contains(&auxiliary),
                "{auxiliary} does not serve chat completions"
            );
        }
        assert_eq!(
            models,
            &[
                "auto",
                "deepseek-v4-pro",
                "deepseek-v4.1-flash",
                "glm-5.2",
                "glm-5.3",
                "glm-5.3-flash",
                "glm-5.3-flashx",
                "glm-5.4",
                "hy4flash",
                "hy4flash-free",
                "hy4std",
                "kimi-k2.8-preview",
                "kimi-k3-2",
                "kimi-k3.1-pro",
                "kimi-k3.1-pro-highspeed",
                "kimi-k3.2-flash",
                "mimo-v2.6-pro",
                "minimax-m3-pay",
                "minimax-m3.1-flash",
                "minimax-m4",
                "minimax-m4-highspeed",
                "qwen4-max",
                "space-bunny",
                "step-5",
            ]
        );
        assert_eq!(IDE_VERSION, "2.191.5");
    }

    /// PROXY-64: every request carries the configured key and the identity derived
    /// from it, plus the client-identification headers the service expects.
    #[test]
    fn every_request_carries_the_configured_key_and_a_derived_identity() {
        let mut headers = HeaderMap::new();
        let mut body = br#"{"model":"glm-5.0","messages":[]}"#.to_vec();
        prepare(&mut headers, &mut body, "ck_examplekey12345678");

        assert_eq!(headers["authorization"], "Bearer ck_examplekey12345678");
        assert_eq!(headers["x-user-id"], "anonymous_12345678");
        assert_eq!(headers["x-ide-type"], IDE_TYPE);
        assert_eq!(headers["x-ide-name"], IDE_TYPE);
        assert_eq!(headers["x-ide-version"], IDE_VERSION);
        assert_eq!(
            headers["user-agent"],
            format!("{IDE_TYPE}/{IDE_VERSION} CodeBuddy/{IDE_VERSION}")
        );
        assert_eq!(headers["x-agent-intent"], AGENT_INTENT);
        assert_eq!(headers["x-agent-type"], AGENT_TYPE);
        assert_eq!(headers["x-agent-runtime"], AGENT_RUNTIME);
        assert_eq!(headers["x-agent-core"], AGENT_CORE);
        assert_eq!(headers["x-feature-module"], FEATURE_MODULE);
        assert_eq!(headers["x-client-version"], IDE_VERSION);
        assert_eq!(headers["x-client-product"], CLIENT_PRODUCT);
        assert_eq!(headers["x-product"], PRODUCT_DEPLOYMENT);
        assert_eq!(
            headers
                .get("x-client-platform")
                .and_then(|v| v.to_str().ok()),
            client_os_platform()
        );
    }

    /// A key shorter than the suffix this Endpoint reports is used whole rather
    /// than padded or truncated into a value that names no real key.
    #[test]
    fn a_short_key_yields_a_whole_key_identity() {
        assert_eq!(anonymous_user_id("short"), "anonymous_short");
        assert_eq!(anonymous_user_id("exactly8"), "anonymous_exactly8");
        assert_eq!(anonymous_user_id("longerthaneight"), "anonymous_haneight");
    }

    /// PROXY-64: a body without `stream` is refused by the service with `11101`, so
    /// the prepared body must always ask for a stream.
    #[test]
    fn a_non_streaming_body_is_prepared_as_streaming() {
        let mut headers = HeaderMap::new();
        let mut body = br#"{"model":"glm-5.0","messages":[]}"#.to_vec();
        prepare(&mut headers, &mut body, "ck_examplekey12345678");
        let value: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(value["stream"], serde_json::Value::Bool(true));
        assert_eq!(value["model"], "glm-5.0");
    }

    #[test]
    fn an_explicitly_false_stream_is_still_prepared_as_streaming() {
        let mut headers = HeaderMap::new();
        let mut body = br#"{"stream":false,"model":"glm-5.0"}"#.to_vec();
        prepare(&mut headers, &mut body, "ck_examplekey12345678");
        let value: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(value["stream"], serde_json::Value::Bool(true));
    }

    /// PROXY-64: a caller must not be able to name an identity or a client version
    /// on the request this Endpoint sends. A caller's declared conversation boundary
    /// is a different thing and is covered by its own test: it is the one owned
    /// header this Endpoint keeps.
    #[test]
    fn a_caller_cannot_state_an_identity_or_a_client_version() {
        let mut headers = HeaderMap::new();
        headers.insert("x-user-id", HeaderValue::from_static("someone-else"));
        headers.insert("x-ide-version", HeaderValue::from_static("9.9.9"));
        headers.insert("x-ide-type", HeaderValue::from_static("VSCode"));
        headers.insert("x-agent-type", HeaderValue::from_static("subagent"));
        headers.insert("x-agent-intent", HeaderValue::from_static("ask"));
        headers.insert("x-agent-runtime", HeaderValue::from_static("cloud-agent"));
        headers.insert("x-agent-core", HeaderValue::from_static("other-core"));
        headers.insert("x-feature-module", HeaderValue::from_static("other_module"));
        headers.insert("x-client-version", HeaderValue::from_static("0.0.1"));
        headers.insert("x-client-platform", HeaderValue::from_static("unknown"));
        headers.insert("x-client-product", HeaderValue::from_static("Other"));
        headers.insert("x-product", HeaderValue::from_static("Other"));
        headers.insert("User-Agent", HeaderValue::from_static("caller-agent"));
        headers.append(
            "user-agent",
            HeaderValue::from_static("second-caller-agent"),
        );
        let markers = [
            "X-Yabane-Request-Id",
            "x-yabane-error-origin",
            "X-Yabane-Protocol-Conversion",
            "x-yabane-custom",
        ];
        for name in markers {
            headers.insert(name, HeaderValue::from_static("internal-marker"));
        }
        headers.append("x-yabane-custom", HeaderValue::from_static("second-marker"));
        // A header this Endpoint does not own is left for the caller.
        headers.insert("x-caller-note", HeaderValue::from_static("kept"));

        let mut body = br#"{"model":"glm-5.0","messages":[]}"#.to_vec();
        prepare(&mut headers, &mut body, "ck_examplekey12345678");

        assert_eq!(headers["x-user-id"], "anonymous_12345678");
        assert_eq!(headers["x-ide-version"], IDE_VERSION);
        assert_eq!(headers["x-ide-type"], IDE_TYPE);
        assert_eq!(headers["x-agent-type"], AGENT_TYPE);
        assert_eq!(headers["x-agent-intent"], AGENT_INTENT);
        assert_eq!(headers["x-agent-runtime"], AGENT_RUNTIME);
        assert_eq!(headers["x-agent-core"], AGENT_CORE);
        assert_eq!(headers["x-feature-module"], FEATURE_MODULE);
        assert_eq!(headers["x-client-version"], IDE_VERSION);
        assert_eq!(headers["x-client-product"], CLIENT_PRODUCT);
        assert_eq!(headers["x-product"], PRODUCT_DEPLOYMENT);
        assert_eq!(
            headers
                .get("x-client-platform")
                .and_then(|v| v.to_str().ok()),
            client_os_platform()
        );
        assert_eq!(
            headers["user-agent"],
            format!("{IDE_TYPE}/{IDE_VERSION} CodeBuddy/{IDE_VERSION}")
        );
        assert_eq!(headers.get_all("user-agent").iter().count(), 1);
        for name in markers {
            assert!(
                !headers.contains_key(name),
                "{name} must not reach CodeBuddy"
            );
        }
        assert_eq!(headers["x-caller-note"], "kept");
    }

    /// PROXY-64 / PROXY-65: only streaming and exact developer roles change;
    /// separate instructions, structured content, tool history and controls survive.
    #[test]
    fn chat_adaptation_preserves_messages_tools_and_parameters() {
        let mut expected = serde_json::json!({
            "model": "auto",
            "messages": [
                {"role": "system", "content": "existing instructions"},
                {"role": "developer", "content": "first instructions", "name": "app"},
                {"role": "user", "content": [{"type": "text", "text": "developer"}]},
                {"role": "assistant", "content": null, "reasoning_content": "kept", "tool_calls": [
                    {"id": "call-1", "type": "function", "function": {"name": "lookup", "arguments": "{ }"}}
                ]},
                {"role": "tool", "tool_call_id": "call-1", "content": "result"},
                {"role": "developer", "content": [{"type": "text", "text": "later instructions"}],
                 "metadata": {"role": "developer"}},
                {"role": "Developer", "content": "leave unknown roles to the Provider"},
                {"content": "no role"},
                {"role": null},
                "developer"
            ],
            "tools": [{"type": "function", "function": {
                "name": "lookup", "parameters": {"type": "object"}
            }}],
            "tool_choice": "auto",
            "max_tokens": 32,
            "temperature": 0.42,
            "reasoning_effort": "low",
            "stream": false
        });
        let mut headers = HeaderMap::new();
        let mut body = serde_json::to_vec(&expected).unwrap();
        prepare(&mut headers, &mut body, "ck_examplekey12345678");

        expected["stream"] = serde_json::Value::Bool(true);
        expected["messages"][1]["role"] = serde_json::json!("system");
        expected["messages"][5]["role"] = serde_json::json!("system");
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&body).unwrap(),
            expected
        );
    }

    /// PROXY-65: role adaptation is not a message validator or a fallback;
    /// an absent or non-array messages field is left for the Provider to handle.
    #[test]
    fn absent_or_non_array_messages_are_not_normalized() {
        for messages in [
            None,
            Some(serde_json::Value::Null),
            Some(serde_json::json!("developer")),
            Some(serde_json::json!({"role": "developer", "content": "kept"})),
        ] {
            let mut expected = serde_json::json!({"model": "auto", "stream": true});
            if let Some(messages) = messages {
                expected["messages"] = messages;
            }
            let mut headers = HeaderMap::new();
            let mut body = serde_json::to_vec(&expected).unwrap();
            prepare(&mut headers, &mut body, "ck_examplekey12345678");
            assert_eq!(
                serde_json::from_slice::<serde_json::Value>(&body).unwrap(),
                expected
            );
        }
    }

    /// The identifiers this Endpoint states are always present and never empty,
    /// because the service addresses a chat request by them.
    #[test]
    fn every_stated_identifier_is_present_and_non_empty() {
        let mut headers = HeaderMap::new();
        let mut body = br#"{"model":"glm-5.0"}"#.to_vec();
        prepare(&mut headers, &mut body, "ck_examplekey12345678");
        for name in [
            "x-request-id",
            "x-conversation-id",
            "x-conversation-request-id",
            "x-conversation-message-id",
        ] {
            let value = headers[name].to_str().unwrap();
            assert!(!value.is_empty(), "{name} was left empty");
        }
    }

    /// An Endpoint with no key cannot be prepared, and the request fails
    /// instead of being sent anonymously.
    #[test]
    fn a_missing_key_is_reported_rather_than_sent_anonymously() {
        let mut headers = HeaderMap::new();
        let mut body = br#"{"model":"glm-5.0"}"#.to_vec();
        let mut request = request(&mut headers, &mut body, "unused");
        request.credential = None;
        let error = CodeBuddyEndpoint.prepare_request(request).unwrap_err();
        assert!(error.contains("no API key"));
        assert!(!headers.contains_key("authorization"));
    }

    /// Only the declared kind is accepted, so a subscription-shaped material
    /// cannot be mistaken for this Endpoint's pasted key.
    #[test]
    fn subscription_material_is_rejected() {
        let mut headers = HeaderMap::new();
        let mut body = br#"{"model":"glm-5.0"}"#.to_vec();
        let mut request = request(&mut headers, &mut body, "unused");
        request.credential = Some(yabane_extension_api::ProviderEndpointCredential {
            kind: "codebuddy_api_key",
            material: ProviderEndpointMaterial::Subscription {
                access_token: "token",
                account_id: "account",
            },
        });
        let error = CodeBuddyEndpoint.prepare_request(request).unwrap_err();
        assert!(error.contains("pasted API key"));
    }

    /// A body that is not a JSON object fails visibly instead of being sent
    /// unchanged to a service that would reject it.
    #[test]
    fn a_body_that_is_not_a_json_object_is_reported() {
        let mut headers = HeaderMap::new();
        let mut body = b"not json".to_vec();
        let error = CodeBuddyEndpoint
            .prepare_request(request(&mut headers, &mut body, "ck_examplekey12345678"))
            .unwrap_err();
        assert!(error.contains("not valid JSON"), "{error}");
    }

    /// PROXY-64: a caller's own correlation value survives, because the service
    /// echoes `X-Request-Id` back as the response `id` and a caller tracing its own
    /// exchanges must be able to match them.
    #[test]
    fn a_caller_request_id_is_preserved_when_present() {
        let mut headers = HeaderMap::new();
        headers.insert("x-request-id", HeaderValue::from_static("caller-trace"));
        let mut body = br#"{"model":"glm-5.0"}"#.to_vec();
        prepare(&mut headers, &mut body, "ck_examplekey12345678");
        assert_eq!(headers["x-request-id"], "caller-trace");
        // The message identifier still names this exchange alone.
        assert_ne!(headers["x-conversation-message-id"], "caller-trace");
        assert_ne!(headers["x-conversation-request-id"], "caller-trace");
    }

    /// PROXY-64: a conversation the caller declared is kept, so several exchanges of
    /// one conversation are not reported to the service as unrelated sessions.
    #[test]
    fn a_declared_conversation_is_continued() {
        let mut headers = HeaderMap::new();
        headers.insert(
            "x-conversation-id",
            HeaderValue::from_static("0e37df36f0e23361ad6e1b6f1a9f11b9"),
        );
        let mut body = br#"{"model":"glm-5.0"}"#.to_vec();
        prepare(&mut headers, &mut body, "ck_examplekey12345678");
        assert_eq!(
            headers["x-conversation-id"],
            "0e37df36f0e23361ad6e1b6f1a9f11b9"
        );
    }

    /// PROXY-64: each exchange gets its own message identifier in the shape the
    /// service validates, and an exchange that declared no conversation is a
    /// conversation of its own.
    #[test]
    fn a_generated_identifier_is_a_fresh_uuid_v7() {
        let mut first = HeaderMap::new();
        let mut first_body = br#"{"model":"glm-5.0"}"#.to_vec();
        prepare(&mut first, &mut first_body, "ck_examplekey12345678");

        let mut second = HeaderMap::new();
        let mut second_body = br#"{"model":"glm-5.0"}"#.to_vec();
        prepare(&mut second, &mut second_body, "ck_examplekey12345678");

        let first_id = first["x-conversation-message-id"].to_str().unwrap();
        let second_id = second["x-conversation-message-id"].to_str().unwrap();
        assert_ne!(
            first_id, second_id,
            "each exchange names itself with its own identifier"
        );
        // 32 lowercase hex characters with no hyphens, as the official client
        // encodes them, with a version-7 UUID in the 13th digit and an RFC 4122
        // variant in the 17th, which is the shape the service validates.
        for value in [first_id, second_id] {
            assert_eq!(value.len(), 32, "{value}");
            assert!(
                value
                    .chars()
                    .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase()),
                "{value}"
            );
            assert_eq!(value.as_bytes()[12], b'7', "{value}");
            assert!(
                matches!(value.as_bytes()[16], b'8' | b'9' | b'a' | b'b'),
                "{value}"
            );
        }

        // The message identifier is also the request identifier, and an
        // exchange with no declared conversation is a conversation of its own.
        assert_eq!(first["x-request-id"], first_id);
        assert_eq!(first["x-conversation-request-id"], first_id);
        assert_eq!(first["x-conversation-id"], first_id);
    }
}
