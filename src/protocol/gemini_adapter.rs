//! Explicit adapter from the OpenAI and Anthropic caller surfaces to a native
//! Gemini upstream (GEMINI-07..GEMINI-10).
//!
//! Requests reuse the Chat shape the other adapters already produce, then build
//! a fresh Gemini body: Gemini rejects unknown JSON fields, so nothing without
//! a Gemini equivalent is forwarded. Gemini thought signatures cannot travel
//! through Chat, so they are collected from the caller's own opaque fields
//! before that step and re-attached to the function calls they belong to.

use std::collections::HashMap;

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use serde_json::{Map, Value, json};

use super::{
    CanonicalResponse, CanonicalToolCall, Protocol, ResponseTermination, anthropic_to_chat, object,
    responses_to_chat, string_field,
};

/// Marks a caller-held value as a Gemini thought signature issued by Yabane.
/// Only values carrying it are returned to Gemini, and they are never relabeled
/// as another Provider's reasoning state.
const SIGNATURE_PREFIX: &str = "yabane-gemini-v1:";

/// Google's documented value for a function call whose thought signature is
/// unavailable, e.g. a call that came from a Chat caller or another Provider.
const SKIP_SIGNATURE_VALIDATOR: &str = "skip_thought_signature_validator";

const THINKING_LEVELS: [&str; 4] = ["minimal", "low", "medium", "high"];

/// Binds the signature to its call ID, so replay does not depend on item order.
/// The Provider's base64 text is kept verbatim rather than decoded/re-encoded.
pub(crate) fn encode_signature(call_id: &str, signature: &str) -> String {
    format!(
        "{SIGNATURE_PREFIX}{}:{signature}",
        URL_SAFE_NO_PAD.encode(call_id)
    )
}

fn decode_signature(value: &str) -> Option<(String, String)> {
    let (call_id, signature) = value.strip_prefix(SIGNATURE_PREFIX)?.split_once(':')?;
    let call_id = String::from_utf8(URL_SAFE_NO_PAD.decode(call_id).ok()?).ok()?;
    (!call_id.is_empty() && !signature.is_empty()).then(|| (call_id, signature.to_owned()))
}

/// A Gemini function call may omit its ID; callers need one to pair results.
pub(crate) fn generated_call_id() -> String {
    format!(
        "call_{:016x}{:08x}",
        rand::random::<u64>(),
        rand::random::<u32>()
    )
}

/// Gemini finish reasons that have a portable meaning; any other reason fails
/// conversion instead of being reported as a normal stop (PROXY-48). The
/// Provider's reason text is not echoed: Activity records it separately.
pub(crate) fn termination(reason: &str) -> Result<ResponseTermination, String> {
    let portable = match reason {
        "STOP" => "stop",
        "MAX_TOKENS" => "max_tokens",
        "SAFETY"
        | "RECITATION"
        | "BLOCKLIST"
        | "PROHIBITED_CONTENT"
        | "SPII"
        | "IMAGE_SAFETY"
        | "IMAGE_PROHIBITED_CONTENT"
        | "IMAGE_RECITATION" => "content_filter",
        _ => {
            return Err(
                "Provider Gemini finish reason has no equivalent in the caller protocol".to_owned(),
            );
        }
    };
    Ok(ResponseTermination::from_reason(Some(portable.to_owned())))
}

/// Inclusive input, its cached subset, output including thought tokens, and the
/// thought-token subset when reported, matching Activity's Gemini accounting
/// (GEMINI-05).
pub(crate) fn usage(usage: Option<&Value>) -> Option<(u64, u64, u64, Option<u64>)> {
    let usage = usage?;
    let count = |name: &str| usage.get(name).and_then(Value::as_u64).unwrap_or(0);
    Some((
        count("promptTokenCount"),
        count("cachedContentTokenCount"),
        count("candidatesTokenCount").saturating_add(count("thoughtsTokenCount")),
        usage.get("thoughtsTokenCount").and_then(Value::as_u64),
    ))
}

/// A visible text part, excluding thought summaries (PROXY-55).
pub(crate) fn visible_text(part: &Value) -> Option<&str> {
    if part.get("thought").and_then(Value::as_bool) == Some(true) {
        return None;
    }
    part.get("text").and_then(Value::as_str)
}

/// One Gemini function call part as caller-facing call ID, name, arguments and
/// the tagged signature, if the Provider attached one.
pub(crate) fn function_call(part: &Value) -> Option<(String, String, Value, Option<String>)> {
    let call = part.get("functionCall")?;
    let id = call
        .get("id")
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty())
        .map_or_else(generated_call_id, str::to_owned);
    let arguments = call.get("args").cloned().unwrap_or_else(|| json!({}));
    let signature = part
        .get("thoughtSignature")
        .and_then(Value::as_str)
        .filter(|signature| !signature.is_empty())
        .map(|signature| encode_signature(&id, signature));
    Some((id, string_field(call, "name"), arguments, signature))
}

pub(super) fn response(value: Value) -> Result<CanonicalResponse, String> {
    let mut response = CanonicalResponse {
        id: string_field(&value, "responseId"),
        model: string_field(&value, "modelVersion"),
        ..CanonicalResponse::default()
    };
    if let Some((input, cached, output, reasoning)) = usage(value.get("usageMetadata")) {
        response.input_tokens = input;
        response.cached_tokens = cached;
        response.output_tokens = output;
        response.reasoning_tokens = reasoning;
    }
    let Some(candidate) = value.pointer("/candidates/0") else {
        // A blocked prompt has feedback and no candidate.
        if value.pointer("/promptFeedback/blockReason").is_some() {
            response.termination = ResponseTermination::from_reason(Some("content_filter".into()));
            return Ok(response);
        }
        return Err("Provider Gemini response has no candidate".to_owned());
    };
    for part in candidate
        .pointer("/content/parts")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        if let Some((id, name, arguments, signature)) = function_call(part) {
            response.tool_calls.push(CanonicalToolCall {
                id,
                name,
                arguments,
                signature,
            });
        } else if let Some(text) = visible_text(part) {
            response.text.push_str(text);
        }
    }
    let reason = candidate
        .get("finishReason")
        .and_then(Value::as_str)
        .ok_or_else(|| "Provider Gemini response has no finish reason".to_owned())?;
    response.termination = termination(reason)?;
    Ok(response)
}

pub(super) fn request(value: Value, source: Protocol) -> Result<Value, String> {
    let mut signatures = HashMap::new();
    let mut thinking_budget = None;
    let chat = match source {
        Protocol::OpenAiChat => value,
        Protocol::OpenAiResponses => {
            for item in value
                .get("input")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter(|item| item.get("type").and_then(Value::as_str) == Some("reasoning"))
            {
                collect_signature(item.get("encrypted_content"), &mut signatures);
            }
            responses_to_chat(value)?
        }
        Protocol::AnthropicMessages => {
            for block in value
                .get("messages")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|message| message.get("content").and_then(Value::as_array))
                .flatten()
            {
                match block.get("type").and_then(Value::as_str) {
                    Some("redacted_thinking") => {
                        collect_signature(block.get("data"), &mut signatures);
                    }
                    Some("thinking") => collect_signature(block.get("signature"), &mut signatures),
                    _ => {}
                }
            }
            let thinking = value.get("thinking");
            if thinking
                .and_then(|thinking| thinking.get("type"))
                .and_then(Value::as_str)
                == Some("enabled")
            {
                thinking_budget = thinking
                    .and_then(|thinking| thinking.get("budget_tokens"))
                    .cloned();
            }
            anthropic_to_chat(value)?
        }
        Protocol::Gemini => unreachable!("native Gemini requests are not converted"),
    };
    chat_to_gemini(chat, &signatures, thinking_budget)
}

fn collect_signature(value: Option<&Value>, signatures: &mut HashMap<String, String>) {
    if let Some((call_id, signature)) = value.and_then(Value::as_str).and_then(decode_signature) {
        signatures.insert(call_id, signature);
    }
}

fn chat_to_gemini(
    value: Value,
    signatures: &HashMap<String, String>,
    thinking_budget: Option<Value>,
) -> Result<Value, String> {
    let source = object(value)?;
    let messages = source
        .get("messages")
        .and_then(Value::as_array)
        .ok_or_else(|| "Chat Completions request must contain messages".to_owned())?;
    let (system, contents) = messages_to_contents(messages, signatures)?;
    let mut request = Map::new();
    request.insert("contents".to_owned(), Value::Array(contents));
    if !system.is_empty() {
        request.insert("systemInstruction".to_owned(), json!({"parts": system}));
    }
    if let Some(tools) = present(&source, "tools") {
        let declarations = function_declarations(tools)?;
        if !declarations.is_empty() {
            request.insert(
                "tools".to_owned(),
                json!([{"functionDeclarations": declarations}]),
            );
        }
    }
    if let Some(choice) = present(&source, "tool_choice") {
        request.insert(
            "toolConfig".to_owned(),
            json!({"functionCallingConfig": function_calling_config(choice)?}),
        );
    }
    let config = generation_config(&source, thinking_budget)?;
    if !config.is_empty() {
        request.insert("generationConfig".to_owned(), Value::Object(config));
    }
    Ok(Value::Object(request))
}

fn present<'a>(source: &'a Map<String, Value>, field: &str) -> Option<&'a Value> {
    source.get(field).filter(|value| !value.is_null())
}

fn generation_config(
    source: &Map<String, Value>,
    thinking_budget: Option<Value>,
) -> Result<Map<String, Value>, String> {
    let mut config = Map::new();
    if let Some(limit) =
        present(source, "max_completion_tokens").or_else(|| present(source, "max_tokens"))
    {
        config.insert("maxOutputTokens".to_owned(), limit.clone());
    }
    for (from, to) in [
        ("temperature", "temperature"),
        ("top_p", "topP"),
        ("seed", "seed"),
        ("presence_penalty", "presencePenalty"),
        ("frequency_penalty", "frequencyPenalty"),
    ] {
        if let Some(value) = present(source, from) {
            config.insert(to.to_owned(), value.clone());
        }
    }
    if let Some(stop) = present(source, "stop") {
        config.insert(
            "stopSequences".to_owned(),
            if stop.is_string() {
                json!([stop])
            } else {
                stop.clone()
            },
        );
    }
    if let Some(format) = present(source, "response_format") {
        match format.get("type").and_then(Value::as_str) {
            Some("text") => {}
            Some("json_object") => {
                config.insert("responseMimeType".to_owned(), json!("application/json"));
            }
            Some("json_schema") => {
                config.insert("responseMimeType".to_owned(), json!("application/json"));
                if let Some(schema) = format.pointer("/json_schema/schema") {
                    config.insert("responseJsonSchema".to_owned(), schema.clone());
                }
            }
            _ => {
                return Err("Response format cannot be represented in a Gemini request".to_owned());
            }
        }
    }
    let mut thinking = Map::new();
    if let Some(effort) = present(source, "reasoning_effort") {
        // GEMINI-08: only levels with the same name in Gemini are forwarded, and
        // OpenAI's documented disabled value ("none") sends nothing, matching
        // Anthropic `disabled`; nothing is guessed from the model name.
        match effort.as_str() {
            Some("none") => {}
            Some(level) if THINKING_LEVELS.contains(&level) => {
                thinking.insert("thinkingLevel".to_owned(), json!(level));
            }
            _ => {
                return Err(
                    "Reasoning effort must be none, minimal, low, medium, or high for a Gemini Endpoint"
                        .to_owned(),
                );
            }
        }
    }
    if let Some(budget) = thinking_budget {
        thinking.insert("thinkingBudget".to_owned(), budget);
    }
    if !thinking.is_empty() {
        config.insert("thinkingConfig".to_owned(), Value::Object(thinking));
    }
    Ok(config)
}

fn function_declarations(tools: &Value) -> Result<Vec<Value>, String> {
    let tools = tools
        .as_array()
        .ok_or_else(|| "Tools must be an array".to_owned())?;
    Ok(tools
        .iter()
        .filter(|tool| tool.get("type").and_then(Value::as_str) == Some("function"))
        .map(|tool| {
            let function = &tool["function"];
            let mut declaration = Map::new();
            declaration.insert(
                "name".to_owned(),
                function.get("name").cloned().unwrap_or(Value::Null),
            );
            if let Some(description) = function.get("description").filter(|v| v.is_string()) {
                declaration.insert("description".to_owned(), description.clone());
            }
            // JSON Schema is forwarded as-is rather than rewritten into
            // Gemini's OpenAPI subset.
            if let Some(parameters) = function.get("parameters").filter(|v| !v.is_null()) {
                declaration.insert("parametersJsonSchema".to_owned(), parameters.clone());
            }
            Value::Object(declaration)
        })
        .collect())
}

fn function_calling_config(choice: &Value) -> Result<Value, String> {
    match choice.as_str() {
        Some("auto") => Ok(json!({"mode": "AUTO"})),
        Some("none") => Ok(json!({"mode": "NONE"})),
        Some("required") => Ok(json!({"mode": "ANY"})),
        _ => choice
            .pointer("/function/name")
            .filter(|name| name.is_string())
            .map(|name| json!({"mode": "ANY", "allowedFunctionNames": [name]}))
            .ok_or_else(|| "Tool choice cannot be represented in a Gemini request".to_owned()),
    }
}

fn messages_to_contents(
    messages: &[Value],
    signatures: &HashMap<String, String>,
) -> Result<(Vec<Value>, Vec<Value>), String> {
    let mut system = Vec::new();
    let mut contents = Vec::new();
    // Gemini pairs a function response with its call by name, which Chat
    // results do not repeat.
    let mut call_names: HashMap<String, Value> = HashMap::new();
    for message in messages {
        let role = message
            .get("role")
            .and_then(Value::as_str)
            .unwrap_or("user");
        let content = message.get("content").unwrap_or(&Value::Null);
        match role {
            "system" | "developer" => system.extend(
                content_parts(content)?
                    .into_iter()
                    .filter(|part| part.get("text").is_some()),
            ),
            "user" => push_parts(&mut contents, "user", content_parts(content)?),
            "assistant" => {
                let mut parts = content_parts(content)?;
                if let Some(refusal) = message
                    .get("refusal")
                    .and_then(Value::as_str)
                    .filter(|text| !text.is_empty())
                {
                    parts.push(json!({"text": refusal}));
                }
                let mut first_call = None;
                for call in message
                    .get("tool_calls")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                {
                    let id = string_field(call, "id");
                    let name = call
                        .pointer("/function/name")
                        .cloned()
                        .unwrap_or(Value::Null);
                    let mut function_call = json!({"name": name, "args": call_arguments(call)?});
                    if !id.is_empty() {
                        function_call["id"] = json!(id);
                        call_names.insert(id.clone(), name);
                    }
                    let mut part = json!({"functionCall": function_call});
                    if let Some(signature) = signatures.get(&id) {
                        part["thoughtSignature"] = json!(signature);
                    }
                    first_call.get_or_insert(parts.len());
                    parts.push(part);
                }
                // GEMINI-09: Gemini validates the signature on the first call of
                // each model step; parallel calls after it carry none.
                if let Some(index) = first_call
                    && parts[index].get("thoughtSignature").is_none()
                {
                    parts[index]["thoughtSignature"] = json!(SKIP_SIGNATURE_VALIDATOR);
                }
                push_parts(&mut contents, "model", parts);
            }
            "tool" => {
                let id = string_field(message, "tool_call_id");
                let (output, media) = tool_output(content)?;
                let mut parts = Vec::new();
                if let Some(name) = call_names.get(&id) {
                    parts.push(json!({"functionResponse": {
                        "id": id, "name": name, "response": {"output": output}
                    }}));
                } else if !output.is_empty() {
                    // A result with no known call stays visible as user text,
                    // as it does for Anthropic.
                    parts.push(json!({"text": output}));
                }
                parts.extend(media);
                push_parts(&mut contents, "user", parts);
            }
            _ => {
                return Err(
                    "Chat message role cannot be represented in a Gemini request".to_owned(),
                );
            }
        }
    }
    Ok((system, contents))
}

fn call_arguments(call: &Value) -> Result<Value, String> {
    let invalid = || "Tool call arguments must be a JSON object for a Gemini request".to_owned();
    match call.pointer("/function/arguments") {
        None | Some(Value::Null) => Ok(json!({})),
        Some(Value::String(raw)) if raw.trim().is_empty() => Ok(json!({})),
        Some(Value::String(raw)) => serde_json::from_str::<Value>(raw)
            .ok()
            .filter(Value::is_object)
            .ok_or_else(invalid),
        Some(value) if value.is_object() => Ok(value.clone()),
        Some(_) => Err(invalid()),
    }
}

/// Consecutive Chat messages of one Gemini role share a content, so parallel
/// tool results answer their call batch in a single turn.
fn push_parts(contents: &mut Vec<Value>, role: &str, parts: Vec<Value>) {
    if parts.is_empty() {
        return;
    }
    if let Some(last) = contents.last_mut()
        && last["role"] == role
        && let Some(existing) = last["parts"].as_array_mut()
    {
        existing.extend(parts);
        return;
    }
    contents.push(json!({"role": role, "parts": parts}));
}

fn tool_output(content: &Value) -> Result<(String, Vec<Value>), String> {
    let mut output = String::new();
    let mut media = Vec::new();
    match content {
        Value::Null => {}
        Value::String(text) => output.push_str(text),
        Value::Array(_) => {
            for part in content_parts(content)? {
                match part.get("text").and_then(Value::as_str) {
                    Some(text) => output.push_str(text),
                    None => media.push(part),
                }
            }
        }
        _ => return Err("Tool result content must be a string or array".to_owned()),
    }
    Ok((output, media))
}

fn content_parts(content: &Value) -> Result<Vec<Value>, String> {
    match content {
        Value::Null => Ok(Vec::new()),
        Value::String(text) if text.is_empty() => Ok(Vec::new()),
        Value::String(text) => Ok(vec![json!({"text": text})]),
        Value::Array(parts) => {
            let mut converted = Vec::new();
            for part in parts {
                let part = match part.get("type").and_then(Value::as_str) {
                    Some("text" | "input_text") => part
                        .get("text")
                        .and_then(Value::as_str)
                        .filter(|text| !text.is_empty())
                        .map(|text| json!({"text": text})),
                    Some("image_url") => part
                        .get("image_url")
                        .and_then(|image| image.get("url").or(Some(image)))
                        .and_then(Value::as_str)
                        .map(media_part),
                    Some("input_image") => part
                        .get("image_url")
                        .and_then(Value::as_str)
                        .map(media_part),
                    Some("file") => Some(file_part(part)?),
                    _ => None,
                };
                converted.extend(part);
            }
            Ok(converted)
        }
        _ => Err("Message content must be a string or array".to_owned()),
    }
}

fn media_part(url: &str) -> Value {
    match url
        .strip_prefix("data:")
        .and_then(|raw| raw.split_once(";base64,"))
    {
        Some((mime_type, data)) => json!({"inlineData": {"mimeType": mime_type, "data": data}}),
        None => json!({"fileData": {"fileUri": url}}),
    }
}

/// PROXY-62: file IDs and URLs keep their Provider-owned meaning; inline data
/// requires an explicit media type instead of a guessed one.
fn file_part(part: &Value) -> Result<Value, String> {
    let invalid = || {
        "File content requires a URL, file ID, or base64 data with an explicit media type for Gemini conversion".to_owned()
    };
    let file = part.get("file").ok_or_else(invalid)?;
    if let Some(uri) = file
        .get("file_url")
        .or_else(|| file.get("file_id"))
        .and_then(Value::as_str)
    {
        return Ok(json!({"fileData": {"fileUri": uri}}));
    }
    let raw = file
        .get("file_data")
        .and_then(Value::as_str)
        .ok_or_else(invalid)?;
    let (mime_type, data) = raw
        .strip_prefix("data:")
        .and_then(|raw| raw.split_once(";base64,"))
        .or_else(|| {
            file.get("file_type")
                .and_then(Value::as_str)
                .map(|mime_type| (mime_type, raw))
        })
        .ok_or_else(invalid)?;
    Ok(json!({"inlineData": {"mimeType": mime_type, "data": data}}))
}

#[cfg(test)]
mod tests {
    use serde_json::{Value, json};

    use super::{SKIP_SIGNATURE_VALIDATOR, encode_signature};
    use crate::protocol::{Protocol, convert_request, convert_response};

    fn to_gemini(input: Value, source: Protocol) -> Value {
        serde_json::from_slice(
            &convert_request(
                &serde_json::to_vec(&input).unwrap(),
                source,
                Protocol::Gemini,
            )
            .unwrap(),
        )
        .unwrap()
    }

    fn from_gemini(input: Value, target: Protocol) -> Value {
        serde_json::from_slice(
            &convert_response(
                &serde_json::to_vec(&input).unwrap(),
                Protocol::Gemini,
                target,
            )
            .unwrap(),
        )
        .unwrap()
    }

    /// GEMINI-07: Chat becomes a fresh Gemini body; fields with no Gemini
    /// equivalent (model, stream, user, n, parallel_tool_calls) are not sent.
    #[test]
    fn chat_request_maps_messages_tools_and_controls() {
        let converted = to_gemini(
            json!({
                "model": "google/gemini", "stream": true, "user": "u", "n": 1, "parallel_tool_calls": false,
                "messages": [
                    {"role": "system", "content": "Be brief"},
                    {"role": "developer", "content": [{"type": "text", "text": "Use tools"}]},
                    {"role": "user", "content": [
                        {"type": "text", "text": "Look"},
                        {"type": "image_url", "image_url": {"url": "data:image/png;base64,AAAA"}},
                        {"type": "image_url", "image_url": {"url": "https://example.test/a.png"}}
                    ]},
                    {"role": "assistant", "content": null, "tool_calls": [
                        {"id": "c1", "type": "function", "function": {"name": "a", "arguments": "{\"n\":12345678901234567890}"}},
                        {"id": "c2", "type": "function", "function": {"name": "b", "arguments": ""}}
                    ]},
                    {"role": "tool", "tool_call_id": "c1", "content": "{\"ok\": true}"},
                    {"role": "tool", "tool_call_id": "c2", "content": [{"type": "text", "text": "done"}]},
                    {"role": "user", "content": "Next"}
                ],
                "tools": [{"type": "function", "function": {"name": "a", "description": "A", "parameters": {"type": "object", "properties": {"n": {"type": "integer"}}}}}],
                "tool_choice": {"type": "function", "function": {"name": "a"}},
                "max_completion_tokens": 64, "max_tokens": 32, "temperature": 0.2, "top_p": 0.9,
                "stop": "END", "seed": 7, "reasoning_effort": "low",
                "response_format": {"type": "json_schema", "json_schema": {"name": "r", "schema": {"type": "object"}}}
            }),
            Protocol::OpenAiChat,
        );
        assert_eq!(
            converted,
            json!({
                "contents": [
                    {"role": "user", "parts": [
                        {"text": "Look"},
                        {"inlineData": {"mimeType": "image/png", "data": "AAAA"}},
                        {"fileData": {"fileUri": "https://example.test/a.png"}}
                    ]},
                    {"role": "model", "parts": [
                        {"functionCall": {"name": "a", "args": {"n": 12345678901234567890u64}, "id": "c1"}, "thoughtSignature": SKIP_SIGNATURE_VALIDATOR},
                        {"functionCall": {"name": "b", "args": {}, "id": "c2"}}
                    ]},
                    {"role": "user", "parts": [
                        {"functionResponse": {"id": "c1", "name": "a", "response": {"output": "{\"ok\": true}"}}},
                        {"functionResponse": {"id": "c2", "name": "b", "response": {"output": "done"}}},
                        {"text": "Next"}
                    ]}
                ],
                "systemInstruction": {"parts": [{"text": "Be brief"}, {"text": "Use tools"}]},
                "tools": [{"functionDeclarations": [{"name": "a", "description": "A", "parametersJsonSchema": {"type": "object", "properties": {"n": {"type": "integer"}}}}]}],
                "toolConfig": {"functionCallingConfig": {"mode": "ANY", "allowedFunctionNames": ["a"]}},
                "generationConfig": {
                    "maxOutputTokens": 64, "temperature": 0.2, "topP": 0.9, "seed": 7,
                    "stopSequences": ["END"],
                    "responseMimeType": "application/json", "responseJsonSchema": {"type": "object"},
                    "thinkingConfig": {"thinkingLevel": "low"}
                }
            })
        );
    }

    /// GEMINI-09: a Gemini signature returned to Responses or Anthropic callers
    /// comes back to Gemini on the call it was issued for.
    #[test]
    fn caller_held_signatures_return_to_their_function_calls() {
        let signature = encode_signature("call_1", "c2lnbmF0dXJl");
        let responses = to_gemini(
            json!({"input": [
                {"role": "user", "content": "Go"},
                {"type": "reasoning", "id": "rs_1", "summary": [], "encrypted_content": signature},
                {"type": "function_call", "call_id": "call_1", "name": "lookup", "arguments": "{}"},
                {"type": "function_call_output", "call_id": "call_1", "output": "ok"}
            ], "reasoning": {"effort": "high"}}),
            Protocol::OpenAiResponses,
        );
        assert_eq!(
            responses["contents"][1]["parts"][0]["thoughtSignature"],
            "c2lnbmF0dXJl"
        );
        assert_eq!(
            responses["generationConfig"]["thinkingConfig"]["thinkingLevel"],
            "high"
        );
        let anthropic = to_gemini(
            json!({"max_tokens": 100, "thinking": {"type": "enabled", "budget_tokens": 2048}, "messages": [
                {"role": "user", "content": "Go"},
                {"role": "assistant", "content": [
                    {"type": "redacted_thinking", "data": signature},
                    {"type": "tool_use", "id": "call_1", "name": "lookup", "input": {"q": 1}}
                ]},
                {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "call_1", "content": "ok"}]}
            ]}),
            Protocol::AnthropicMessages,
        );
        assert_eq!(
            anthropic["contents"][1]["parts"][0],
            json!({"functionCall": {"name": "lookup", "args": {"q": 1}, "id": "call_1"}, "thoughtSignature": "c2lnbmF0dXJl"})
        );
        assert_eq!(
            anthropic["generationConfig"],
            json!({"maxOutputTokens": 100, "thinkingConfig": {"thinkingBudget": 2048}})
        );
    }

    /// Foreign reasoning state is never relabeled as a Gemini signature.
    #[test]
    fn foreign_reasoning_state_is_not_sent_to_gemini() {
        let converted = to_gemini(
            json!({"max_tokens": 10, "messages": [
                {"role": "user", "content": "Go"},
                {"role": "assistant", "content": [
                    {"type": "thinking", "thinking": "t", "signature": "anthropic-signature"},
                    {"type": "tool_use", "id": "toolu_1", "name": "lookup", "input": {}}
                ]},
                {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "toolu_1", "content": "ok"}]}
            ]}),
            Protocol::AnthropicMessages,
        );
        assert_eq!(
            converted["contents"][1]["parts"][0]["thoughtSignature"],
            SKIP_SIGNATURE_VALIDATOR
        );
        assert!(!converted.to_string().contains("anthropic-signature"));
        assert!(!converted.to_string().contains("\"t\""));
    }

    #[test]
    fn disabled_openai_reasoning_sends_no_thinking_config() {
        let chat = to_gemini(
            json!({"messages": [{"role": "user", "content": "Go"}], "reasoning_effort": "none"}),
            Protocol::OpenAiChat,
        );
        assert!(chat.get("generationConfig").is_none());

        let responses = to_gemini(
            json!({"input": "Go", "reasoning": {"effort": "none"}}),
            Protocol::OpenAiResponses,
        );
        assert!(responses.get("generationConfig").is_none());
    }

    #[test]
    fn unrepresentable_controls_fail_before_forwarding() {
        for body in [
            json!({"messages": [], "reasoning_effort": "xhigh"}),
            json!({"messages": [], "reasoning_effort": "off"}),
            json!({"messages": [], "tool_choice": {"type": "allowed_tools"}}),
            json!({"messages": [{"role": "assistant", "tool_calls": [{"id": "c", "function": {"name": "a", "arguments": "[1]"}}]}]}),
            json!({"messages": [{"role": "user", "content": [{"type": "file", "file": {"file_data": "AAAA"}}]}]}),
            json!({"messages": [{"role": "function", "content": "x"}]}),
        ] {
            assert!(
                convert_request(
                    &serde_json::to_vec(&body).unwrap(),
                    Protocol::OpenAiChat,
                    Protocol::Gemini
                )
                .is_err(),
                "{body}"
            );
        }
    }

    /// GEMINI-08/09: text, calls, signatures, usage and finish reasons reach
    /// each caller envelope; thought summaries never become visible text.
    #[test]
    fn gemini_response_reaches_each_caller_protocol() {
        let reply = json!({
            "responseId": "r1", "modelVersion": "gemini-x",
            "candidates": [{"content": {"role": "model", "parts": [
                {"text": "hidden", "thought": true},
                {"text": "Hi"},
                {"functionCall": {"id": "c1", "name": "lookup", "args": {"n": 1}}, "thoughtSignature": "sig"},
                {"functionCall": {"name": "other", "args": {}}}
            ]}, "finishReason": "STOP"}],
            "usageMetadata": {"promptTokenCount": 20, "cachedContentTokenCount": 4, "candidatesTokenCount": 3, "thoughtsTokenCount": 5}
        });
        let tagged = encode_signature("c1", "sig");
        let chat = from_gemini(reply.clone(), Protocol::OpenAiChat);
        assert_eq!(chat["choices"][0]["message"]["content"], "Hi");
        assert_eq!(chat["choices"][0]["finish_reason"], "tool_calls");
        assert_eq!(
            chat["choices"][0]["message"]["tool_calls"][0]["function"]["arguments"],
            "{\"n\":1}"
        );
        assert!(
            chat["choices"][0]["message"]["tool_calls"][1]["id"]
                .as_str()
                .unwrap()
                .starts_with("call_")
        );
        assert_eq!(
            chat["usage"],
            json!({"prompt_tokens": 20, "completion_tokens": 8, "total_tokens": 28, "prompt_tokens_details": {"cached_tokens": 4}, "completion_tokens_details": {"reasoning_tokens": 5}})
        );
        assert!(!chat.to_string().contains("hidden"));
        let responses = from_gemini(reply.clone(), Protocol::OpenAiResponses);
        let kinds: Vec<_> = responses["output"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| item["type"].as_str().unwrap())
            .collect();
        assert_eq!(
            kinds,
            ["message", "reasoning", "function_call", "function_call"]
        );
        assert_eq!(responses["output"][1]["encrypted_content"], tagged);
        assert_eq!(responses["output"][1]["summary"], json!([]));
        assert_eq!(
            responses["usage"]["output_tokens_details"]["reasoning_tokens"],
            5
        );
        let anthropic = from_gemini(reply, Protocol::AnthropicMessages);
        assert_eq!(
            anthropic["content"][1],
            json!({"type": "redacted_thinking", "data": tagged})
        );
        assert_eq!(anthropic["stop_reason"], "tool_use");
        assert_eq!(
            anthropic["usage"],
            json!({"input_tokens": 16, "output_tokens": 8, "cache_read_input_tokens": 4})
        );
    }

    #[test]
    fn gemini_finish_reasons_keep_their_meaning() {
        let reply = |reason: &str| json!({"candidates": [{"content": {"parts": [{"text": "x"}]}, "finishReason": reason}]});
        let chat = from_gemini(reply("MAX_TOKENS"), Protocol::OpenAiChat);
        assert_eq!(chat["choices"][0]["finish_reason"], "length");
        let responses = from_gemini(reply("SAFETY"), Protocol::OpenAiResponses);
        assert_eq!(responses["status"], "incomplete");
        assert_eq!(responses["incomplete_details"]["reason"], "content_filter");
        for reason in ["MALFORMED_FUNCTION_CALL", "OTHER"] {
            assert!(
                convert_response(
                    &serde_json::to_vec(&reply(reason)).unwrap(),
                    Protocol::Gemini,
                    Protocol::OpenAiChat
                )
                .is_err()
            );
        }
        let blocked = json!({"promptFeedback": {"blockReason": "SAFETY"}});
        assert_eq!(
            from_gemini(blocked, Protocol::OpenAiChat)["choices"][0]["finish_reason"],
            "content_filter"
        );
    }
}
